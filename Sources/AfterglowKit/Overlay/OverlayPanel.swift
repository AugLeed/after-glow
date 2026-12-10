import AppKit

/// 无边框、非激活、浮于所有空间之上的半透明面板。
/// - ignoresMouseEvents：不拦鼠标、不抢点击
/// - .nonactivatingPanel：不抢焦点
/// - clear background + isOpaque false：只画该画的微光
public final class OverlayPanel: NSPanel {
    /// v0.6.1 当前是否处于气泡专用尺寸模式（bubblePanelSize）。
    /// 记录模式，避免 followBubble 每帧 setFrame 抖动。
    public private(set) var usesBubbleSize = false

    public init() {
        super.init(
            contentRect: NSRect(
                x: 0, y: 0, width: 260, height: TrailGeometry.panelHeight
            ),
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

    /// v0.4 气泡跟随的唯一面板写入口：参数只接受 AppKit 全局坐标（左下原点、Y 向上）。
    /// mouse 一路直接传 NSEvent.mouseLocation，不翻 Y；caret 一路在 BubbleFollow 内翻一次。
    public func place(at appKitOrigin: CGPoint) {
        let screen = TrailGeometry.screenFrame(
            containingAppKit: appKitOrigin,
            screens: NSScreen.screens.map(\.frame),
            fallback: fallbackScreenFrame
        )
        let size = frame.size
        let left = TrailGeometry.clamp(appKitOrigin.x, min: screen.minX, max: screen.maxX - size.width)
        let bottom = TrailGeometry.clamp(appKitOrigin.y, min: screen.minY, max: screen.maxY - size.height)
        setFrame(NSRect(x: left, y: bottom, width: size.width, height: size.height), display: true)
    }

    /// v0.6.1 气泡出现时切到专用尺寸：保留当前原点，只改 size；已是该模式则不动。
    public func ensureBubbleSize() {
        guard !usesBubbleSize else { return }
        var f = frame
        f.size = TrailGeometry.bubblePanelSize
        setFrame(f, display: true)
        usesBubbleSize = true
    }

    /// v0.6.1 气泡清空后恢复默认轨迹尺寸；下一次 place(spanningFrom:to:) 会写完整 frame。
    public func clearBubbleSize() {
        guard usesBubbleSize else { return }
        var f = frame
        f.size = CGSize(width: 260, height: TrailGeometry.panelHeight)
        setFrame(f, display: true)
        usesBubbleSize = false
    }

    /// 原方法保留：AX 坐标原点在左上，AppKit 窗口坐标原点在左下，这里做转换。
    public func place(belowCaret axRect: CGRect, viewportWidth: CGFloat, viewportHeight: CGFloat) {
        let origin = BubbleFollow.caretPanelOrigin(
            axRect: axRect,
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight,
            screens: NSScreen.screens.map(\.frame),
            fallback: fallbackScreenFrame
        )
        setFrame(
            NSRect(x: origin.x, y: origin.y, width: viewportWidth, height: viewportHeight),
            display: true
        )
        usesBubbleSize = false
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
        let screen = TrailGeometry.screenFrame(
            containingAX: end,
            screens: NSScreen.screens.map(\.frame),
            fallback: fallbackScreenFrame
        )
        let geometry = TrailGeometry.trailGeometry(start: start, end: end, in: screen)
        setFrame(geometry.appKitFrame, display: true)
        usesBubbleSize = false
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
        usesBubbleSize = false
    }
}
