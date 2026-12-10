import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// 权限状态。只由只读系统查询得出，不含任何内容、不联网。
public enum PermissionState: String, Codable, CaseIterable, Equatable, Sendable {
    case ready
    case needsAccessibility
    case needsInputMonitoring
    case waitingForRestart
    case denied
}

/// 权限引导协调器。
///
/// 严格最小必要：只用两项权限——辅助功能（AX 光标定位 / 安全字段判定）与
/// 输入监控（cghidEventTap 监听）。只用系统查询 API 判定状态，只提供打开
/// 系统设置与请求授权的入口，不读取任何输入内容、不联网、不持久化诊断。
public final class PermissionCoordinator: ObservableObject {

    @Published public private(set) var state: PermissionState = .needsAccessibility

    /// 是否已经引导过输入监控但用户仍未授权——用于避免反复弹窗。
    private var inputMonitoringPrompted = false

    public init() {
        refresh()
    }

    /// 纯查询刷新状态；无副作用、无内容、无网络。
    @discardableResult
    public func refresh() -> PermissionState {
        let accessibility = AXIsProcessTrusted()
        let inputMonitoring = Self.isInputMonitoringGranted

        let next: PermissionState
        if !accessibility {
            next = .needsAccessibility
        } else if !inputMonitoring {
            next = inputMonitoringPrompted ? .denied : .needsInputMonitoring
        } else {
            next = .ready
        }

        if state != next { state = next }
        return next
    }

    /// 输入监控授权状态查询（macOS 10.15+，文档化 API）。
    public static var isInputMonitoringGranted: Bool {
        if #available(macOS 10.15, *) {
            return CGPreflightListenEventAccess()
        }
        return true
    }

    /// 辅助功能授权状态查询。
    public static var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    /// 触发辅助功能授权弹窗（仅首次引导）。
    @discardableResult
    public func requestAccessibility() -> Bool {
        Self.requestAccessibilityPermission()
        refresh()
        return Self.isAccessibilityGranted
    }

    @discardableResult
    public static func requestAccessibilityPermission() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// 请求输入监控授权。
    ///
    /// `CGRequestListenEventAccess()` 是文档化的请求 API（系统可能因 TCC
    /// 只弹一次）；未生效时打开系统设置深链接，引导用户手动添加本应用并重启。
    /// 不在启动时无解释地调用——由用户动作（菜单 / 设置按钮）触发。
    @discardableResult
    public func requestInputMonitoring() -> Bool {
        inputMonitoringPrompted = true
        var granted = false
        if #available(macOS 10.15, *) {
            granted = CGRequestListenEventAccess()
        }
        if !granted {
            openInputMonitoringSettings()
            state = .waitingForRestart
        } else {
            refresh()
        }
        return granted
    }

    public func openInputMonitoringSettings() {
        openSettingsPane("Privacy_ListenEvent")
    }

    public func openAccessibilitySettings() {
        openSettingsPane("Privacy_Accessibility")
    }

    private func openSettingsPane(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
