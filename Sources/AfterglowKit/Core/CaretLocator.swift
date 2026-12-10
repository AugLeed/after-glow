import AppKit
import ApplicationServices
import Foundation

public struct CaretInfo {
    /// 辅助功能返回的全局屏幕坐标（原点在左上），nil 表示当前焦点不是文本输入框。
    public let rect: CGRect?
    public let bundleIdentifier: String?
    public let role: String?
    public let isSecure: Bool
}

/// 通过辅助功能 API 获取光标/选中文本的位置，用于把动效贴在光标下方而不遮字。
/// 只读取位置与角色信息，不读取文本内容。
public final class CaretLocator {
    public init() {}

    public func currentCaret() -> CaretInfo {
        let system = AXUIElementCreateSystemWide()
        var focusedCF: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            system,
            kAXFocusedUIElementAttribute as CFString,
            &focusedCF
        )
        guard result == .success, let focusedCF else {
            return CaretInfo(rect: nil, bundleIdentifier: nil, role: nil, isSecure: false)
        }
        let element = focusedCF as! AXUIElement

        let role = stringAttribute(kAXRoleAttribute, from: element)
        let roleDescription = stringAttribute(kAXRoleDescriptionAttribute, from: element)
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        var secure = false
        if role == "AXSecureTextField" { secure = true }
        if let desc = roleDescription?.lowercased(),
           desc.contains("password") || desc.contains("密码") || desc.contains("secure text") {
            secure = true
        }
        if !secure { secure = hasSecureAncestor(element) }

        let rect = caretRect(for: element)
        return CaretInfo(rect: rect, bundleIdentifier: bundleID, role: role, isSecure: secure)
    }

    // MARK: - 私有辅助

    private func caretRect(for element: AXUIElement) -> CGRect? {
        guard let value = attribute(kAXSelectedTextRangeAttribute, from: element),
              let range = cfRange(from: value) else { return nil }

        if let direct = bounds(for: range, in: element), direct.width > 0 {
            return direct
        }

        // 空选区（纯光标）有时返回零宽矩形：退而求其次取前一个字符的右边缘。
        if range.location > 0 {
            let previous = CFRange(location: range.location - 1, length: 1)
            if let fallback = bounds(for: previous, in: element) {
                return CGRect(x: fallback.maxX, y: fallback.minY, width: 0, height: fallback.height)
            }
        }
        return nil
    }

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

    private func attribute(_ name: String, from element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func stringAttribute(_ name: String, from element: AXUIElement) -> String? {
        guard let value = attribute(name, from: element) as? String else { return nil }
        return value
    }

    private func hasSecureAncestor(_ element: AXUIElement) -> Bool {
        var current = element
        for _ in 0..<6 {
            var parentCF: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                current,
                kAXParentAttribute as CFString,
                &parentCF
            ) == .success, let parentCF else { return false }
            let parent = parentCF as! AXUIElement
            if stringAttribute(kAXRoleAttribute, from: parent) == "AXSecureTextField" { return true }
            current = parent
        }
        return false
    }
}
