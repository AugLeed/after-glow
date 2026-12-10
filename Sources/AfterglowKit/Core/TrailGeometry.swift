import CoreGraphics
import Foundation

/// 轨迹与面板的纯坐标几何：锚点归一、AX↔AppKit 转换、屏幕选择、画布 clamp、局部坐标。
/// 全部是值类型计算，不触碰 NSScreen / AX，便于单测。
public enum TrailGeometry {
    // 用户已拍板的默认值
    public static let lineTolerance: CGFloat = 6            // 同行判定 max(6, 0.6 × 行高)
    public static let lineHeightRatio: CGFloat = 0.6
    public static let trailLineWidth: CGFloat = 2           // 轨迹线宽
    public static let trailLengthLimit: CGFloat = 320       // 单行轨迹长度上限（截尾保头部）
    /// 轨迹画在 caret rect 下缘再往下 3pt：这才是下划线，不是上划线。
    public static let caretLineGap: CGFloat = 3
    /// 拿不到 AX 几何时鼠标兜底 caret 的假想行高（只用于几何，不读内容）。
    public static let caretFallbackHeight: CGFloat = 18
    public static let mouseOffsetX: CGFloat = 12            // 气泡相对鼠标右移
    public static let mouseOffsetY: CGFloat = 14            // 气泡相对鼠标下移

    // v0.6 下划线坐标系：面板顶边 = caret 行下边缘；view.isFlipped=true，y 向下增大。
    // 锚点（caret 下缘 +3pt）的局部 y 就是 0 —— 绝不在 baseY-12 画上划线。
    public static let underlineY: CGFloat = 0
    public static let barHeight: CGFloat = 2.4
    public static let barCorner: CGFloat = 1.2
    /// 下划线以下、专供粒子下落的带（vy 恒正）。
    public static let fallLaneHeight: CGFloat = 30
    public static let bubbleGap: CGFloat = 2
    public static let bubbleHeight: CGFloat = 18

    // 面板内边距与上限：顶部不再留白，全部空间留给下落带与最多 5 个气泡。
    public static let panelInsetX: CGFloat = 16
    public static let panelInsetTop: CGFloat = 0
    public static let panelInsetBottom: CGFloat = 140
    public static let particleBandBottom: CGFloat = fallLaneHeight
    public static let panelMaxWidth: CGFloat = 1200
    public static let panelMaxHeight: CGFloat = 240
    public static let panelHeight: CGFloat = 140
    public static let mousePanelSize = CGSize(width: 260, height: panelHeight)

    // 气泡在面板（isFlipped = true，左上原点）内的局部锚点
    public static let caretBubbleAnchor = CGPoint(x: 4, y: 36)
    public static let mouseBubbleAnchor = CGPoint(x: 4, y: 4)

    /// v0.6.1 气泡专用面板尺寸：与窄轨迹面板解耦，保证 5 槽气泡完整可见。
    /// 高度 = caretBubbleAnchor.y(36) + 5×(bubbleHeight 18 + bubbleGap 2) + 余量 4 = 140。
    public static let bubblePanelSize = CGSize(
        width: 260,
        height: caretBubbleAnchor.y + 5 * (bubbleHeight + bubbleGap) + 4
    )

    /// 气泡绘制宽度上限：不得超过面板宽扣除左锚点与右边距，否则会被 panel 边界裁掉。
    public static func bubbleMaxWidth(anchorX: CGFloat = caretBubbleAnchor.x) -> CGFloat {
        bubblePanelSize.width - anchorX - 4
    }

    /// 气泡绘制宽度：文字自适应，但绝不超面板上限。
    public static func bubbleWidth(textWidth: CGFloat) -> CGFloat {
        min(bubbleMaxWidth(), textWidth + 42)
    }

    public struct PanelGeometry {
        public let axFrame: CGRect
        public let appKitFrame: CGRect
        public let startLocal: CGPoint
        public let endLocal: CGPoint

        public init(
            axFrame: CGRect,
            appKitFrame: CGRect,
            startLocal: CGPoint,
            endLocal: CGPoint
        ) {
            self.axFrame = axFrame
            self.appKitFrame = appKitFrame
            self.startLocal = startLocal
            self.endLocal = endLocal
        }
    }

    // MARK: - 锚点

