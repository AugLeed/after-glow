import ApplicationServices
import CoreGraphics
import Foundation

/// tap 生命周期状态（纯枚举，无内容）。
public enum TapState: String, Codable, CaseIterable, Equatable, Sendable {
    case idle
    case starting
    case running
    case creationFailed
    case disabledBySystem
    case noEventsDetected
    case stopped
}

public enum TapFailure: String, Codable, Equatable, Sendable {
    case creationFailed
}

public enum StartResult: Equatable {
    case started
    case alreadyRunning
    case failed(reason: TapFailure)
}

/// tap 可观测快照：全部为值类型计数与状态枚举，不含键位 / 时间戳 / 内容 / bundle id。
public struct TapDiagnostics: Equatable, Sendable {
    public var state: TapState = .idle
    public var tapCreateFailures: Int = 0
    public var tapDisabledByTimeoutCount: Int = 0
    public var tapDisabledByUserInputCount: Int = 0
    public var eventsObserved: Int = 0
    public var reenables: Int = 0
    /// 只记恢复时刻（粗粒度诊断元数据），不记单次击键时刻，也不进入复制载荷。
    public var lastRecoveryAt: Date? = nil

    public init() {}
}

/// 心跳判定纯函数，便于无真实 tap 的单元测试。
public enum TapHealth {
    /// 系统近期有键盘活动、但本 tap 一个事件都没观察到 → 静默失效。
    /// 返回 nil 表示健康或用户离开（无需动作）。
    public static func evaluate(
        eventsObservedDelta: Int,
        systemIdleSeconds: Double,
        tapEnabled: Bool,
        systemActivityWindow: Double = 2.0
    ) -> TapState? {
        if !tapEnabled { return .disabledBySystem }
        if eventsObservedDelta == 0, systemIdleSeconds >= 0, systemIdleSeconds < systemActivityWindow {
            return .noEventsDetected
        }
        return nil
    }
}

/// 全局键盘监听。
///
/// 隐私红线（不可妥协）：本文件只读取 keyCode、时间戳与「自动重复」标记，
/// 用于驱动节奏/力度反馈与本地击键计数。它 **绝不** 调用：
///   - CGEventKeyboardGetUnicodeString
///   - CGEvent.toString()
///   - 任何 IME / 剪贴板 / 无障碍文本读取 API
/// 因此输入的内容（文字、密码、账号）在本应用中不存在任何代码路径可以接触。
/// 本轮修复：tap 创建/禁用/静默失效全部转成可查询的状态与计数，不再静默失败。
public final class KeyboardMonitor {

    public struct KeyEvent {
        public let keyCode: UInt64
        public let isAutoRepeat: Bool
        public let timestamp: TimeInterval
    }

    public typealias Handler = (KeyEvent) -> Void

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var watchdog: Timer?
    private let lock = NSLock()
    private var storedHandler: Handler?
    private var storedListening = false
    private var diagnostics = TapDiagnostics()
    private var lastHeartbeatObserved = 0
    private var recreateAttempts = 0

