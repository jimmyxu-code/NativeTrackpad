import AppKit
import ApplicationServices
import CoreFoundation
import Darwin
import Foundation

final class GestureEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.native-trackpad.recognizer")
    private var recognizer = GestureRecognizer()
    private let performer: any ActionPerforming
    private let observe: Bool
    private let forcePressProvider: (@Sendable () -> Bool)?
    private var lastFrameLog = -Double.infinity
    private var lastCount = -1
    private var latestFrames: [UInt: (frame: TouchFrame, receivedAt: UInt64)] = [:]
    private var timer: DispatchSourceTimer?
    private var running = false

    init(performer: any ActionPerforming, observe: Bool,
         forcePressProvider: (@Sendable () -> Bool)? = nil) {
        self.performer = performer
        self.observe = observe
        self.forcePressProvider = forcePressProvider
    }

    func start() {
        queue.async { [self] in
            guard !running else { return }
            self.running = true
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
            timer.setEventHandler { [weak self] in self?.advanceClock() }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.sync {
            running = false
            timer?.cancel()
            timer = nil
            latestFrames = [:]
        }
    }

    func reset() {
        queue.sync {
            recognizer.reset()
            latestFrames = [:]
        }
    }

    func receive(_ originalFrame: TouchFrame) {
        var frame = originalFrame
        if let forcePressProvider {
            frame.forcePressed = forcePressProvider()
        }
        let receivedFrame = frame
        queue.async {
            self.latestFrames[receivedFrame.device] = (receivedFrame, DispatchTime.now().uptimeNanoseconds)
            self.process(receivedFrame, logFrame: true)
        }
    }

    private func advanceClock() {
        guard running else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        for (device, latest) in latestFrames {
            let age = Double(now - latest.receivedAt) / 1_000_000_000
            var frame = latest.frame
            frame.timestamp += age
            if let forcePressProvider {
                frame.forcePressed = forcePressProvider()
            }
            if age > 0.15 {
                frame.touches = []
            }
            process(frame, logFrame: false)
            if age > 0.15 {
                latestFrames.removeValue(forKey: device)
            }
        }
    }

    private func process(_ frame: TouchFrame, logFrame: Bool) {
        let recognitions = recognizer.process(frame)
        if logFrame, observe, Log.verbose, frame.timestamp - lastFrameLog >= 0.08 || logFrame && observe && frame.touches.count != lastCount {
            let touches = frame.touches.map { String(format: "%d:%d(%.3f,%.3f)", $0.id, $0.state, $0.position.x, $0.position.y) }
            Log.debug("device=\(frame.device) force=\(frame.forcePressed) touches=[\(touches.joined(separator: " "))]")
            lastFrameLog = frame.timestamp
            lastCount = frame.touches.count
        }
        for recognition in recognitions {
            Log.info("识别：\(recognition.detail) -> \(recognition.action.rawValue)")
            performer.perform(recognition.action)
        }
    }
}

func accessibilityTrusted(prompt: Bool) -> Bool {
    let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
    return AXIsProcessTrustedWithOptions(options)
}

func printHelp() {
    print("""
    TrackpadGestures — 原生触控板手势

    用法：
      TrackpadGestures                    打开设置面板
      TrackpadGestures panel              打开设置面板
      TrackpadGestures check              检查触控板接口、设备和权限
      TrackpadGestures observe [--verbose] 只观察/识别，不执行按键或截图
      TrackpadGestures run                监听并执行普通手势
      TrackpadGestures self-test          运行合成触点、压力和定时器自检
      TrackpadGestures action-check copy|paste|delete|hold
      TrackpadGestures action-check image-file <PNG路径>

    双指并拢复制；双指分开粘贴；三指并拢截图；三指分开粘贴。
    三指重按/保持连续退格；四指重按/保持连续回车；五指轻点空格。
    控制-C 停止。首次 run 需要辅助功能和输入监听权限；截图需要录屏权限。
    """)
}

final class SelfTestActionPerformer: @unchecked Sendable, ActionPerforming {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var recorded: [GestureAction] = []

    var actions: [GestureAction] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func perform(_ action: GestureAction) {
        lock.lock()
        recorded.append(action)
        lock.unlock()
        semaphore.signal()
    }

    func waitForActions(_ count: Int, timeout: Double) -> [GestureAction] {
        let deadline = DispatchTime.now() + timeout
        for _ in 0..<count {
            if semaphore.wait(timeout: deadline) == .timedOut { break }
        }
        return actions
    }
}

