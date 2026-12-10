import AppKit
import ApplicationServices
import Foundation

/// 光标位置的来源（纯元数据，供分层降级诊断计数）。
public enum CaretSource: String, Codable, CaseIterable, Equatable, Sendable {
    case selectedRangeBounds
    case previousCharacterEdge
    case visibleRangeBounds
    case focusedElementFrame
    case ancestorFrame
    case none
}

public struct CaretInfo {
    /// 辅助功能返回的全局屏幕坐标（原点在左上），nil 表示当前焦点拿不到可用几何。
    public let rect: CGRect?
    public let bundleIdentifier: String?
    public let role: String?
    public let isSecure: Bool
    public let source: CaretSource
}

/// 分层降级的内存态计数：只有枚举与计数，不含坐标 / 内容，重启即清零。
public struct CaretDiagnostics: Equatable {
    public var attempts: [CaretSource: Int] = [:]
    public var successes: [CaretSource: Int] = [:]
    public var nilRectCount: Int = 0
    public var lastUsed: CaretSource = .none

    public init() {}

    public mutating func reset() {
        self = CaretDiagnostics()
    }
}

/// 可注入的候选层提供者，便于在没有真实 AX 环境时单测降级顺序。
public protocol CaretProviding {
    func candidates() -> [(source: CaretSource, resolve: () -> CGRect?)]
}

public enum CaretResolver {
    /// 纯函数：惰性逐层求值，取第一个可用 rect。
    public static func firstAvailable(
        from provider: CaretProviding,
        onAttempt: ((CaretSource) -> Void)? = nil
    ) -> (source: CaretSource, rect: CGRect)? {
        for candidate in provider.candidates() {
            onAttempt?(candidate.source)
            if let rect = candidate.resolve() {
                return (candidate.source, rect)
            }
        }
        return nil
    }
}

/// 通过辅助功能 API 获取光标/选中文本的位置，用于把动效贴在光标下方而不遮字。
/// 只读取位置与角色等数值/枚举信息，不读取文本内容。
///
/// 本轮修复：单一条目拿到 `kAXSelectedTextRange` 才定位过窄，改为分层降级：
/// 选中范围 → 可见范围 → 焦点元素几何 → 祖先几何 → 放弃（宁可隐藏也不乱猜）。
public final class CaretLocator {

    /// 每次定位后回报来源，仅用于内存态计数（不含坐标或内容）。
    public var onCaretSource: ((CaretSource) -> Void)?
    public var onCaretDiagnostics: ((CaretDiagnostics) -> Void)?
    public private(set) var diagnostics = CaretDiagnostics()

    private var currentElement: AXUIElement?

    public init() {}

    public func resetDiagnostics() {
        diagnostics.reset()
        onCaretDiagnostics?(diagnostics)
    }

    public func currentCaret() -> CaretInfo {
        let system = AXUIElementCreateSystemWide()
        var focusedCF: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            system,
            kAXFocusedUIElementAttribute as CFString,
            &focusedCF
        )
        guard result == .success, let focusedCF else {
            currentElement = nil
            diagnostics.nilRectCount += 1
            onCaretDiagnostics?(diagnostics)
            let info = CaretInfo(
                rect: nil, bundleIdentifier: nil, role: nil, isSecure: false, source: .none
            )
            onCaretSource?(.none)
            return info
        }
        let element = focusedCF as! AXUIElement
        currentElement = element

        let role = stringAttribute(kAXRoleAttribute, from: element)
        let roleDescription = stringAttribute(kAXRoleDescriptionAttribute, from: element)
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let secure = isSecureElement(element, role: role, roleDescription: roleDescription)

        var snapshot = diagnostics
        let located = CaretResolver.firstAvailable(from: self) { source in
            snapshot.attempts[source, default: 0] += 1
        }
        if let located {
            snapshot.successes[located.source, default: 0] += 1
            snapshot.lastUsed = located.source
        } else {
            // 拿不到就不猜位置：Coordinator 会隐藏浮层。
            snapshot.nilRectCount += 1
        }
        diagnostics = snapshot
        onCaretDiagnostics?(snapshot)

