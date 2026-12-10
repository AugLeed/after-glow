import ApplicationServices
import CoreGraphics
import Foundation

/// 全局键盘监听。
///
/// 隐私红线（不可妥协）：本文件只读取 keyCode、时间戳与「自动重复」标记，
/// 用于驱动节奏/力度反馈与本地击键计数。它 **绝不** 调用：
///   - CGEventKeyboardGetUnicodeString
///   - CGEvent.toString()
///   - 任何 IME / 剪贴板 / 无障碍文本读取 API
/// 因此输入的内容（文字、密码、账号）在本应用中不存在任何代码路径可以接触。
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

    /// 供审计/测试使用的只读声明：本类实际读取的事件字段白名单。
    public static let privacyFieldWhitelist: Set<String> = [
        "keyboardEventKeycode",
        "keyboardEventAutorepeat",
        "timestamp",
    ]

    private static let callback: CGEventTapCallBack = { _, _, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let monitor = Unmanaged<KeyboardMonitor>.fromOpaque(refcon).takeUnretainedValue()

        // 只取键位编号，不取字符；这是整个项目唯一读取键盘事件的地方。
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let timestamp = Double(event.timestamp) / 1_000_000_000.0

        monitor.handler?(KeyEvent(keyCode: UInt64(bitPattern: keyCode), isAutoRepeat: isRepeat, timestamp: timestamp))
        return Unmanaged.passUnretained(event)
    }

    @discardableResult
    public func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard tap == nil else { return true }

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
        ) else { return false }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)

        tap = newTap
        runLoopSource = source
        storedListening = true

        // 权限变更 / 系统事件可能临时禁用 tap，定期自检并恢复。
        let watchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, let tap = self.tap else { return }
            if !CGEvent.tapIsEnabled(tap: tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
        }
        RunLoop.main.add(watchdog, forMode: .common)
        self.watchdog = watchdog
        return true
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        watchdog?.invalidate()
        watchdog = nil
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
}