    /// 精确来源取行首下沿 + 间隙（不遮字）；frame 来源取元素底边内缩 2pt（诚实降级）。
    public static func anchor(for rect: CGRect, source: CaretSource) -> CGPoint {
        switch source {
        case .frame:
            return CGPoint(x: rect.minX + 2, y: rect.maxY - 2 + caretLineGap)
        case .directCaret, .marker, .textRect, .mouse, .none:
            return CGPoint(x: rect.minX, y: rect.maxY + caretLineGap)
        }
    }

    // MARK: - 坐标转换

    /// Electron/Chromium 的 AXBoundsForRange 可能返回窗口局部坐标（左上原点、Y 向下）。
    /// 按方案公式给出两个全局候选：
    /// - 翻转：globalY = winY + winH - localY - caretH
    /// - 直加：globalY = winY + localY
    public static func caretGlobalCandidates(local: CGRect, windowFrame: CGRect) -> [CGRect] {
        let flipped = CGRect(
            x: windowFrame.minX + local.minX,
            y: windowFrame.maxY - local.minY - local.height,
            width: local.width,
            height: local.height
        )
        let direct = CGRect(
            x: windowFrame.minX + local.minX,
            y: windowFrame.minY + local.minY,
            width: local.width,
            height: local.height
        )
        return [flipped, direct]
    }

    /// 双候选择优：落在宿主窗口全局 frame 内且在屏；都不满足则退回首候选（翻转）。
    /// 多屏用传入的窗口全局 frame，不硬编码主屏高度。
    public static func caretGlobalRect(
        local: CGRect,
        windowFrame: CGRect,
        screens: [CGRect]
    ) -> CGRect? {
        let candidates = caretGlobalCandidates(local: local, windowFrame: windowFrame)
        func isPlausible(_ rect: CGRect) -> Bool {
            let center = CGPoint(x: rect.midX, y: rect.midY)
            guard windowFrame.contains(center) else { return false }
            return screens.isEmpty || screens.contains { $0.contains(center) }
        }
        return candidates.first(where: isPlausible) ?? candidates.first
    }

    /// 鼠标（AppKit 左下原点）→ AX 全局（左上原点）的兜底 caret rect。绝不翻转鼠标本身两次。
    public static func axRectFromMouse(_ point: CGPoint, screen: CGRect, height: CGFloat) -> CGRect {
        CGRect(x: point.x, y: screen.maxY - point.y - height, width: 0, height: height)
    }

    /// hit-test 命中的可编辑元素 frame（AX 左上原点）→ caret rect。
    /// 取 frame 下缘的零宽竖线，按屏幕做有界 clamp；只做几何，不读任何内容。
    /// screen 为 AppKit（左下原点），判屏时把 AX 点翻一次。
    public static func axRectFromHitTestElement(frame: CGRect, screen: CGRect) -> CGRect {
        let height = frame.height > 0 ? min(frame.height, caretFallbackHeight) : caretFallbackHeight
        var rect = CGRect(
            x: frame.minX + 2,
            y: frame.maxY - height,
            width: 0,
            height: height
        )
        let centerAX = CGPoint(x: rect.midX, y: rect.midY)
        if !screen.contains(appKitPoint(fromAX: centerAX, screen: screen)) {
            rect = CGRect(
                x: clamp(rect.minX, min: screen.minX + 1, max: screen.maxX - 1),
                y: clamp(rect.minY, min: screen.minY + 1, max: screen.maxY - height - 1),
                width: 0,
                height: height
            )
        }
        return rect
    }

    /// AX（左上原点，y 向下）→ AppKit 全局（左下原点，y 向上）。
    public static func appKitPoint(fromAX ax: CGPoint, screen: CGRect) -> CGPoint {
        CGPoint(x: ax.x, y: screen.maxY - ax.y)
    }

    public static func appKitRect(fromAX ax: CGRect, screen: CGRect) -> CGRect {
        CGRect(
            x: ax.minX,
            y: screen.maxY - ax.maxY,
            width: ax.width,
            height: ax.height
        )
    }

    /// 含 clamp 的数值限制，`hi < lo` 时退化为 lo。
    public static func clamp(_ value: CGFloat, min lo: CGFloat, max hi: CGFloat) -> CGFloat {
        Swift.min(Swift.max(value, lo), Swift.max(lo, hi))
    }