        let info = CaretInfo(
            rect: located?.rect,
            bundleIdentifier: bundleID,
            role: role,
            isSecure: secure,
            source: located?.source ?? .none
        )
        onCaretSource?(info.source)
        return info
    }

    // MARK: - 分层降级

    private func selectedRangeBounds(for element: AXUIElement) -> CGRect? {
        guard let value = attribute(kAXSelectedTextRangeAttribute, from: element),
              let range = cfRange(from: value),
              let rect = bounds(for: range, in: element),
              rect.width > 0 else { return nil }
        return rect
    }

    private func previousCharacterEdge(for element: AXUIElement) -> CGRect? {
        guard let value = attribute(kAXSelectedTextRangeAttribute, from: element),
              let range = cfRange(from: value),
              range.location > 0 else { return nil }
        let previous = CFRange(location: range.location - 1, length: 1)
        guard let fallback = bounds(for: previous, in: element) else { return nil }
        return CGRect(
            x: fallback.maxX,
            y: fallback.minY,
            width: 0,
            height: fallback.height
        )
    }

    private func visibleRangeBounds(for element: AXUIElement) -> CGRect? {
        guard let value = attribute(kAXVisibleCharacterRangeAttribute, from: element),
              let range = cfRange(from: value) else { return nil }
        return bounds(for: range, in: element)
    }

    private func firstAncestorFrame(for element: AXUIElement) -> CGRect? {
        var current = element
        for _ in 0..<6 {
            guard let parent = parent(of: current) else { break }
            if let frame = frame(for: parent) { return frame }
            current = parent
        }
        return nil
    }

    // MARK: - 私有辅助：全部只读数值 / 枚举，不读内容

    private func bounds(for range: CFRange, in element: AXUIElement) -> CGRect? {
        var mutableRange = range
        guard let axRange = AXValueCreate(.cfRange, &mutableRange) else { return nil }
        var boundsCF: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            axRange,
            &boundsCF
        )
        guard status == .success, let boundsCF else { return nil }
        let axValue = boundsCF as! AXValue
        guard AXValueGetType(axValue) == .cgRect else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(axValue, .cgRect, &rect) else { return nil }
        return rect
    }

    private func cfRange(from value: CFTypeRef) -> CFRange? {
        let ax = value as! AXValue
        guard AXValueGetType(ax) == .cfRange else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(ax, .cfRange, &range) else { return nil }
        return range
    }

    private func frame(for element: AXUIElement) -> CGRect? {
        guard let positionValue = attribute(kAXPositionAttribute, from: element),
              let sizeValue = attribute(kAXSizeAttribute, from: element),
              let point = cgPoint(from: positionValue),
              let size = cgSize(from: sizeValue),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: point, size: size)
    }

    private func cgPoint(from value: CFTypeRef) -> CGPoint? {
        let ax = value as! AXValue
        guard AXValueGetType(ax) == .cgPoint else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(ax, .cgPoint, &point) else { return nil }
        return point
    }

    private func cgSize(from value: CFTypeRef) -> CGSize? {
        let ax = value as! AXValue
        guard AXValueGetType(ax) == .cgSize else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(ax, .cgSize, &size) else { return nil }
        return size
    }

    private func attribute(_ name: String, from element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    private func stringAttribute(_ name: String, from element: AXUIElement) -> String? {
        attribute(name, from: element) as? String
    }

    private func parent(of element: AXUIElement) -> AXUIElement? {
        var parentCF: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXParentAttribute as CFString,
            &parentCF
        ) == .success, let parentCF else { return nil }
        let parent = parentCF as! AXUIElement
        return parent
    }

    // MARK: - 安全字段判定

    private func isSecureElement(
        _ element: AXUIElement,
        role: String?,
        roleDescription: String?
    ) -> Bool {
        if role == "AXSecureTextField" { return true }
        if stringAttribute(kAXSubroleAttribute, from: element) == kAXSecureTextFieldSubrole {
            return true
        }
        if let desc = roleDescription?.lowercased(),
           desc.contains("password") || desc.contains("密码") || desc.contains("secure text") {
            return true
        }
        return hasSecureAncestor(element)
    }

    private func hasSecureAncestor(_ element: AXUIElement) -> Bool {
        var current = element
        for _ in 0..<6 {
            guard let parent = parent(of: current) else { return false }
            if stringAttribute(kAXRoleAttribute, from: parent) == "AXSecureTextField" { return true }
            if stringAttribute(kAXSubroleAttribute, from: parent) == kAXSecureTextFieldSubrole {
                return true
            }
            if let desc = stringAttribute(kAXRoleDescriptionAttribute, from: parent)?.lowercased(),
               desc.contains("password") || desc.contains("密码") || desc.contains("secure text") {
                return true
            }
            current = parent
        }
        return false
    }
}

// MARK: - CaretProviding

extension CaretLocator: CaretProviding {
    public func candidates() -> [(source: CaretSource, resolve: () -> CGRect?)] {
        guard let element = currentElement else { return [] }
        return [
            (.selectedRangeBounds, { self.selectedRangeBounds(for: element) }),
            (.previousCharacterEdge, { self.previousCharacterEdge(for: element) }),
            (.visibleRangeBounds, { self.visibleRangeBounds(for: element) }),
            (.focusedElementFrame, { self.frame(for: element) }),
            (.ancestorFrame, { self.firstAncestorFrame(for: element) }),
        ]
    }
}
