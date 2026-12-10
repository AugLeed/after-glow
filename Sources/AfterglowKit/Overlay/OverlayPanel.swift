import AppKit

/// 无边框、非激活、浮于所有空间之上的半透明面板。
/// - ignoresMouseEvents：不拦鼠标、不抢点击
/// - .nonactivatingPanel：不抢焦点
/// - clear background + isOpaque false：只画该画的微光
public final class OverlayPanel: NSPanel {
    public init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 72),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        animationBehavior = .none
    }

    /// AX 坐标原点在左上，AppKit 窗口坐标原点在左下，这里做转换。
    public func place(belowCaret axRect: CGRect, viewportWidth: CGFloat, viewportHeight: CGFloat) {
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: axRect.minX, y: axRect.midY)) }
            ?? NSScreen.main
        let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)

        let left = min(max(axRect.minX - 4, screenFrame.minX), screenFrame.maxX - viewportWidth)
        let axTop = axRect.maxY + 3
        let appKitY = screenFrame.maxY - axTop - viewportHeight
        let frame = NSRect(x: left, y: appKitY, width: viewportWidth, height: viewportHeight)
        setFrame(frame, display: true)
    }
}