func verifyEngineHold() -> [GestureAction] {
    let points = [TouchPoint(x: 0.3, y: 0.4), TouchPoint(x: 0.45, y: 0.4),
                  TouchPoint(x: 0.6, y: 0.4), TouchPoint(x: 0.75, y: 0.4)]
    let frame = TouchFrame(device: 99, timestamp: 0,
                           touches: points.enumerated().map { TouchSample(id: Int32($0.offset + 1), state: 4, position: $0.element) },
                           forcePressed: true)
    let performer = SelfTestActionPerformer()
    let engine = GestureEngine(performer: performer, observe: false)
    engine.start()
    for index in 0..<10 {
        var current = frame
        current.timestamp = Double(index) * 0.05
        engine.receive(current)
        Thread.sleep(forTimeInterval: 0.05)
    }
    let actions = performer.waitForActions(3, timeout: 1.2)
    engine.stop()
    return actions
}

func verifyStaleFrameStops() -> Bool {
    let points = [TouchPoint(x: 0.3, y: 0.4), TouchPoint(x: 0.45, y: 0.4),
                  TouchPoint(x: 0.6, y: 0.4), TouchPoint(x: 0.75, y: 0.4)]
    let frame = TouchFrame(device: 100, timestamp: 0,
                           touches: points.enumerated().map { TouchSample(id: Int32($0.offset + 1), state: 4, position: $0.element) },
                           forcePressed: true)
    let performer = SelfTestActionPerformer()
    let engine = GestureEngine(performer: performer, observe: false)
    engine.start()
    engine.receive(frame)
    let first = performer.waitForActions(1, timeout: 0.8)
    Thread.sleep(forTimeInterval: 0.3)
    engine.stop()
    return first == [.returnKey] && performer.actions == [.returnKey]
}