    public static func clampPoint(_ point: CGPoint, in frame: CGRect) -> CGPoint {
        CGPoint(
            x: clamp(point.x, min: frame.minX + 1, max: frame.maxX - 1),
            // v0.6：下划线锚点恰在面板顶边（局部 y=0），不能再被 +1 内缩推下去。
        y: clamp(point.y, min: frame.minY, max: frame.maxY - 1)
        )
    }

    /// 屏幕选择：AX 点先按候选屏幕各自翻转，再判断是否落入其 frame。
    public static func screenFrame(
        containingAX ax: CGPoint,
        screens: [CGRect],
        fallback: CGRect
    ) -> CGRect {
        screens.first { screen in
            screen.contains(appKitPoint(fromAX: ax, screen: screen))
        } ?? fallback
    }

    /// 鼠标点已是 AppKit 坐标，绝不翻转。
    public static func screenFrame(
        containingAppKit point: CGPoint,
        screens: [CGRect],
        fallback: CGRect
    ) -> CGRect {
        screens.first { $0.contains(point) } ?? fallback
    }

    /// 鼠标定位：右移 12pt、下方 14pt；贴近屏幕边缘时收敛回屏内。
    public static func mousePanelFrame(point: CGPoint, screen: CGRect, size: CGSize) -> CGRect {
        let left = clamp(point.x + mouseOffsetX, min: screen.minX, max: screen.maxX - size.width)
        let bottom = max(screen.minY, point.y - mouseOffsetY - size.height)
        return CGRect(x: left, y: bottom, width: size.width, height: size.height)
    }

    // MARK: - 轨迹几何

    /// 单行轨迹长度上限：保头部、截尾部。
    public static func capTrailEnd(start: CGPoint, end: CGPoint, maxLength: CGFloat) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > maxLength, length > 0 else { return end }
        let scale = maxLength / length
        return CGPoint(x: start.x + dx * scale, y: start.y + dy * scale)
    }

    /// 由起点/终点（AX 全局）算面板 frame 与绘制用的局部坐标。
    /// 顺序严格按方案：期望框 → 选屏 → clamp → 转 AppKit → 之后再算局部坐标。
    public static func panelGeometry(start: CGPoint, end: CGPoint, in screen: CGRect) -> PanelGeometry {
        var minX = min(start.x, end.x) - panelInsetX
        var maxX = max(start.x, end.x) + panelInsetX
        // 面板顶边就是 caret 下缘 +3pt 的轨迹锚点；局部 y=0 即下划线。
        var minY = min(start.y, end.y)
        var maxY = max(start.y, end.y) + panelInsetBottom

        // 超出上限时保头部（起点一侧），截尾部。
        if maxX - minX > panelMaxWidth {
            if end.x >= start.x {
                minX = start.x - panelInsetX
                maxX = minX + panelMaxWidth
            } else {
                maxX = start.x + panelInsetX
                minX = maxX - panelMaxWidth
            }
        }
        if maxY - minY > panelMaxHeight {
            if end.y >= start.y {
                minY = start.y - panelInsetTop
                maxY = minY + panelMaxHeight
            } else {
                maxY = start.y + panelInsetBottom
                minY = maxY - panelMaxHeight
            }
        }

        var axFrame = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        axFrame.origin.x = clamp(
            axFrame.minX,
            min: screen.minX,
            max: screen.maxX - axFrame.width
        )
        axFrame.origin.y = clamp(
            axFrame.minY,
            min: screen.minY,
            max: screen.maxY - axFrame.height
        )

        let clippedStart = clampPoint(start, in: axFrame)
        let clippedEnd = clampPoint(end, in: axFrame)

        return PanelGeometry(
            axFrame: axFrame,
            appKitFrame: appKitRect(fromAX: axFrame, screen: screen),
            startLocal: local(clippedStart, in: axFrame),
            endLocal: local(clippedEnd, in: axFrame)
        )
    }

    /// AX 点 → 面板局部坐标。面板 `isFlipped = true`，与 AX 同为左上原点，直接相减。
    public static func local(_ axPoint: CGPoint, in axFrame: CGRect) -> CGPoint {
        CGPoint(x: axPoint.x - axFrame.minX, y: axPoint.y - axFrame.minY)
    }

    /// 轨迹几何纯函数：先截尾保头部，再算面板 frame 与绘制局部坐标。
    /// 气泡跟随期间不写 panel 位置，但仍需这份局部坐标来画轨迹。
    public static func trailGeometry(start: CGPoint, end: CGPoint, in screen: CGRect) -> PanelGeometry {
        panelGeometry(
            start: start,
            end: capTrailEnd(start: start, end: end, maxLength: trailLengthLimit),
            in: screen
        )
    }

    /// 粒子初速度：vy 必须为正（flipped 视图正方向朝下），重力逐帧累加。
    public static func fallVelocity(theme: ThemeDefinition) -> (vx: CGFloat, vy: CGFloat) {
        let vx: CGFloat
        switch theme.style {
        case .koi, .snow: vx = theme.driftSpeed * 0.35
        default: vx = CGFloat.random(in: -0.5...0.5) * theme.driftSpeed
        }
        return (vx, max(6, theme.fallSpeed))
    }
}

