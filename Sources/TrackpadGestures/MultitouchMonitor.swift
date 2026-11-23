import CoreFoundation
import Foundation

private struct MTPoint {
    var x: Float
    var y: Float
}

private struct MTVector {
    var position: MTPoint
    var velocity: MTPoint
}

private struct MTTouch {
    var frame: Int32
    var timestamp: Double
    var pathIndex: Int32
    var state: UInt32
    var fingerID: Int32
    var handID: Int32
    var normalizedVector: MTVector
    var zTotal: Float
    var field9: Int32
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
    var absoluteVector: MTVector
    var field14: Int32
    var field15: Int32
    var zDensity: Float
}

private typealias MTDeviceCreateListFunction = @convention(c) () -> Unmanaged<CFArray>?
private typealias MTDeviceStartFunction = @convention(c) (UnsafeRawPointer, Int32) -> Int32
private typealias MTDeviceStopFunction = @convention(c) (UnsafeRawPointer) -> Int32
private typealias MTDeviceIsBuiltInFunction = @convention(c) (UnsafeRawPointer) -> Bool
private typealias MTContactCallback = @convention(c) (UnsafeRawPointer?, UnsafeMutableRawPointer?, Int, Double, Int, UnsafeMutableRawPointer?) -> Void
private typealias MTRegisterFunction = @convention(c) (UnsafeRawPointer, MTContactCallback?, UnsafeMutableRawPointer?) -> Void

private func contactCallback(device: UnsafeRawPointer?, touches: UnsafeMutableRawPointer?, count: Int,
                             timestamp: Double, frame: Int, context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let monitor = Unmanaged<MultitouchMonitor>.fromOpaque(context).takeUnretainedValue()
    var samples: [TouchSample] = []
    samples.reserveCapacity(count)
    if let touches {
        let touches = touches.assumingMemoryBound(to: MTTouch.self)
        for index in 0..<count {
            let touch = touches[index]
            samples.append(TouchSample(id: touch.pathIndex, state: touch.state,
                                       position: TouchPoint(x: Double(touch.normalizedVector.position.x),
                                                            y: Double(touch.normalizedVector.position.y))))
        }
    }
    monitor.receive(TouchFrame(device: device.map { UInt(bitPattern: $0) } ?? 0,
                               timestamp: timestamp, touches: samples))
}

struct TrackpadDeviceInfo: Sendable {
    var index: Int
    var isBuiltIn: Bool?
}

enum MultitouchError: LocalizedError {
    case frameworkUnavailable(String)
    case symbolUnavailable(String)
    case invalidABI
    case noDevices
    case startFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .frameworkUnavailable(let detail): "无法加载 MultitouchSupport：\(detail)"
        case .symbolUnavailable(let symbol): "MultitouchSupport 缺少符号：\(symbol)"
        case .invalidABI: "MTTouch 内存布局与预期不符，已停止以避免错误读取"
        case .noDevices: "没有发现可用的多点触控设备"
        case .startFailed(let status): "启动触控板监听失败，OSStatus=\(status)"
        }
    }
}

private struct LoadedDevices {
    var list: CFArray
    var devices: [UnsafeRawPointer]
    var signature: String
}

