import AppKit
import CoreGraphics
import Foundation

/// 贴光标的动效画布：余韵条 + 敲击微光 + 主题粒子 + 提醒气泡。
/// 纯绘制，不持有键盘事件，也不接触输入内容。
public final class AfterglowView: NSView {
    private struct Particle {
        var x: CGFloat
        var y: CGFloat
        var vx: CGFloat
        var vy: CGFloat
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

    private struct Bubble {
        let text: String
        let symbol: String
        let startedAt: TimeInterval
        let duration: TimeInterval
    }

    public var theme: ThemeDefinition
    public var barLength: CGFloat
    public private(set) var energy: CGFloat = 0
    public private(set) var isAnimating = false

    private var particles: [Particle] = []
    private var microGlows: [MicroGlow] = []
    private var bubble: Bubble?
    private var lastKeyAt: TimeInterval = 0
    private var lastTickAt: TimeInterval = 0
    private var baseX: CGFloat { 4 }
    private var baseY: CGFloat { 18 }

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

    /// 一次敲击：余韵条生长一点，留一点微光，并按主题生成粒子。
    public func registerKey(now: TimeInterval = Date.timeIntervalSinceReferenceDate) {
        lastKeyAt = now
        if lastTickAt == 0 { lastTickAt = now }
        energy = min(1, energy + 0.20)
        microGlows.append(MicroGlow(x: baseX, y: baseY, age: 0))

        let spawn = min(2, max(0, theme.particleCount - particles.count))
        for _ in 0..<spawn { particles.append(makeParticle()) }
        isAnimating = true
    }

    public func showReminder(
        text: String,
        symbol: String,
        duration: Double,
        now: TimeInterval = Date.timeIntervalSinceReferenceDate
    ) {
        bubble = Bubble(text: text, symbol: symbol, startedAt: now, duration: duration)
        if lastTickAt == 0 { lastTickAt = now }
        isAnimating = true
    }

    /// 每帧推进状态。停手超过 idleSleepSeconds 后能量归零并停止动画（CPU 近 0）。
    public func tick(now: TimeInterval, idleSleepSeconds: Double) {
        let dt = lastTickAt == 0 ? 0 : max(0, min(0.1, now - lastTickAt))
        lastTickAt = now

        if now - lastKeyAt >= idleSleepSeconds { energy = 0 }
        else { energy *= CGFloat(exp(-dt / 1.2)) }
        if energy < 0.005 { energy = 0 }

        microGlows = microGlows.filter { $0.age < 0.6 }
        for i in microGlows.indices { microGlows[i].age += dt }

        particles = particles.filter { $0.age < $0.lifetime }
        for i in particles.indices {
            particles[i].x += particles[i].vx * CGFloat(dt)
            particles[i].y += particles[i].vy * CGFloat(dt)
            particles[i].age += dt
            particles[i].angle += particles[i].spin * dt
        }

        if let active = bubble, now - active.startedAt > active.duration { bubble = nil }

        isAnimating = energy > 0
            || !microGlows.isEmpty
            || !particles.isEmpty
            || bubble != nil
    }

    // MARK: - 绘制

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(dirtyRect)

        if energy > 0 { drawAfterglowBar(in: ctx) }
        for glow in microGlows { drawMicroGlow(glow, in: ctx) }
        for particle in particles { drawParticle(particle, in: ctx) }
        if let bubble { drawBubble(bubble, in: ctx) }
    }

    private func drawAfterglowBar(in ctx: CGContext) {
        let width = max(2, barLength * energy)
        let rect = NSRect(x: baseX, y: baseY - 12, width: width, height: 2.4)
        let path = NSBezierPath(roundedRect: rect, xRadius: 1.2, yRadius: 1.2)
        theme.glow.withAlphaComponent(theme.barOpacity * energy).setFill()
        path.fill()

        // 缓慢呼吸的柔光底
        let halo = NSRect(x: baseX - 4, y: baseY - 16, width: width + 10, height: 10)
        radial(center: CGPoint(x: baseX + width / 2, y: baseY - 11),
               radius: max(6, width / 2),
               color: theme.glow.withAlphaComponent(0.10 * energy),
               in: ctx)
        _ = halo
    }

    private func drawMicroGlow(_ glow: MicroGlow, in ctx: CGContext) {
        let progress = CGFloat(glow.age / 0.6)
        let alpha = (1 - progress) * 0.55
        radial(center: CGPoint(x: glow.x, y: glow.y),
               radius: 7 + progress * 9,
               color: theme.glow.withAlphaComponent(alpha),
               in: ctx)
    }