    /// 诊断变化回调（在调用线程触发；Coordinator 负责转到主线程聚合）。
    public var onDiagnostics: ((TapDiagnostics) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public var handler: Handler? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedHandler
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storedHandler = newValue
        }
    }

    public var isListening: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storedListening
    }

    public var currentDiagnostics: TapDiagnostics {
        lock.lock()
        defer { lock.unlock() }
        return diagnostics
    }

    /// 只清零计数，保留当前运行状态。
    public func resetDiagnostics() {
        lock.lock()
        let runningState = diagnostics.state
        diagnostics = TapDiagnostics()
        diagnostics.state = runningState
        let snapshot = diagnostics
        let callback = onDiagnostics
        lock.unlock()
        callback?(snapshot)
    }

    /// 供审计/测试使用的只读声明：本类实际读取的事件字段白名单。
    public static let privacyFieldWhitelist: Set<String> = [
        "keyboardEventKeycode",
        "keyboardEventAutorepeat",
        "timestamp",
    ]

    /// 清水方案指定的判活纯函数入口（转发给 TapHealth，便于无真实 tap 单测）。
    public static func evaluateHealth(
        eventsDelta: Int,
        systemIdleSeconds: Double,
        tapEnabled: Bool
    ) -> TapState? {
        TapHealth.evaluate(
            eventsObservedDelta: eventsDelta,
            systemIdleSeconds: systemIdleSeconds,
            tapEnabled: tapEnabled
        )
    }

    private static let callback: CGEventTapCallBack = { _, type, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let monitor = Unmanaged<KeyboardMonitor>.fromOpaque(refcon).takeUnretainedValue()

        switch type {
        case .tapDisabledByTimeout:
            monitor.handleTapDisabled(timeout: true)
        case .tapDisabledByUserInput:
            monitor.handleTapDisabled(timeout: false)
        default:
            // 只取键位编号，不取字符；这是整个项目唯一读取键盘事件的地方。
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let timestamp = Double(event.timestamp) / 1_000_000_000.0
            monitor.recordObservedEvent()
            monitor.handler?(KeyEvent(
                keyCode: UInt64(bitPattern: keyCode),
                isAutoRepeat: isRepeat,
                timestamp: timestamp
            ))
        }
        return Unmanaged.passUnretained(event)
    }

    @discardableResult
    public func start() -> StartResult {
        lock.lock()
        if tap != nil {
            lock.unlock()
            return .alreadyRunning
        }
        diagnostics.state = .starting
        let startingSnapshot = diagnostics
        let startCallback = onDiagnostics
        lock.unlock()
        startCallback?(startingSnapshot)

        let mask: CGEventMask =
            (CGEventMask(1) << CGEventType.keyDown.rawValue) |
            (CGEventMask(1) << CGEventType.keyUp.rawValue)

        guard let newTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: Self.callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            lock.lock()
            diagnostics.tapCreateFailures += 1
            diagnostics.state = .creationFailed
            let snapshot = diagnostics
            let callback = onDiagnostics
            lock.unlock()
            callback?(snapshot)
            return .failed(reason: .creationFailed)
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)

        lock.lock()
        if tap != nil {
            lock.unlock()
            CGEvent.tapEnable(tap: newTap, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            return .alreadyRunning
        }
        tap = newTap
        runLoopSource = source
        storedListening = true
        diagnostics.state = .running
        lastHeartbeatObserved = diagnostics.eventsObserved
        let snapshot = diagnostics
        let callback = onDiagnostics
        lock.unlock()

        let watchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.heartbeat()
        }
        RunLoop.main.add(watchdog, forMode: .common)
        lock.lock()
        self.watchdog = watchdog
        lock.unlock()

        callback?(snapshot)
        return .started
    }

    public func stop() {
        lock.lock()
        watchdog?.invalidate()
        watchdog = nil
        teardownLocked()
        diagnostics.state = .stopped
        let snapshot = diagnostics
        let callback = onDiagnostics
        lock.unlock()
        callback?(snapshot)
    }

    // MARK: - 私有

    /// 调用方须已持锁。
    private func teardownLocked() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
        }
        tap = nil
        runLoopSource = nil
        storedListening = false
    }

    private func recordObservedEvent() {
        lock.lock()
        diagnostics.eventsObserved += 1
        if diagnostics.state == .noEventsDetected || diagnostics.state == .disabledBySystem {
            diagnostics.state = .running
        }
        let snapshot = diagnostics
        let callback = onDiagnostics
        lock.unlock()
        callback?(snapshot)
    }

    /// 系统回调报告 tap 被禁用：计数 + 主线程重新启用（不在回调线程重入）。
    private func handleTapDisabled(timeout: Bool) {
        lock.lock()
        if timeout {
            diagnostics.tapDisabledByTimeoutCount += 1
        } else {
            diagnostics.tapDisabledByUserInputCount += 1
        }
        diagnostics.state = .disabledBySystem
        let activeTap = tap
        let snapshot = diagnostics
        let callback = onDiagnostics
        lock.unlock()
        callback?(snapshot)

        guard let activeTap else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self.tap === activeTap else {
                self.lock.unlock()
                return
            }
            CGEvent.tapEnable(tap: activeTap, enable: true)
            self.diagnostics.reenables += 1
            self.diagnostics.lastRecoveryAt = Date()
            self.diagnostics.state = .running
            let snapshot = self.diagnostics
            let callback = self.onDiagnostics
            self.lock.unlock()
            callback?(snapshot)
        }
    }

    /// 每 2 秒心跳：对比系统键盘活动与自身观测，识别“tap 存在但收不到事件”的静默失效。
    private func heartbeat() {
        lock.lock()
        guard let activeTap = tap, storedListening else {
            lock.unlock()
            return
        }
        let observed = diagnostics.eventsObserved
        let delta = observed - lastHeartbeatObserved
        lastHeartbeatObserved = observed
        lock.unlock()

        let enabled = CGEvent.tapIsEnabled(tap: activeTap)
        let systemIdle = CGEventSource.secondsSinceLastEventType(
            .combinedSessionState,
            eventType: .keyDown
        )

        if let suggested = Self.evaluateHealth(
            eventsDelta: delta,
            systemIdleSeconds: systemIdle,
            tapEnabled: enabled
        ) {
            switch suggested {
            case .disabledBySystem:
                lock.lock()
                diagnostics.state = .disabledBySystem
                let snapshot = diagnostics
                let callback = onDiagnostics
                lock.unlock()
                callback?(snapshot)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    guard self.tap === activeTap else {
                        self.lock.unlock()
                        return
                    }
                    CGEvent.tapEnable(tap: activeTap, enable: true)
                    self.diagnostics.reenables += 1
                    self.diagnostics.lastRecoveryAt = Date()
                    self.diagnostics.state = .running
                    let snapshot = self.diagnostics
                    let callback = self.onDiagnostics
                    self.lock.unlock()
                    callback?(snapshot)
                }
            case .noEventsDetected:
                scheduleRecreate()
            default:
                break
            }
        } else if delta > 0 {
            // 观测到事件：确认健康并清空重建计数。
            lock.lock()
            diagnostics.state = .running
            recreateAttempts = 0
            let snapshot = diagnostics
            let callback = onDiagnostics
            lock.unlock()
            callback?(snapshot)
        }
    }

    /// 静默失效时最多重建 3 次，带退避；仍失败则停留在 .noEventsDetected 供 UI 提示。
    private func scheduleRecreate() {
        lock.lock()
        if recreateAttempts >= 3 {
            diagnostics.state = .noEventsDetected
            let snapshot = diagnostics
            let callback = onDiagnostics
            lock.unlock()
            callback?(snapshot)
            return
        }
        recreateAttempts += 1
        let attempt = recreateAttempts
        lock.unlock()

        let delays = [0.5, 1.0, 2.0]
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt - 1]) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.watchdog?.invalidate()
            self.watchdog = nil
            self.teardownLocked()
            self.lock.unlock()

            if case .failed = self.start() {
                self.lock.lock()
                self.diagnostics.state = .noEventsDetected
                let snapshot = self.diagnostics
                let callback = self.onDiagnostics
                self.lock.unlock()
                callback?(snapshot)
            }
        }
    }
}