final class MultitouchMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.native-trackpad.frames")
    private var handle: UnsafeMutableRawPointer?
    private var deviceList: CFArray?
    private var devices: [UnsafeRawPointer] = []
    private var startedDevices: [UnsafeRawPointer] = []
    private var signature = ""
    private var pendingSignature: String?
    private var createList: MTDeviceCreateListFunction?
    private var startDevice: MTDeviceStartFunction?
    private var stopDevice: MTDeviceStopFunction?
    private var isBuiltIn: MTDeviceIsBuiltInFunction?
    private var register: MTRegisterFunction?
    private var frameHandler: (@Sendable (TouchFrame) -> Void)?
    private let stateLock = NSLock()
    private var running = false
    private var failures = 0
    private var needsRestart = false
    private var nextAttemptAt = UInt64(0)
    private var lastRestartAt = UInt64(0)

    init() throws {
        guard MemoryLayout<MTTouch>.size == 96, MemoryLayout<MTTouch>.stride == 96,
              MemoryLayout<MTTouch>.offset(of: \MTTouch.normalizedVector) == 32 else {
            throw MultitouchError.invalidABI
        }
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            throw MultitouchError.frameworkUnavailable(dlerror().map { String(cString: $0) } ?? "dlopen 失败")
        }
        self.handle = handle
        createList = try symbol("MTDeviceCreateList", as: MTDeviceCreateListFunction.self)
        startDevice = try symbol("MTDeviceStart", as: MTDeviceStartFunction.self)
        stopDevice = try symbol("MTDeviceStop", as: MTDeviceStopFunction.self)
        register = try symbol("MTRegisterContactFrameCallbackWithRefcon", as: MTRegisterFunction.self)
        isBuiltIn = try? symbol("MTDeviceIsBuiltIn", as: MTDeviceIsBuiltInFunction.self)
        let loaded = try loadDeviceList()
        deviceList = loaded.list
        devices = loaded.devices
        signature = loaded.signature
    }

    deinit {
        stop()
    }

    var deviceInfos: [TrackpadDeviceInfo] {
        devices.enumerated().map { TrackpadDeviceInfo(index: $0.offset, isBuiltIn: isBuiltIn?($0.element)) }
    }

    func start(handler: @escaping @Sendable (TouchFrame) -> Void) throws {
        stateLock.lock()
        let alreadyRunning = running
        if !alreadyRunning { frameHandler = handler }
        stateLock.unlock()
        guard !alreadyRunning else { return }
        let loaded = try loadDeviceList()
        try activate(loaded)
        lastRestartAt = DispatchTime.now().uptimeNanoseconds
    }

    func stop() {
        stopDevices()
        stateLock.lock()
        frameHandler = nil
        deviceList = nil
        devices = []
        signature = ""
        pendingSignature = nil
        stateLock.unlock()
    }

    func healthCheck(onRestart: @escaping @Sendable () -> Void) {
        maintain(wake: false, onRestart: onRestart)
    }

    func recoverAfterWake(onRestart: @escaping @Sendable () -> Void) {
        maintain(wake: true, onRestart: onRestart)
    }

    private func maintain(wake: Bool, onRestart: @escaping @Sendable () -> Void) {
        let now = DispatchTime.now().uptimeNanoseconds
        if !wake && now < nextAttemptAt { return }
        if wake && running && now &- lastRestartAt < 3_000_000_000 { return }

        let loaded: LoadedDevices?
        do {
            loaded = try loadDeviceList()
        } catch {
            loaded = nil
        }
        if wake && loaded == nil && running {
            needsRestart = true
        }
        let decision = ListenRecoveryPolicy.decide(running: running, wake: wake,
                                                   needsRestart: needsRestart && !wake,
                                                   probe: loaded?.signature, current: signature,
                                                   pending: pendingSignature)
        switch decision {
        case .keep:
            return
        case .remember(let probe):
            pendingSignature = probe
            return
        case .retryLater:
            scheduleFailure(now, MultitouchError.noDevices)
            return
        case .reregister:
            break
        }
        guard let loaded else {
            scheduleFailure(now, MultitouchError.noDevices)
            return
        }
        let reason = wake ? "系统唤醒" : (needsRestart ? "唤醒后补注册" : (running ? "设备列表变化" : "监听未运行"))
        Log.info("重新注册触控设备：\(reason)")
        stopDevices()
        do {
            try activate(loaded)
            failures = 0
            needsRestart = false
            nextAttemptAt = 0
            pendingSignature = nil
            lastRestartAt = DispatchTime.now().uptimeNanoseconds
            Log.info("触点监听已自动恢复")
            onRestart()
        } catch {
            scheduleFailure(DispatchTime.now().uptimeNanoseconds, error)
        }
    }

    private func scheduleFailure(_ now: UInt64, _ error: Error) {
        failures += 1
        let delay = min(300, 30 << min(failures - 1, 4))
        nextAttemptAt = now &+ UInt64(delay) * 1_000_000_000
        Log.error("触点监听自动恢复失败：\(error.localizedDescription)（\(delay) 秒后重试）")
    }

    private func activate(_ loaded: LoadedDevices) throws {
        stateLock.lock()
        deviceList = loaded.list
        devices = loaded.devices
        signature = loaded.signature
        let handler = frameHandler
        if handler != nil { running = true }
        stateLock.unlock()
        guard handler != nil else { throw MultitouchError.noDevices }
        for device in devices {
            register?(device, contactCallback, Unmanaged.passUnretained(self).toOpaque())
            let status = startDevice?(device, 0) ?? -1
            guard status == 0 else {
                register?(device, nil, Unmanaged.passUnretained(self).toOpaque())
                stopDevices()
                throw MultitouchError.startFailed(status)
            }
            startedDevices.append(device)
        }
    }

    private func stopDevices() {
        stateLock.lock()
        let active = startedDevices
        startedDevices = []
        running = false
        stateLock.unlock()
        for device in active {
            register?(device, nil, Unmanaged.passUnretained(self).toOpaque())
            _ = stopDevice?(device)
        }
    }

    private func loadDeviceList() throws -> LoadedDevices {
        guard let list = createList?()?.takeRetainedValue() else {
            throw MultitouchError.noDevices
        }
        let count = CFArrayGetCount(list)
        let found = (0..<count).compactMap { CFArrayGetValueAtIndex(list, $0) }
        guard !found.isEmpty else { throw MultitouchError.noDevices }
        let flags = found.map { isBuiltIn?($0) == true ? "1" : "0" }.joined(separator: ",")
        return LoadedDevices(list: list, devices: found, signature: "\(found.count):\(flags)")
    }

    fileprivate func receive(_ frame: TouchFrame) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let running = self.running
            let handler = self.frameHandler
            self.stateLock.unlock()
            guard running, let handler else { return }
            handler(frame)
        }
    }

    private func symbol<T>(_ name: String, as type: T.Type) throws -> T {
        guard let pointer = dlsym(handle, name) else { throw MultitouchError.symbolUnavailable(name) }
        return unsafeBitCast(pointer, to: type)
    }
}