// MARK: - 提醒锚点决策（纯函数，可单测）

public enum ReminderAnchor {
    case caret(CGRect)
    case mouse(CGPoint)
}

public enum ReminderAnchorResolver {
    /// 正在键入（2s 会话有效）且有光标 rect 时贴光标；否则贴鼠标。
    /// 鼠标坐标来自 NSEvent.mouseLocation，已是 AppKit 坐标，这里原样透传。
    public static func anchor(
        sessionActive: Bool,
        caretRect: CGRect?,
        mouse: CGPoint
    ) -> ReminderAnchor {
        if sessionActive, let caretRect { return .caret(caretRect) }
        return .mouse(mouse)
    }
}

// MARK: - v0.4 提醒气泡跟随（纯函数，可单测）

/// 30fps 限频 + 1.5pt 死区 + τ≈70ms 指数平滑。翻转只允许发生在 caret 一路。
public enum BubbleFollow {
    public static let frameInterval: TimeInterval = 1.0 / 30.0
    public static let deadZone: CGFloat = 1.5
    public static let smoothingTau: Double = 0.07

    public static func shouldAdvance(now: TimeInterval, lastApplyAt: TimeInterval) -> Bool {
        now - lastApplyAt >= frameInterval
    }

    public static func shouldMove(from: CGPoint, toward: CGPoint) -> Bool {
        hypot(toward.x - from.x, toward.y - from.y) >= deadZone
    }

    public static func smoothed(from: CGPoint, toward: CGPoint, dt: TimeInterval) -> CGPoint {
        let alpha = CGFloat(1.0 - exp(-max(0, dt) / smoothingTau))
        return CGPoint(
            x: from.x + (toward.x - from.x) * alpha,
            y: from.y + (toward.y - from.y) * alpha
        )
    }

    /// AX 光标 rect → 面板在 AppKit 全局坐标下的原点（左下原点，Y 向上，只翻一次）。
    public static func caretPanelOrigin(
        axRect: CGRect,
        viewportWidth: CGFloat,
        viewportHeight: CGFloat,
        screens: [CGRect],
        fallback: CGRect
    ) -> CGPoint {
        let screen = TrailGeometry.screenFrame(
            containingAX: CGPoint(x: axRect.minX, y: axRect.midY),
            screens: screens,
            fallback: fallback
        )
        let left = TrailGeometry.clamp(
            axRect.minX - 4, min: screen.minX, max: screen.maxX - viewportWidth
        )
        // v0.6.1 防御：某些来源（frame/marker）的 maxY 语义可能不是行底；取较大者，
        // 保证面板顶边不高于 caret rect.minY，绝不压到字符上半部。
        let axTop = max(axRect.maxY, axRect.minY) + TrailGeometry.caretLineGap
        return CGPoint(
            x: left,
            y: screen.maxY - axTop - viewportHeight
        )
    }

    /// 鼠标点已是 AppKit 全局坐标 → 面板原点；原样使用，不翻 Y。
    public static func mousePanelOrigin(
        point: CGPoint,
        viewportWidth: CGFloat,
        viewportHeight: CGFloat,
        screens: [CGRect],
        fallback: CGRect
    ) -> CGPoint {
        let screen = TrailGeometry.screenFrame(
            containingAppKit: point, screens: screens, fallback: fallback
        )
        return TrailGeometry.mousePanelFrame(
            point: point,
            screen: screen,
            size: CGSize(width: viewportWidth, height: viewportHeight)
        ).origin
    }
}
