import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.hid
import Security

/// 权限状态。只由只读系统查询得出，不含任何内容、不联网。
public enum PermissionState: String, Codable, CaseIterable, Equatable, Sendable {
    case ready
    case needsAccessibility
    case needsInputMonitoring
    case waitingForRestart
    case denied
}

/// 由 @Published 的 state 推导的界面展示（纯函数，可单测）。
/// 隐私页不再读静态计算属性——静态属性不触发 SwiftUI 刷新，这是「授权成功但显示未成功」的直接原因。
public enum PermissionDisplay {
    public static func accessibilityGranted(for state: PermissionState) -> Bool {
        state != .needsAccessibility
    }

    public static func inputMonitoringGranted(for state: PermissionState) -> Bool {
        state == .ready
    }

    public static func needsRestart(for state: PermissionState) -> Bool {
        state == .waitingForRestart || state == .denied
    }
}

/// 代码签名身份：只保存 cdhash / teamID 两个哈希与标识，不含任何用户内容。
public struct CodeSigningIdentity: Equatable, Sendable {
    public let cdhash: String
    public let teamID: String
    public init(cdhash: String, teamID: String) {
        self.cdhash = cdhash
        self.teamID = teamID
    }
}

/// 权限引导协调器。
///
/// 严格最小必要：只用两项权限——辅助功能（AX 光标定位 / 安全字段判定）与
/// 输入监控（cghidEventTap 监听）。只用只读系统查询 API 判定状态，只提供打开
/// 系统设置的入口，绝不调用会弹窗的 `AXIsProcessTrustedWithOptions`，
/// 不读取任何输入内容、不联网、不持久化诊断。
@MainActor
public final class PermissionCoordinator: ObservableObject {

    @Published public private(set) var state: PermissionState = .needsAccessibility
    /// ad-hoc 重签后 TCC 条目按 code requirement 绑定会失效，检测到签名变化时置位。
    @Published public private(set) var reAuthorizationNeeded = false

    /// 是否曾经引导过输入监控 but 用户仍未授权——用于避免反复弹窗。
    private var inputMonitoringPrompted = false

    private static let identityKey = "afterglow.lastCodeSigningIdentity"
    private static let processLaunchDate = Date()

    public static let reAuthorizationGuidance =
        "系统设置→隐私与安全性→辅助功能/输入监控 删除 Afterglow 旧条目 → 完全退出 App → 重开 → 重新授权"

    public init() {
        detectReSign()
        refresh()
    }

    /// 纯查询刷新状态；每次都从原生 API 重算，不缓存旧值、无副作用、无内容、无网络。
    @discardableResult
    public func refresh() -> PermissionState {
        let accessibility = Self.isAccessibilityGranted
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

        // 重新授权成功且真实 TCC 查询就绪后，清除重签提示并记录新签名身份。
        if next == .ready, reAuthorizationNeeded {
            reAuthorizationNeeded = false
            if let identity = Self.currentCodeSigningIdentity() { Self.store(identity) }
        }
        return next
    }

    /// 输入监控授权状态查询：IOHID 为主，CGPreflight 双查；任一判定已授予即视为就绪，
    /// 避免 ad-hoc 重签后某个 TCC 缓存接口返回旧值造成「已授权却显示未授权」。
    nonisolated public static var isInputMonitoringGranted: Bool {
        let hidGranted = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        if #available(macOS 10.15, *) {
            return hidGranted || CGPreflightListenEventAccess()
        }
        return hidGranted
    }

    /// 辅助功能授权状态查询：只读，绝不触发系统弹窗。
    nonisolated public static var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    /// 打开系统设置（辅助功能）。不再调用 AXIsProcessTrustedWithOptions：
    /// 它会弹窗，且 ad-hoc 重签后旧 TCC 条目失效，静默返回 false 恰恰是 Bug 2 的来源。
    @discardableResult
    public func requestAccessibility() -> Bool {
        openAccessibilitySettings()
        refresh()
        return Self.isAccessibilityGranted
    }

    /// 兼容菜单栏 / AppDelegate 的旧入口语义：转为打开系统设置，不发弹窗。
    @discardableResult
    public static func requestAccessibilityPermission() -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return false
        }
        NSWorkspace.shared.open(url)
        return false
    }

    /// 请求输入监控授权。仅由用户动作触发；未生效时打开系统设置并明确进入「需重启」态。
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

    // MARK: - 重签检测

    /// 比对 cdhash / teamID，与上次记录不同即标记「需重新授权」。
    /// 首次运行只记录不告警；不读取任何输入内容，也不联网。
    @discardableResult
    public func detectReSign() -> Bool {
        guard let identity = Self.currentCodeSigningIdentity() else { return false }
        let current = Self.encode(identity)
        let defaults = UserDefaults.standard
        if let previous = defaults.string(forKey: Self.identityKey) {
            if previous != current {
                reAuthorizationNeeded = true
                return true
            }
        } else {
            defaults.set(current, forKey: Self.identityKey)
        }
        return false
    }

    private static func encode(_ identity: CodeSigningIdentity) -> String {
        "\(identity.cdhash)|\(identity.teamID)"
    }

    private static func store(_ identity: CodeSigningIdentity) {
        UserDefaults.standard.set(encode(identity), forKey: identityKey)
    }

    /// 从本进程代码签名取 cdhash / teamID；取不到返回 nil，绝不因此崩溃。
    public static func currentCodeSigningIdentity() -> CodeSigningIdentity? {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode else { return nil }

        var rawInfo: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: 0), &rawInfo) == errSecSuccess,
              let info = rawInfo as? [String: Any] else { return nil }

        var cdhash = "unknown"
        if let hashes = info[kSecCodeInfoCdHashes as String] as? [Any],
           let first = hashes.first as? Data {
            cdhash = first.map { String(format: "%02x", $0) }.joined()
        }
        let teamID = (info[kSecCodeInfoTeamIdentifier as String] as? String) ?? "adhoc"
        return CodeSigningIdentity(cdhash: cdhash, teamID: teamID)
    }

    // MARK: - 诊断入口（仅 DEBUG，不进正式包）

    #if DEBUG
    /// scenePhase 由 SwiftUI 视图传入（Coordinator 无法读取 Environment）。仅 DEBUG 编译。
    public func debugDiagnosticsSummary(scenePhase: String) -> String {
        let identity = Self.currentCodeSigningIdentity()
        return [
            "AXIsProcessTrusted: \(Self.isAccessibilityGranted)",
            "IOHIDCheckAccess: \(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted)",
            "CGPreflightListenEventAccess: \(CGPreflightListenEventAccess())",
            "bundleIdentifier: \(Bundle.main.bundleIdentifier ?? "-")",
            "cdhash: \(identity?.cdhash ?? "-")",
            "teamID: \(identity?.teamID ?? "-")",
            "scenePhase: \(scenePhase)",
            "processLaunchDate: \(Self.processLaunchDate)",
            "state: \(state.rawValue)",
            "reAuthorizationNeeded: \(reAuthorizationNeeded)",
        ].joined(separator: "\n")
    }
    #endif
}
