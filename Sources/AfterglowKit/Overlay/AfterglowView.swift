import AppKit
import CoreGraphics
import Foundation

/// 贴光标的动效画布：连续输入轨迹（2A）+ 余韵条 + 敲击微光 + 主题粒子 + 提醒气泡。
/// 纯绘制，不持有键盘事件，也不接触输入内容。
/// 1A：所有元素统一加深色描边/暗影，深底浅底都看得见，不采样背景亮度。
public final class AfterglowView: NSView {
    private struct Particle {
        var x: CGFloat
        var y: CGFloat
        var vx: CGFloat
        var vy: CGFloat
        /// v0.4：每帧 vy += gravity*dt，粒子只向下掉落。
        var gravity: CGFloat
        var age: TimeInterval
        var lifetime: TimeInterval
        var size: CGFloat
        var angle: Double
        var spin: Double
        var phase: Double
    }

    private struct MicroGlow {
        var x: CGFloat
        var y: CGFloat
        var age: TimeInterval
    }

    public var theme: ThemeDefinition
    public var barLength: CGFloat
    public private(set) var energy: CGFloat = 0
    public private(set) var isAnimating = false
    /// 到期后的淡出窗口：到期先标记 .expiring，0.25s 后移除。
    private static let bubbleFadeSeconds: TimeInterval = 0.25

    /// 轨迹层局部坐标（面板 isFlipped = true，左上原点）。
    private var trailStart: CGPoint?
    private var trailEnd: CGPoint?
    /// 轨迹淡出：约 0.4s 线性 alpha 衰减，归零前保留轨迹点，不再突然 orderOut。
    private var trailFadeStartedAt: TimeInterval?
    private var trailAlpha: CGFloat = 1
    /// 气泡/次级元素的局部锚点，由 Coordinator 按光标或鼠标分别设置。
    public var bubbleAnchor: CGPoint = TrailGeometry.caretBubbleAnchor
    private var effectAnchor: CGPoint = CGPoint(x: 4, y: 18)

    private var particles: [Particle] = []
    private var microGlows: [MicroGlow] = []
    /// v0.6 气泡队列唯一状态源：最多 5 个，队首下标 0。
    public private(set) var bubbleQueue = BubbleQueueState()
    private var lastKeyAt: TimeInterval = 0
    private var lastTickAt: TimeInterval = 0
    private var baseX: CGFloat { effectAnchor.x }
    /// 余韵条/粒子/微光统一锚到下划线：面板顶边（flipped 局部 y=0）。
    private var underlineY: CGFloat { TrailGeometry.underlineY }

