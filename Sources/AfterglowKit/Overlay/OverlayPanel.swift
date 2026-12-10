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

    private var fallbackScreenFrame: CGRect {
        NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
    }

    /// 原方法保留：AX 坐标原点在左上，AppKit 窗口坐标原点在左下，这里做转换。
    public func place(belowCaret axRect: CGRect, viewportWidth: CGFloat, viewportHeight: CGFloat) {
        let screen = TrailGeometry.screenFrame(
            containingAX: CGPoint(x: axRect.minX, y: axRect.midY),
            screens: NSScreen.screens.map(\.frame),
            fallback: fallbackScreenFrame
        )
        let left = TrailGeometry.clamp(
            axRect.minX - 4, min: screen.minX, max: screen.maxX - viewportWidth
        )
        let axTop = axRect.maxY + TrailGeometry.caretLineGap
        let appKitY = screen.maxY - axTop - viewportHeight
        setFrame(
            NSRect(x: left, y: appKitY, width: viewportWidth, height: viewportHeight),
            display: true
        )
    }

    /// 方案清单的 rect 入口：两个 AX rect 经 `TrailGeometry.anchor` 归一后走锚点实现。
    @discardableResult
    public func place(
        spanningFrom startRect: CGRect,
        to endRect: CGRect,
        source: CaretSource = .directCaret
    ) -> TrailGeometry.PanelGeometry {
        place(
            spanningFrom: TrailGeometry.anchor(for: startRect, source: source),
            to: TrailGeometry.anchor(for: endRect, source: source)
        )
    }

    /// 轨迹面板：起点→当前光标的两个 AX 锚点决定动态 bounds（可能跨多行）。
    /// 返回绘制用的面板局部坐标；调用方据此设置 AfterglowView 的轨迹层。
    @discardableResult
    public func place(spanningFrom start: CGPoint, to end: CGPoint) -> TrailGeometry.PanelGeometry {
        let cappedEnd = TrailGeometry.capTrailEnd(
            start: start, end: end, maxLength: TrailGeometry.trailLengthLimit
        )
        let screen = TrailGeometry.screenFrame(
            containingAX: cappedEnd,
            screens: NSScreen.screens.map(\.frame),
            fallback: fallbackScreenFrame
        )
        let geometry = TrailGeometry.panelGeometry(start: start, end: cappedEnd, in: screen)
        setFrame(geometry.appKitFrame, display: true)
        return geometry
    }

    /// 无键入时的提醒锚点。NSEvent.mouseLocation 已是 AppKit 全局坐标，绝不再做 maxY 翻转。
    public func place(belowMouse point: CGPoint, viewportWidth: CGFloat, viewportHeight: CGFloat) {
        let screen = TrailGeometry.screenFrame(
            containingAppKit: point,
            screens: NSScreen.screens.map(\.frame),
            fallback: fallbackScreenFrame
        )
        let frame = TrailGeometry.mousePanelFrame(
            point: point,
            screen: screen,
            size: CGSize(width: viewportWidth, height: viewportHeight)
        )
        setFrame(frame, display: true)
    }
}
