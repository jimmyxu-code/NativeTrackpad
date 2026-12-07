import AppKit
import CoreGraphics
import Foundation

struct ForcePressState: Sendable {
    private(set) var pressure = 0.0
    private(set) var isPressed = false

    mutating func update(_ pressure: Double) {
        self.pressure = pressure
        if isPressed {
            if pressure < 0.45 { isPressed = false }
        } else if pressure >= 0.7 {
            isPressed = true
        }
    }

    mutating func reset() {
        pressure = 0
        isPressed = false
    }
}

enum ForcePressError: LocalizedError {
    case permissionDenied
    case tapUnavailable
    case sourceUnavailable

    var errorDescription: String? {
        switch self {
        case .permissionDenied: "请在系统设置 > 隐私与安全性 > 输入监听中授权，然后重启手势"
        case .tapUnavailable: "无法创建只读重按事件监听"
        case .sourceUnavailable: "无法将重按监听加入运行循环"
        }
    }
}

final class ForcePressMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var state = ForcePressState()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    var isPressed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state.isPressed
    }

    var pressure: Double {
        lock.lock()
        defer { lock.unlock() }
        return state.pressure
    }

    func start() throws {
        guard tap == nil else { return }
        guard CGPreflightListenEventAccess() else {
            _ = CGRequestListenEventAccess()
            throw ForcePressError.permissionDenied
        }
        let mask = (CGEventMask(1) << CGEventType.leftMouseDown.rawValue) |
            (CGEventMask(1) << CGEventType.leftMouseDragged.rawValue) |
            (CGEventMask(1) << CGEventType.leftMouseUp.rawValue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .listenOnly,
                                          eventsOfInterest: mask,
                                          callback: forcePressCallback,
                                          userInfo: context) else {
            throw ForcePressError.tapUnavailable
        }
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            throw ForcePressError.sourceUnavailable
        }
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        Log.info("重按监听已启动（只读，不拦截鼠标事件）")
    }

    func stop() {
        lock.lock()
        state.reset()
        let tap = self.tap
        let source = self.source
        self.tap = nil
        self.source = nil
        lock.unlock()
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
    }

    func reset() {
        lock.lock()
        state.reset()
        lock.unlock()
    }

    fileprivate func update(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = self.tap
            state.reset()
            lock.unlock()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        lock.lock()
        if type == .leftMouseDown || type == .leftMouseUp {
            state.reset()
        } else if type == .leftMouseDragged {
            state.update(event.getDoubleValueField(.mouseEventPressure))
        }
        lock.unlock()
    }
}

private func forcePressCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                context: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let context else { return Unmanaged.passUnretained(event) }
    Unmanaged<ForcePressMonitor>.fromOpaque(context).takeUnretainedValue().update(type: type, event: event)
    return Unmanaged.passUnretained(event)
}