func runSelfTest() -> Int32 {
    var failures: [String] = []
    var checks = 0

    func frame(_ timestamp: Double, _ points: [TouchPoint], device: UInt = 1, force: Bool = false) -> TouchFrame {
        TouchFrame(device: device, timestamp: timestamp,
                   touches: points.enumerated().map { TouchSample(id: Int32($0.offset + 1), state: 4, position: $0.element) },
                   forcePressed: force)
    }
    func pair(_ separation: Double, center: Double = 0.5) -> [TouchPoint] {
        [TouchPoint(x: center - separation / 2, y: 0.5), TouchPoint(x: center + separation / 2, y: 0.5)]
    }
    func triple(_ separation: Double) -> [TouchPoint] {
        [TouchPoint(x: 0.5 - separation / 2, y: 0.4), TouchPoint(x: 0.5 + separation / 2, y: 0.4),
         TouchPoint(x: 0.5, y: 0.4 + separation)]
    }
    func expect(_ name: String, _ frames: [TouchFrame], _ expected: [GestureAction]) {
        checks += 1
        var recognizer = GestureRecognizer()
        let actual = frames.flatMap { recognizer.process($0) }.map(\.action)
        if actual != expected { failures.append("\(name)：期望 \(expected)，实际 \(actual)") }
    }

    let four = [TouchPoint(x: 0.3, y: 0.4), TouchPoint(x: 0.45, y: 0.4),
                TouchPoint(x: 0.6, y: 0.4), TouchPoint(x: 0.75, y: 0.4)]
    let three = [TouchPoint(x: 0.3, y: 0.4), TouchPoint(x: 0.45, y: 0.4), TouchPoint(x: 0.6, y: 0.4)]
    let fourMoved = four.map { TouchPoint(x: $0.x + 0.05, y: $0.y) }
    let fivePoints = [TouchPoint(x: 0.2, y: 0.4), TouchPoint(x: 0.35, y: 0.4),
                      TouchPoint(x: 0.5, y: 0.4), TouchPoint(x: 0.65, y: 0.4),
                      TouchPoint(x: 0.8, y: 0.4)]

    expect("双指并拢复制", [frame(0, pair(0.5)), frame(0.07, pair(0.5)), frame(0.15, pair(0.25)),
                          frame(0.2, pair(0.2)), frame(0.25, [])], [.copy])
    expect("双指分开粘贴", [frame(0, pair(0.25)), frame(0.07, pair(0.25)), frame(0.15, pair(0.5)), frame(0.2, [])], [.paste])
    expect("五指轻点空格", [frame(0, fivePoints), frame(0.18, [])], [.space])
    expect("三指轻点不再触发", [frame(0, triple(0.4)), frame(0.18, [])], [])
    expect("四指轻点不再触发", [frame(0, four), frame(0.18, [])], [])
    expect("五指轻点空格映射", [frame(0, fivePoints), frame(0.45, [])], [.space])
    expect("三指并拢截图", [frame(0, triple(0.45)), frame(0.07, triple(0.45)), frame(0.16, triple(0.2)), frame(0.2, [])], [.screenshot])
    expect("三指分开粘贴", [frame(0, triple(0.2)), frame(0.07, triple(0.2)), frame(0.16, triple(0.45)), frame(0.2, [])], [.paste])
    expect("三指重按退格", [frame(0, three, force: true), frame(0.06, three, force: true), frame(0.18, [])], [.deleteBackward])
    expect("四指重按回车", [frame(0, four, force: true), frame(0.06, four, force: true), frame(0.18, [])], [.returnKey])
    expect("双指滚动不误触", [frame(0, pair(0.4, center: 0.4)), frame(0.07, pair(0.4, center: 0.4)),
                             frame(0.15, pair(0.4, center: 0.7)), frame(0.2, [])], [])
    expect("四指重按长按连续回车", [frame(0, four, force: true), frame(0.06, four, force: true),
                                  frame(0.39, four, force: true), frame(0.4, four, force: true),
                                  frame(0.48, four, force: true), frame(0.5, [])],
     [.returnKey, .returnKey, .returnKey])
    expect("三指重按长按连续退格", [frame(0, triple(0.4), force: true), frame(0.06, triple(0.4), force: true),
                                  frame(0.4, triple(0.4), force: true), frame(0.48, triple(0.4), force: true), frame(0.5, [])],
     [.deleteBackward, .deleteBackward, .deleteBackward])
    expect("压力释放停止连续回退", [frame(0, three, force: true), frame(0.06, three, force: true),
                                 frame(0.39, three), frame(0.48, three), frame(0.6, [])], [.deleteBackward])
    expect("小幅缩放不误触", [frame(0, pair(0.4)), frame(0.07, pair(0.4)), frame(0.15, pair(0.37)), frame(0.2, [])], [])
    expect("设备状态隔离", [frame(0, pair(0.5)), frame(0.07, pair(0.5)),
                           frame(0.1, [TouchPoint(x: 0.2, y: 0.2)], device: 2), frame(0.15, pair(0.25))], [.copy])
    expect("四指移动不误触", [frame(0, four, force: true), frame(0.1, fourMoved, force: true), frame(0.18, [])], [])
    expect("超时合拢不误触", [frame(0, pair(0.5)), frame(0.07, pair(0.5)),
                             frame(1.6, pair(0.25)), frame(1.7, [])], [])
    expect("跨接触防连发", [frame(0, pair(0.5)), frame(0.07, pair(0.5)), frame(0.15, pair(0.25)), frame(0.2, []),
                           frame(0.21, four, force: true), frame(0.3, four, force: true), frame(0.32, [])], [.copy])
    expect("换指数量清空长按", [frame(0, four, force: true), frame(0.06, four, force: true),
                             frame(0.30, three, force: true), frame(0.55, three, force: true),
                             frame(0.70, three, force: true), frame(0.80, [])], [.returnKey])
    expect("移动清空长按", [frame(0, four, force: true), frame(0.06, four, force: true),
                         frame(0.30, fourMoved, force: true), frame(0.50, fourMoved, force: true), frame(0.60, [])], [.returnKey])
    expect("空帧后长按不残留", [frame(0, four, force: true), frame(0.06, four, force: true), frame(0.30, []),
                             frame(1.0, four, force: true), frame(1.18, four, force: true), frame(1.25, [])],
     [.returnKey, .returnKey])

    func recovery(_ name: String, _ running: Bool, _ wake: Bool, _ needsRestart: Bool, _ probe: String?,
                  _ current: String, _ pending: String?, _ expected: ListenRecovery) {
        checks += 1
        let actual = ListenRecoveryPolicy.decide(running: running, wake: wake, needsRestart: needsRestart,
                                                probe: probe, current: current, pending: pending)
        if actual != expected { failures.append("\(name)：期望 \(expected)，实际 \(actual)") }
    }
    recovery("空闲相同设备保持监听", true, false, false, "1:1", "1:1", nil, .keep)
    recovery("探测失败不拆正在监听", true, false, false, nil, "1:1", nil, .keep)
    recovery("设备变化先记一次", true, false, false, "2:1,0", "1:1", nil, .remember("2:1,0"))
    recovery("设备变化连续两次才重注册", true, false, false, "2:1,0", "1:1", "2:1,0", .reregister)
    recovery("唤醒且能看到设备就重注册", true, true, false, "1:1", "1:1", nil, .reregister)
    recovery("唤醒时列表为空保留现监听", true, true, false, nil, "1:1", nil, .keep)
    recovery("监听已停且没有设备则稍后重试", false, false, false, nil, "", nil, .retryLater)

    checks += 1
    var pressure = ForcePressState()
    pressure.update(0.69)
    let belowThreshold = !pressure.isPressed
    pressure.update(0.7)
    let pressed = pressure.isPressed
    pressure.update(0.5)
    let held = pressure.isPressed
    pressure.update(0.44)
    if !belowThreshold || !pressed || !held || pressure.isPressed {
        failures.append("重按阈值或迟滞状态不正确")
    }

    checks += 1
    let timerActions = verifyEngineHold()
    if timerActions != [.returnKey, .returnKey, .returnKey] {
        failures.append("新鲜帧连续回车：实际 \(timerActions)")
    }
    checks += 1
    if !verifyStaleFrameStops() {
        failures.append("丢失抬起帧后仍持续触发")
    }

    if failures.isEmpty {
        print("self-test：\(checks)/\(checks) 通过")
        return 0
    }
    for failure in failures { FileHandle.standardError.write(Data("FAIL \(failure)\n".utf8)) }
    print("self-test：\(checks - failures.count)/\(checks) 通过")
    return 1
}

