import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation
import SwiftUI

private struct ListenerStatus {
    var loaded = false
    var running = false
    var pid: Int?
}

private enum ListenerServiceError: LocalizedError {
    case commandFailed(String)
    case startupTimeout
    case invalidPlist

    var errorDescription: String? {
        switch self {
        case .commandFailed(let detail): detail
        case .startupTimeout: "监听未能在预期时间内启动，请查看日志和权限设置"
        case .invalidPlist: "无法生成登录自启配置"
        }
    }
}

private enum ListenerService {
    static let label = "local.native-trackpad"
    static let support = NSHomeDirectory() + "/Library/Application Support/NativeTrackpad"
    static let plist = NSHomeDirectory() + "/Library/LaunchAgents/local.native-trackpad.plist"
    static let logs = support + "/logs"

    static var executable: String {
        let installed = support + "/TrackpadGestures.app/Contents/MacOS/TrackpadGestures"
        if FileManager.default.isExecutableFile(atPath: installed) { return installed }
        return Bundle.main.bundlePath + "/Contents/MacOS/TrackpadGestures"
    }

    static var loginItemInstalled: Bool {
        FileManager.default.fileExists(atPath: plist)
    }

    static func status() -> ListenerStatus {
        let result = run("/bin/launchctl", ["print", "gui/\(getuid())/\(label)"], allowFailure: true)
        guard result.status == 0 else { return ListenerStatus() }
        let output = result.output
        let running = output.contains("state = running")
        let pid = output.split(whereSeparator: \.isNewline).first {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("pid = ")
        }.flatMap { line in
            Int(line.split(separator: "=").last?.trimmingCharacters(in: .whitespaces) ?? "")
        }
        return ListenerStatus(loaded: true, running: running, pid: pid)
    }

    static func start() throws {
        let manager = FileManager.default
        try manager.createDirectory(atPath: logs, withIntermediateDirectories: true)
        try manager.createDirectory(atPath: (plist as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let executable = executable
        let dictionary: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, "run"],
            "WorkingDirectory": support,
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 5,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            "StandardOutPath": logs + "/stdout.log",
            "StandardErrorPath": logs + "/stderr.log"
        ]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0) else {
            throw ListenerServiceError.invalidPlist
        }
        if status().loaded {
            _ = run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"], allowFailure: true)
        }
        try data.write(to: URL(fileURLWithPath: plist), options: .atomic)
        let domain = "gui/\(getuid())"
        let job = "\(domain)/\(label)"
        let bootstrap = run("/bin/launchctl", ["bootstrap", domain, plist], allowFailure: true)
        if bootstrap.status != 0 && !status().loaded {
            throw ListenerServiceError.commandFailed(bootstrap.output)
        }
        _ = run("/bin/launchctl", ["enable", job], allowFailure: true)
        let kickstart = run("/bin/launchctl", ["kickstart", "-k", job], allowFailure: true)
        guard kickstart.status == 0 else { throw ListenerServiceError.commandFailed(kickstart.output) }
        for _ in 0..<20 {
            if status().running { return }
            Thread.sleep(forTimeInterval: 0.15)
        }
        throw ListenerServiceError.startupTimeout
    }

    static func stop() throws {
        if status().loaded {
            let result = run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"], allowFailure: true)
            guard result.status == 0 else { throw ListenerServiceError.commandFailed(result.output) }
        }
        try? FileManager.default.removeItem(atPath: plist)
    }

    private static func run(_ path: String, _ arguments: [String], allowFailure: Bool) -> (status: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}

@MainActor
private final class ControlPanelModel: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var pid: Int?
    @Published private(set) var loginItemInstalled = false
    @Published private(set) var accessibilityGranted = false
    @Published private(set) var inputMonitoringGranted = false
    @Published private(set) var message = ""
    @Published private(set) var working = false

    init() {
        refresh()
    }

    func refresh() {
        let status = ListenerService.status()
        running = status.running
        pid = status.pid
        loginItemInstalled = ListenerService.loginItemInstalled || status.loaded
        accessibilityGranted = accessibilityTrusted(prompt: false)
        inputMonitoringGranted = CGPreflightListenEventAccess()
    }

    func start() {
        operate("正在启动监听…") {
            try ListenerService.start()
            return "手势监听已启动，登录自启已开启"
        }
    }

    func stop() {
        operate("正在停止监听…") {
            try ListenerService.stop()
            return "手势监听已停止，登录自启已关闭；面板可单独关闭"
        }
    }

    func requestAccessibility() {
        if !accessibilityTrusted(prompt: true) {
            openSettings("Privacy_Accessibility")
        }
        refresh()
    }

    func requestInputMonitoring() {
        if !CGPreflightListenEventAccess() {
            _ = CGRequestListenEventAccess()
            openSettings("Privacy_ListenEvent")
        }
        refresh()
    }

    func openLogs() {
        try? FileManager.default.createDirectory(atPath: ListenerService.logs, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: ListenerService.logs))
    }

    func openRepository() {
        if let url = URL(string: "https://github.com/jimmyxu-code/NativeTrackpad") {
            NSWorkspace.shared.open(url)
        }
    }

    private func openSettings(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func operate(_ pending: String, action: () throws -> String) {
        guard !working else { return }
        working = true
        message = pending
        defer { working = false }
        do {
            message = try action()
        } catch {
            message = error.localizedDescription
        }
        refresh()
    }
}