    private func drawParticle(_ p: Particle, in ctx: CGContext) {
        let lifeProgress = p.age / p.lifetime
        let alpha = CGFloat(min(1, (1 - lifeProgress) * 1.4)) * 0.75
        let center = CGPoint(x: p.x, y: p.y)
        let color = theme.accent.withAlphaComponent(alpha)

        switch theme.style {
        case .petals:
            ctx.saveGState()
            ctx.translateBy(x: center.x, y: center.y)
            ctx.rotate(by: CGFloat(p.angle))
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: -p.size / 2, y: -p.size, width: p.size, height: p.size * 2)).fill()
            ctx.restoreGState()

        case .koi:
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - p.size, y: center.y - p.size / 2,
                                        width: p.size * 2, height: p.size)).fill()
            // 尾鳍扫出的涟漪
            let ripple = theme.glow.withAlphaComponent(alpha * 0.35)
            ripple.setStroke()
            let ring = NSBezierPath(ovalIn: NSRect(x: center.x - p.size * 3, y: center.y - p.size * 1.6,
                                                   width: p.size * 5, height: p.size * 3.2))
            ring.lineWidth = 0.8
            ring.stroke()

        case .vine:
            let stem = NSBezierPath()
            stem.move(to: NSPoint(x: baseX, y: baseY - 10))
            stem.line(to: center)
            theme.primary.withAlphaComponent(alpha * 0.7).setStroke()
            stem.lineWidth = 0.9
            stem.stroke()
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - p.size, y: center.y - p.size / 2,
                                        width: p.size * 2, height: p.size)).fill()

        case .firefly:
            let flicker = 0.7 + 0.3 * sin(p.phase * 3)
            radial(center: center,
                   radius: p.size * 2.6,
                   color: theme.glow.withAlphaComponent(alpha * CGFloat(flicker)),
                   in: ctx)

        case .snow:
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - p.size / 2, y: center.y - p.size / 2,
                                        width: p.size, height: p.size)).fill()
        }
    }

    private func drawBubble(_ bubble: Bubble, in ctx: CGContext) {
        let t = bubble.duration > 0
            ? (Date.timeIntervalSinceReferenceDate - bubble.startedAt) / bubble.duration
            : 1
        guard t >= 0, t <= 1 else { return }
        // 起势—停留—收束
        let alpha: CGFloat
        if t < 0.18 { alpha = CGFloat(t / 0.18) }
        else if t > 0.72 { alpha = CGFloat((1 - t) / 0.28) }
        else { alpha = 1 }

        let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        let textWidth = NSString(string: bubble.text).size(withAttributes: [.font: font]).width
        let width = min(248, textWidth + 42)
        let rect = NSRect(x: baseX, y: 38, width: width, height: 22)

        let path = NSBezierPath(roundedRect: rect, xRadius: 11, yRadius: 11)
        theme.primary.withAlphaComponent(0.14 * alpha).setFill()
        path.fill()
        theme.accent.withAlphaComponent(0.35 * alpha).setStroke()
        path.lineWidth = 0.8
        path.stroke()

        if let image = NSImage(systemSymbolName: bubble.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)) {
            image.draw(in: NSRect(x: rect.minX + 10, y: rect.minY + 6, width: 11, height: 11))
        }
        NSString(string: bubble.text).draw(
            in: NSRect(x: rect.minX + 27, y: rect.minY + 5, width: width - 32, height: 14),
            withAttributes: [
                .font: font,
                .foregroundColor: theme.accent.withAlphaComponent(0.9 * alpha),
            ]
        )
        _ = ctx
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
        let speed = theme.driftSpeed
        let size = theme.particleSize * CGFloat.random(in: 0.75...1.25)
        var vx: CGFloat = 0
        var vy: CGFloat = 0

        switch theme.style {
        case .petals:
            vx = CGFloat.random(in: -speed * 0.45...speed * 0.45)
            vy = -abs(speed * CGFloat.random(in: 0.6...1.1))
        case .koi:
            vx = speed * CGFloat.random(in: 0.8...1.2)
            vy = CGFloat.random(in: -2...2)
        case .vine:
            vx = CGFloat.random(in: 0.5...2.5)
            vy = -abs(speed * CGFloat.random(in: 0.3...0.6))
        case .firefly:
            vx = CGFloat.random(in: -speed...speed)
            vy = -abs(speed * CGFloat.random(in: 0.2...0.7))
        case .snow:
            vx = speed * 0.55
            vy = speed * CGFloat.random(in: 0.5...0.9)
        }

        return Particle(
            x: baseX + CGFloat.random(in: -3...3),
            y: baseY + CGFloat.random(in: -2...2),
            vx: vx, vy: vy,
            age: 0,
            lifetime: theme.particleLifetime * Double(CGFloat.random(in: 0.8...1.2)),
            size: size,
            angle: Double.random(in: 0...(2 * .pi)),
            spin: Double.random(in: -1.2...1.2),
            phase: Double.random(in: 0...(2 * .pi))
        )
    }
}