MainActor.assumeIsolated {
    _ = NSApplication.shared
}

let arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? "panel"
Log.verbose = arguments.contains("--verbose")

switch command {
case "--help", "-h", "help":
    printHelp()
case "panel":
    runControlPanel()
case "self-test":
    exit(runSelfTest())
case "force-check":
    let forceMonitor = ForcePressMonitor()
    do {
        try forceMonitor.start()
    } catch {
        Log.error(error.localizedDescription)
        exit(2)
    }
    let performer = SelfTestActionPerformer()
    let engine = GestureEngine(performer: performer, observe: false,
                               forcePressProvider: { forceMonitor.isPressed })
    engine.start()
    let location = CGEvent(source: nil)?.location ?? CGPoint(x: 0, y: 0)
    guard let event = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState),
                              mouseType: .leftMouseDragged,
                              mouseCursorPosition: location,
                              mouseButton: .left) else {
        engine.stop()
        forceMonitor.stop()
        Log.error("无法创建压力自检事件")
        exit(1)
    }
    event.setDoubleValueField(.mouseEventPressure, value: 0.8)
    event.post(tap: .cghidEventTap)
    RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    let observed = forceMonitor.isPressed && forceMonitor.pressure >= 0.7
    let pressure = forceMonitor.pressure
    let points = [TouchPoint(x: 0.3, y: 0.4), TouchPoint(x: 0.45, y: 0.4),
                  TouchPoint(x: 0.6, y: 0.4), TouchPoint(x: 0.75, y: 0.4)]
    for index in 0..<10 {
        let frame = TouchFrame(device: 100, timestamp: Double(index) * 0.05,
                               touches: points.enumerated().map { TouchSample(id: Int32($0.offset + 1), state: 4, position: $0.element) })
        engine.receive(frame)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    let actions = performer.waitForActions(3, timeout: 0.8)
    engine.stop()
    forceMonitor.stop()
    let passed = observed && actions == [.returnKey, .returnKey, .returnKey]
    print(String(format: "重按完整链路：%@（压力 %.2f，动作 %@）",
                 passed ? "正常" : "失败", pressure, String(describing: actions)))
    exit(passed ? 0 : 1)
case "action-check":
    if arguments.count == 3, arguments[1] == "image-file" {
        let copied = SystemActionPerformer().copyPNGToPasteboard(fileAtPath: arguments[2])
        Log.info(copied ? "PNG 已写入剪贴板" : "无法读取 PNG 或写入剪贴板")
        exit(copied ? 0 : 1)
    }
    guard arguments.count == 2 else {
        Log.error("用法：TrackpadGestures action-check copy|paste|delete|hold|image-file <PNG路径>")
        exit(64)
    }
    guard accessibilityTrusted(prompt: false) else {
        Log.error("辅助功能权限未授予")
        exit(2)
    }
    if arguments[1] == "hold" {
        let points = [TouchPoint(x: 0.3, y: 0.4), TouchPoint(x: 0.45, y: 0.4),
                      TouchPoint(x: 0.6, y: 0.4), TouchPoint(x: 0.75, y: 0.4)]
        let frame = TouchFrame(device: 99, timestamp: 0,
                               touches: points.enumerated().map { TouchSample(id: Int32($0.offset + 1), state: 4, position: $0.element) },
                               forcePressed: true)
        let engine = GestureEngine(performer: SystemActionPerformer(), observe: false)
        engine.start()
        engine.receive(frame)
        Thread.sleep(forTimeInterval: 0.54)
        engine.stop()
        exit(0)
    }
    let actions = ["copy": GestureAction.copy, "paste": .paste, "delete": .deleteBackward]
    guard let action = actions[arguments[1]] else {
        Log.error("未知动作：\(arguments[1])")
        exit(64)
    }
    SystemActionPerformer().perform(action)
    exit(0)
case "check", "observe", "run":
    do {
        let monitor = try MultitouchMonitor()
        let info = monitor.deviceInfos.map { "#\($0.index + 1) 内置=\($0.isBuiltIn.map(String.init) ?? "未知")" }.joined(separator: ", ")
        Log.info("检测到 \(monitor.deviceInfos.count) 个触控设备：\(info)")
        if command == "check" {
            print("MultitouchSupport：可用")
            print("触控设备：\(monitor.deviceInfos.count)")
            print("辅助功能权限：\(accessibilityTrusted(prompt: false) ? "已授予" : "未授予")")
            print("输入监听权限：\(CGPreflightListenEventAccess() ? "已授予" : "未授予")")
            exit(0)
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        if command == "run", !accessibilityTrusted(prompt: !arguments.contains("--no-prompt")) {
            Log.error("请在系统设置 > 隐私与安全性 > 辅助功能中授权后重新运行；本次未启动监听")
            exit(2)
        }
        let forceMonitor = ForcePressMonitor()
        do {
            try forceMonitor.start()
        } catch {
            Log.error("重按监听不可用：\(error.localizedDescription)；其他手势继续运行")
        }
        let observe = command == "observe"
        let performer: any ActionPerforming = observe ? ObserveOnlyPerformer() : SystemActionPerformer()
        let engine = GestureEngine(performer: performer, observe: observe,
                                   forcePressProvider: { forceMonitor.isPressed })
        engine.start()
        do {
            try monitor.start { frame in
                if !frame.touches.contains(where: { (3...5).contains($0.state) }) {
                    forceMonitor.reset()
                }
                engine.receive(frame)
            }
        } catch {
            engine.stop()
            forceMonitor.stop()
            throw error
        }
        let startup = observe ? "只观察模式已启动，不会注入动作；Control-C 停止" : "手势监听已启动；Control-C 停止"
        Log.info(startup)
        let healthTimer = DispatchSource.makeTimerSource(queue: .main)
        healthTimer.schedule(deadline: .now() + 60, repeating: 60)
        healthTimer.setEventHandler {
            monitor.healthCheck { engine.reset(); forceMonitor.reset() }
        }
        healthTimer.resume()
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let wakeObserver = workspaceCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            monitor.recoverAfterWake { engine.reset(); forceMonitor.reset() }
        }
        let screenObserver = workspaceCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
            monitor.recoverAfterWake { engine.reset(); forceMonitor.reset() }
        }

        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        var signalSources: [DispatchSourceSignal] = []
        for sig in [SIGINT, SIGTERM] {
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                Log.info("正在停止")
                healthTimer.cancel()
                workspaceCenter.removeObserver(wakeObserver)
                workspaceCenter.removeObserver(screenObserver)
                monitor.stop()
                forceMonitor.stop()
                engine.stop()
                DispatchQueue.main.async {
                    exit(0)
                }
            }
            source.resume()
            signalSources.append(source)
        }
        withExtendedLifetime((signalSources, healthTimer, wakeObserver, screenObserver, forceMonitor)) {
            RunLoop.main.run()
        }
    } catch {
        Log.error(error.localizedDescription)
        exit(1)
    }
default:
    FileHandle.standardError.write(Data("未知命令：\(command)\n".utf8))
    printHelp()
    exit(64)
}