private struct ControlPanelView: View {
    @StateObject private var model = ControlPanelModel()
    private let refreshTimer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private let mappings = [
        ("双指并拢 / 分开", "复制 / 粘贴"),
        ("三指并拢 / 分开", "截图复制 / 粘贴"),
        ("三指重按 / 保持", "退格 / 连续退格"),
        ("四指重按 / 保持", "回车 / 连续回车"),
        ("五指轻点", "空格"),
        ("双指短按", "系统右键")
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                statusCard
                mappingCard
                permissionCard
                footer
            }
            .padding(24)
        }
        .frame(minWidth: 580, minHeight: 700)
        .background(Color(nsColor: .windowBackgroundColor))
        .onReceive(refreshTimer) { _ in model.refresh() }
    }

    private var header: some View {
        HStack(spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 68, height: 68)
            VStack(alignment: .leading, spacing: 5) {
                Text("NativeTrackpad")
                    .font(.system(size: 27, weight: .bold))
                Text("把常用键盘操作交给触控板")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Circle()
                    .fill(model.running ? Color.green : Color.secondary)
                    .frame(width: 11, height: 11)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.running ? "手势监听运行中" : "手势监听已停止")
                        .font(.headline)
                    Text(model.running ? "PID \(model.pid.map(String.init) ?? "—") · \(model.loginItemInstalled ? "登录自启已开启" : "登录自启未开启")" : "可从下方启动并注册登录自启")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.working { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 10) {
                Button(model.running ? "重新启动" : "启动并开启自启", action: model.start)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.working)
                Button("停止", action: model.stop)
                    .disabled(model.working || (!model.running && !model.loginItemInstalled))
                Spacer()
                Button("查看日志", action: model.openLogs)
            }
            if !model.message.isEmpty {
                Text(model.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .cardStyle()
    }

    private var mappingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("手势映射")
                .font(.headline)
            ForEach(mappings, id: \.0) { mapping in
                HStack(alignment: .firstTextBaseline) {
                    Text(mapping.0)
                        .frame(width: 190, alignment: .leading)
                    Spacer()
                    Text(mapping.1)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
                if mapping.0 != mappings.last?.0 {
                    Divider()
                }
            }
            Text("三指和四指只在达到重按力度后触发，轻点不会执行。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .cardStyle()
    }

    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("权限")
                .font(.headline)
            permissionRow(title: "辅助功能", detail: "投递键盘动作", granted: model.accessibilityGranted,
                          action: model.requestAccessibility)
            Divider()
            permissionRow(title: "输入监听", detail: "读取 Force Touch 重按力度", granted: model.inputMonitoringGranted,
                          action: model.requestInputMonitoring)
            if !model.accessibilityGranted || !model.inputMonitoringGranted {
                Text("授权后请重新启动手势监听。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .cardStyle()
    }

    private func permissionRow(title: String, detail: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? Color.green : Color.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(granted ? "已授权" : "未授权")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !granted {
                Button("去授权", action: action)
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("关闭面板不会停止手势监听")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("开源仓库", action: model.openRepository)
                .buttonStyle(.link)
        }
    }
}

private extension View {
    func cardStyle() -> some View {
        padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
    }
}

@MainActor
private final class ControlPanelAppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        installMainMenu()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 628, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "NativeTrackpad"
        window.contentViewController = NSHostingController(rootView: ControlPanelView())
        window.center()
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "退出 NativeTrackpad", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)
        NSApp.mainMenu = mainMenu
    }
}

@MainActor
func runControlPanel() {
    let app = NSApplication.shared
    let delegate = ControlPanelAppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
