import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct PrivacyStatus {
    public let accessibilityGranted: Bool
    public let screenLocked: Bool
    public let fullscreen: Bool
    public let secureInput: Bool
    public let sensitiveApplication: Bool
    public let idleSeconds: Double

    /// 视觉隐身：不显示任何贴光标的动效。
    public var shouldHide: Bool {
        screenLocked || secureInput || sensitiveApplication
    }

    /// 提醒抑制：全屏/演示、锁屏、密码框、离开状态都不触发也不补发。
    public func shouldSuppressReminder(idleThreshold: Double) -> Bool {
        shouldHide || fullscreen || idleSeconds > idleThreshold
    }
}

/// 敏感场景检测与权限状态。全部为只读系统查询，不涉及任何输入内容。
public final class PrivacyGuard {
    /// 默认隐身的应用（密码管理器等）。可在设置里增补。
    public static let defaultSensitiveBundles: Set<String> = [
        "com.apple.keychainaccess",
        "com.1password.1password",
        "com.bitwarden.desktop",
        "com.lastpass.LastPass",
        "com.apple.Passwords",
    ]

    public var sensitiveBundleIDs: Set<String> = PrivacyGuard.defaultSensitiveBundles

    public init() {}

    public static var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    /// 触发系统的辅助功能授权弹窗（仅首次引导时使用）。
    @discardableResult
    public static func requestAccessibilityPermission(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// `secureInput` 由 CaretLocator 的 AXSecureTextField 角色检测提供，
    /// 本类只做系统级场景查询，不读取任何文本。
    public func status(secureInput: Bool = false, idleThreshold: Double = 60) -> PrivacyStatus {
        PrivacyStatus(
            accessibilityGranted: Self.isAccessibilityGranted,
            screenLocked: Self.isScreenLocked(),
            fullscreen: Self.isFrontmostFullscreen(),
            secureInput: secureInput,
            sensitiveApplication: isSensitiveFrontmost(),
            idleSeconds: Self.secondsSinceLastInput()
        )
    }

    public static func isScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["ScreenIsLocked"] as? Bool) ?? false
    }

    /// 用事件源推断空闲时长：同时覆盖键盘与鼠标。
    public static func secondsSinceLastInput() -> Double {
        let keyboard = CGEventSource.secondsSinceLastEventType(
            .combinedSessionState,
            eventType: .keyDown
        )
        let mouse = CGEventSource.secondsSinceLastEventType(
            .combinedSessionState,
            eventType: .leftMouseDown
        )
        return min(keyboard, mouse)
    }

    /// 全屏 / 演示检测：前台进程的某个窗口铺满整块屏幕即视为敏感。
    public static func isFrontmostFullscreen() -> Bool {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return false }

        return windows.contains { window in
            guard let ownerPID = window[kCGWindowOwnerPID as String] as? Int32,
                  ownerPID == pid,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? Double,
                  let y = bounds["Y"] as? Double,
                  let width = bounds["Width"] as? Double,
                  let height = bounds["Height"] as? Double else { return false }
            let frame = CGRect(x: x, y: y, width: width, height: height)
            return NSScreen.screens.contains { screen in
                screen.frame.equalTo(frame) || screen.visibleFrame.equalTo(frame)
            }
        }
    }

    private func isSensitiveFrontmost() -> Bool {
        guard let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
            return false
        }
        return sensitiveBundleIDs.contains(bundleID)
    }
}