    public init(theme: ThemeDefinition, barLength: CGFloat) {
        self.theme = theme
        self.barLength = barLength
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 72))
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    public override var isFlipped: Bool { true }

    // MARK: - 事件输入

    /// 设置轨迹段（局部坐标）。新段立即重置淡出；传 nil 则启动 0.4s 渐变淡出。
    public func setTrail(
        start: CGPoint?,
        end: CGPoint?,
        now: TimeInterval = Date.timeIntervalSinceReferenceDate
    ) {
        if let start, let end {
            trailStart = start
            trailEnd = end
            trailFadeStartedAt = nil
            trailAlpha = 1
            effectAnchor = end
            isAnimating = true
        } else if trailStart != nil, trailEnd != nil {
            if trailFadeStartedAt == nil { trailFadeStartedAt = now }
            isAnimating = true
        } else {
            clearTrailImmediately()
        }
    }

    /// 隐私隐藏 / 停止时立即清掉轨迹，不走淡出。
    public func clearTrailImmediately() {
        trailStart = nil
        trailEnd = nil
        trailFadeStartedAt = nil
        trailAlpha = 1
    }

    public func setBubbleAnchor(_ point: CGPoint) {
        bubbleAnchor = point
    }

    /// 一次敲击：余韵条生长一点，留一点微光，并按主题生成粒子。
    public func registerKey(now: TimeInterval = Date.timeIntervalSinceReferenceDate) {
        lastKeyAt = now
        if lastTickAt == 0 { lastTickAt = now }
        energy = min(1, energy + 0.20)
        microGlows.append(MicroGlow(x: baseX, y: underlineY, age: 0))

        let spawn = min(2, max(0, theme.particleCount - particles.count))
        for _ in 0..<spawn { particles.append(makeParticle()) }
        isAnimating = true
    }

    public func showReminder(
        taskID: String,
        text: String,
        symbol: String,
        duration: Double,
        now: TimeInterval = Date.timeIntervalSinceReferenceDate
    ) {
        let item = BubbleItem(
            taskID: taskID,
            title: text,
            symbol: symbol,
            duration: duration,
            startedAt: now
        )
        bubbleQueue = reduce(bubbleQueue, .enqueue(item))
        if lastTickAt == 0 { lastTickAt = now }
        isAnimating = true
    }

    /// 队列清空（停止 / 隐私隐藏时调用）。
    public func clearReminders() {
        bubbleQueue = reduce(bubbleQueue, .clear)
    }

    /// 每帧推进状态。停手超过 idleSleepSeconds 后能量归零并停止动画（CPU 近 0）。
    /// 轨迹存在性单独计入，保证 2s 会话窗口内渲染循环不停。
    public func tick(now: TimeInterval, idleSleepSeconds: Double) {
        let dt = lastTickAt == 0 ? 0 : max(0, min(0.1, now - lastTickAt))
        lastTickAt = now

        if now - lastKeyAt >= idleSleepSeconds { energy = 0 }
        else { energy *= CGFloat(exp(-dt / 1.2)) }
        if energy < 0.005 { energy = 0 }

        microGlows = microGlows.filter { $0.age < 0.6 }
        for i in microGlows.indices { microGlows[i].age += dt }

        particles = particles.filter { $0.age < $0.lifetime }
        let bandBottom = underlineY + TrailGeometry.barHeight + TrailGeometry.particleBandBottom
        for i in particles.indices {
            // v0.4：只向下掉落，vy 随重力增大；clamp 在下落带底，触底即加速消散。
            particles[i].vy += particles[i].gravity * CGFloat(dt)
            particles[i].x += particles[i].vx * CGFloat(dt)
            particles[i].y += particles[i].vy * CGFloat(dt)
            if particles[i].y > bandBottom {
                particles[i].y = bandBottom
                particles[i].age += dt * 3
            }
            particles[i].age += dt
            particles[i].angle += particles[i].spin * dt
        }

        // 队列：tick 只标记到期；淡出结束后 expire 真正移除，数组紧凑即"后面补齐"。
        bubbleQueue = reduce(bubbleQueue, .tick(now: now))
        let fadingOut = bubbleQueue.items.filter {
            $0.state == .expiring
                && now - $0.startedAt >= $0.duration + Self.bubbleFadeSeconds
        }
        for item in fadingOut { bubbleQueue = reduce(bubbleQueue, .expire(id: item.id)) }

        // 轨迹 0.4s 线性淡出：alpha 归零才真正移除轨迹点。
        if let fadeStart = trailFadeStartedAt {
            trailAlpha = TrailFade.alpha(elapsed: now - fadeStart)
            if trailAlpha <= 0 { clearTrailImmediately() }
        }

        isAnimating = trailStart != nil && trailEnd != nil
            || trailFadeStartedAt != nil
            || energy > 0
            || !microGlows.isEmpty
            || !particles.isEmpty
            || !bubbleQueue.items.isEmpty
    }

    // MARK: - 绘制

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(dirtyRect)

        if trailStart != nil && trailEnd != nil { drawTrail(in: ctx) }
        if energy > 0 { drawAfterglowBar(in: ctx) }
        for glow in microGlows { drawMicroGlow(glow, in: ctx) }
        for particle in particles { drawParticle(particle, in: ctx) }
        for (slot, item) in bubbleQueue.items.enumerated() {
            drawBubble(item, slot: slot, in: ctx)
        }
    }

    // MARK: 2A 轨迹：渐变线 + 头部微光，不撒粒子

    private func drawTrail(in ctx: CGContext) {
        guard let start = trailStart, let end = trailEnd else { return }
        let dx = end.x - start.x
        let dy = end.y - start.y
        guard hypot(dx, dy) > 0.5 else { return }

        let halfWidth = TrailGeometry.trailLineWidth / 2

        // 渐变淡出：整条轨迹（含描边、头部微光）统一乘 alpha。
        ctx.saveGState()
        ctx.setAlpha(trailAlpha)

        // 1A：暗底描边（比线宽多 2pt）
        ctx.saveGState()
        ctx.beginPath()
        appendCapsule(ctx, from: start, to: end, radius: halfWidth + 1)
        theme.outlineColor.setFill()
        ctx.fillPath()
        ctx.restoreGState()

        // 渐变线：clip 到胶囊形路径后画线性渐变（起点淡、头部亮）
        ctx.saveGState()
        ctx.beginPath()
        appendCapsule(ctx, from: start, to: end, radius: halfWidth)
        ctx.clip()
        let colors = [
            theme.glow.withAlphaComponent(0.18).cgColor,
            theme.accent.withAlphaComponent(0.85).cgColor,
        ] as CFArray
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0, 1]
        ) {
            ctx.drawLinearGradient(gradient, start: start, end: end, options: [])
        }
        ctx.restoreGState()

        // 头部微光：先暗底 halo 再主题 glow（v0.4 半径 11/9 → 9/7）
        radial(center: end, radius: 9,
               color: theme.outlineColor.withAlphaComponent(0.45), in: ctx)
        radial(center: end, radius: 7,
               color: theme.glow.withAlphaComponent(0.5), in: ctx)
        ctx.restoreGState()
    }

    /// 细长四边形 + 两端圆帽，构成一条胶囊路径。
    private func appendCapsule(_ ctx: CGContext, from start: CGPoint, to end: CGPoint, radius: CGFloat) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0 else { return }
        let nx = -dy / length * radius
        let ny = dx / length * radius
        ctx.move(to: CGPoint(x: start.x + nx, y: start.y + ny))
        ctx.addLine(to: CGPoint(x: end.x + nx, y: end.y + ny))
        ctx.addLine(to: CGPoint(x: end.x - nx, y: end.y - ny))
        ctx.addLine(to: CGPoint(x: start.x - nx, y: start.y - ny))
        ctx.closePath()
        ctx.addEllipse(in: CGRect(
            x: start.x - radius, y: start.y - radius,
            width: radius * 2, height: radius * 2
        ))
        ctx.addEllipse(in: CGRect(
            x: end.x - radius, y: end.y - radius,
            width: radius * 2, height: radius * 2
        ))
    }

    private func drawAfterglowBar(in ctx: CGContext) {
        let width = max(2, barLength * energy)
        // v0.6 根因修复：原先画在 baseY-12（<baseY）成了上划线。
        // 现在锚到 caret 行下边缘 +3pt 的下划线（面板顶边，flipped y=0），向下绘制。
        let rect = NSRect(
            x: baseX, y: underlineY, width: width, height: TrailGeometry.barHeight
        )

        // 1A：深色圆角底（宽度 +1.6）
        theme.outlineColor.setFill()
        NSBezierPath(
            roundedRect: rect.insetBy(dx: -0.8, dy: -0.8),
            xRadius: 2, yRadius: 2
        ).fill()

        theme.glow.withAlphaComponent(theme.barOpacity * energy).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 1.2, yRadius: 1.2).fill()

        // 柔光中心同样落在下划线中心（下方），不再跑到字形带上方。
        let haloCenter = CGPoint(x: baseX + width / 2, y: underlineY + TrailGeometry.barHeight / 2)
        radial(center: haloCenter,
               radius: max(6, width / 2),
               color: theme.outlineColor.withAlphaComponent(0.30 * energy),
               in: ctx)
        radial(center: haloCenter,
               radius: max(6, width / 2),
               color: theme.glow.withAlphaComponent(0.08 * energy),
               in: ctx)
    }

    private func drawMicroGlow(_ glow: MicroGlow, in ctx: CGContext) {
        let progress = CGFloat(glow.age / 0.6)
        // v0.4：微光半径 8+10p → 7+8p，alpha 0.55 → 0.45（内层同比收紧）。
        let alpha = (1 - progress) * 0.45
        radial(center: CGPoint(x: glow.x, y: glow.y),
               radius: 7 + progress * 8,
               color: theme.outlineColor.withAlphaComponent(alpha * 0.6),
               in: ctx)
        radial(center: CGPoint(x: glow.x, y: glow.y),
               radius: 6 + progress * 7,
               color: theme.glow.withAlphaComponent(alpha),
               in: ctx)
    }

    private func fillOutlined(_ path: NSBezierPath, with color: NSColor) {
        theme.outlineColor.withAlphaComponent(color.alphaComponent * 0.8).setStroke()
        path.lineWidth = 1
        path.stroke()
        color.setFill()
        path.fill()
    }

    private func drawParticle(_ p: Particle, in ctx: CGContext) {
        let lifeProgress = p.age / p.lifetime
        // v0.4：越接近下落带底部越淡，触底前已消散（配合 tick 的 y clamp）。
        let bandProgress = max(
            0,
            (p.y - underlineY - TrailGeometry.barHeight) / TrailGeometry.particleBandBottom
        )
        let bottomFade = CGFloat(min(1, max(0, (1 - bandProgress) * 2.2)))
        let alpha = CGFloat(min(1, (1 - lifeProgress) * 1.4)) * 0.75 * bottomFade
        let center = CGPoint(x: p.x, y: p.y)
        let color = theme.accent.withAlphaComponent(alpha)

        switch theme.style {
        case .petals:
            ctx.saveGState()
            ctx.translateBy(x: center.x, y: center.y)
            ctx.rotate(by: CGFloat(p.angle))
            fillOutlined(
                NSBezierPath(ovalIn: NSRect(
                    x: -p.size / 2, y: -p.size, width: p.size, height: p.size * 2
                )),
                with: color
            )
            ctx.restoreGState()

        case .koi:
            fillOutlined(
                NSBezierPath(ovalIn: NSRect(
                    x: center.x - p.size, y: center.y - p.size / 2,
                    width: p.size * 2, height: p.size
                )),
                with: color
            )
            // v0.4：锦鲤最快下沉，涟漪移到鱼体下方
            let ripple = theme.glow.withAlphaComponent(alpha * 0.35)
            ripple.setStroke()
            let ring = NSBezierPath(ovalIn: NSRect(
                x: center.x - p.size * 3, y: center.y + p.size * 0.3,
                width: p.size * 5, height: p.size * 3.2
            ))
            ring.lineWidth = 0.8
            ring.stroke()

        case .vine:
            // v0.6：垂丝从下划线（p.x, underlineY+barHeight）垂下，不进入文本行。
            let stem = NSBezierPath()
            stem.move(to: NSPoint(x: p.x, y: underlineY + TrailGeometry.barHeight))
            stem.line(to: center)
            theme.outlineColor.withAlphaComponent(alpha * 0.7).setStroke()
            stem.lineWidth = 2
            stem.stroke()
            theme.primary.withAlphaComponent(alpha * 0.7).setStroke()
            stem.lineWidth = 0.9
            stem.stroke()
            fillOutlined(
                NSBezierPath(ovalIn: NSRect(
                    x: center.x - p.size, y: center.y - p.size / 2,
                    width: p.size * 2, height: p.size
                )),
                with: color
            )

        case .firefly:
            let flicker = 0.7 + 0.3 * sin(p.phase * 3)
            radial(center: center,
                   radius: p.size * 3,
                   color: theme.outlineColor.withAlphaComponent(alpha * CGFloat(flicker) * 0.6),
                   in: ctx)
            radial(center: center,
                   radius: p.size * 2.6,
                   color: theme.glow.withAlphaComponent(alpha * CGFloat(flicker)),
                   in: ctx)

        case .snow:
            fillOutlined(
                NSBezierPath(ovalIn: NSRect(
                    x: center.x - p.size / 2, y: center.y - p.size / 2,
                    width: p.size, height: p.size
                )),
                with: color
            )
        }
    }

    private func drawBubble(_ item: BubbleItem, slot: Int, in ctx: CGContext) {
        let elapsed = Date.timeIntervalSinceReferenceDate - item.startedAt
        // 存活期沿用 v0.4 起势/停留/收束；到期标记后 0.25s 线性淡出再移除。
        let fade: Double
        if item.state == .expiring {
            fade = min(1, max(0, (item.duration + Self.bubbleFadeSeconds - elapsed)
                / Self.bubbleFadeSeconds))
        } else {
            fade = ReminderTiming.alpha(elapsed: elapsed, duration: item.duration)
        }
        let alpha = CGFloat(item.alpha) * CGFloat(fade)
        guard alpha > 0 else { return }

        let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        let textWidth = NSString(string: item.title).size(withAttributes: [.font: font]).width
        // v0.6.1：宽度上限由 bubblePanelSize 推导，绝不超出面板被裁掉。
        let width = TrailGeometry.bubbleWidth(textWidth: textWidth)
        // 队列按槽位向下错开，不重叠；队首贴锚点，后面依次补齐。
        let y = bubbleAnchor.y + CGFloat(slot) * (TrailGeometry.bubbleHeight + TrailGeometry.bubbleGap)
        let rect = NSRect(
            x: bubbleAnchor.x, y: y, width: width, height: TrailGeometry.bubbleHeight
        )
        let path = NSBezierPath(
            roundedRect: rect,
            xRadius: TrailGeometry.bubbleHeight / 2,
            yRadius: TrailGeometry.bubbleHeight / 2
        )

        // v0.6 固定高对比深色胶囊：不采样背景、不新增权限。
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: 2), blur: 2,
            color: theme.bubbleFill.withAlphaComponent(0.6 * alpha).cgColor
        )
        theme.bubbleFill.withAlphaComponent(alpha).setFill()
        path.fill()
        ctx.restoreGState()

        theme.bubbleStroke.withAlphaComponent(alpha).setStroke()
        path.lineWidth = 1
        path.stroke()

        // 小圆点代替 SF Symbol：在深色胶囊里始终有反差，且无模板着色依赖。
        let dot = NSBezierPath(ovalIn: NSRect(
            x: rect.minX + 10, y: rect.midY - 2.5, width: 5, height: 5
        ))
        theme.bubbleText.withAlphaComponent(alpha * 0.9).setFill()
        dot.fill()

        NSString(string: item.title).draw(
            in: NSRect(x: rect.minX + 24, y: rect.minY + 3, width: width - 30, height: 13),
            withAttributes: [
                .font: font,
                .foregroundColor: theme.bubbleText.withAlphaComponent(alpha),
            ]
        )
    }

    private func radial(center: CGPoint, radius: CGFloat, color: NSColor, in ctx: CGContext) {
        let colors = [color.cgColor, color.withAlphaComponent(0).cgColor] as CFArray
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0, 1]
        ) else { return }
        ctx.drawRadialGradient(
            gradient,
            startCenter: center, startRadius: 0,
            endCenter: center, endRadius: radius,
            options: []
        )
    }

    // MARK: - 粒子生成

    private func makeParticle() -> Particle {
        let size = theme.particleSize * CGFloat.random(in: 0.75...1.25)

        // v0.6：沿下划线散布、偏头部 t = 1-(1-u)²；y 从下划线处起始。
        let u = CGFloat.random(in: 0...1)
        let t = 1 - (1 - u) * (1 - u)
        let x: CGFloat
        if let start = trailStart, let end = trailEnd, abs(end.x - start.x) > 0.5 {
            x = start.x + (end.x - start.x) * t
        } else {
            x = baseX
        }
        let y = underlineY + TrailGeometry.barHeight + CGFloat.random(in: -1...1)

        // v0.6：从下划线处向下掉，vy 恒正（面板 isFlipped 正方向朝下），重力逐帧累加。
        let (vx, vy) = TrailGeometry.fallVelocity(theme: theme)
        let spinRange: Double = theme.style == .petals ? 0.7 : 1.2

        return Particle(
            x: x, y: y, vx: vx, vy: vy, gravity: theme.fallGravity,
            age: 0,
            lifetime: theme.particleLifetime * Double(CGFloat.random(in: 0.9...1.1)),
            size: size,
            angle: Double.random(in: 0...(2 * .pi)),
            spin: Double.random(in: -spinRange...spinRange),
            phase: Double.random(in: 0...(2 * .pi))
        )
    }
}

/// 轨迹消散纯函数：约 0.4 秒线性 alpha 衰减，到点归零后隐藏，不再突然消失。
public enum TrailFade {
    public static let duration: TimeInterval = 0.4

    public static func alpha(elapsed: TimeInterval, duration: TimeInterval = Self.duration) -> CGFloat {
        guard duration > 0, elapsed >= 0 else { return elapsed < 0 ? 1 : 0 }
        return CGFloat(max(0, 1 - elapsed / duration))
    }
}
