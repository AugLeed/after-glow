import AppKit
import Foundation

public enum ThemeID: String, Codable, CaseIterable, Identifiable {
    case floral       // 花信
    case koi          // 游锦
    case vine         // 枝蔓
    case firefly      // 萤渡
    case snowtrace    // 雪痕

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .floral: return "花信"
        case .koi: return "游锦"
        case .vine: return "枝蔓"
        case .firefly: return "萤渡"
        case .snowtrace: return "雪痕"
        }
    }

    public var englishName: String {
        switch self {
        case .floral: return "Floral Whisper"
        case .koi: return "Koi Trail"
        case .vine: return "Vine Growth"
        case .firefly: return "Firefly Passage"
        case .snowtrace: return "Snowtrace"
        }
    }

    public var mood: String {
        switch self {
        case .floral: return "写作、聊天；温柔陪伴"
        case .koi: return "解压、放空"
        case .vine: return "长文、论文"
        case .firefly: return "夜间、专注"
        case .snowtrace: return "安静写作"
        }
    }
}

/// 主题参数。所有数值都可以被李慕婉的视觉规范直接替换，无需改渲染代码。
public struct ThemeDefinition {
    public let id: ThemeID
    public let primary: NSColor
    public let accent: NSColor
    public let glow: NSColor
    public let barOpacity: CGFloat
    public let particleCount: Int
    public let particleSize: CGFloat
    public let particleLifetime: TimeInterval
    public let driftSpeed: CGFloat
    /// v0.4 粒子下落重力（pt/s²）：数值越小飘得越慢，越大下沉越快。
    public let fallGravity: CGFloat
    /// v0.6 粒子初速（pt/s）：保证从下划线向下落，不再向上飞。
    public let fallSpeed: CGFloat
    public let style: ParticleStyle

    public enum ParticleStyle: String {
        case petals   // 花瓣舒展
        case koi      // 锦鲤掠过 + 金色涟漪
        case vine     // 藤蔓抽芽
        case firefly  // 萤火明灭
        case snow     // 细雪斜掠
    }

    public init(
        id: ThemeID,
        primary: NSColor,
        accent: NSColor,
        glow: NSColor,
        barOpacity: CGFloat,
        particleCount: Int,
        particleSize: CGFloat,
        particleLifetime: TimeInterval,
        driftSpeed: CGFloat,
        fallGravity: CGFloat,
        fallSpeed: CGFloat,
        style: ParticleStyle
    ) {
        self.id = id
        self.primary = primary
        self.accent = accent
        self.glow = glow
        self.barOpacity = barOpacity
        self.particleCount = particleCount
        self.particleSize = particleSize
        self.particleLifetime = particleLifetime
        self.driftSpeed = driftSpeed
        self.fallGravity = fallGravity
        self.fallSpeed = fallSpeed
        self.style = style
    }

    // MARK: - 1A 白底可见派生色（不改写主题色本体）

    /// 统一深色描边/暗影：深底浅底都看得见，不做背景亮度采样。
    public var outlineColor: NSColor { NSColor(white: 0.12, alpha: 0.55) }

    /// 气泡文字色：主题色向黑色混合，保证浅色主题在白底上对得起文字。
    public var inkColor: NSColor {
        accent.blended(withFraction: 0.55, of: .black) ?? accent
    }

    // MARK: - v0.6 固定高对比胶囊（五套主题共用，不采样背景、不新增权限）

    /// 深蓝灰填充 #1C2230 @0.92。
    public var bubbleFill: NSColor {
        NSColor(calibratedRed: 0.110, green: 0.133, blue: 0.188, alpha: 0.92)
    }

    /// 中灰蓝描边 #64748B @0.45，给深底场景留一圈可辨边界。
    public var bubbleStroke: NSColor {
        NSColor(calibratedRed: 0.392, green: 0.455, blue: 0.545, alpha: 0.45)
    }

    /// 近白文字 #F5F8FC @0.96。
    public var bubbleText: NSColor {
        NSColor(calibratedRed: 0.961, green: 0.973, blue: 0.988, alpha: 0.96)
    }
}

public enum ThemeCatalog {
    /// 基于 PRD v0.2 的克制基调（低饱和、低亮度、半透明）。
    /// LCO-1 视觉规范定稿后替换这里的数值即可。
    public static let all: [ThemeDefinition] = [
        ThemeDefinition(
            id: .floral,
            primary: NSColor(calibratedRed: 0.96, green: 0.72, blue: 0.78, alpha: 1),
            accent: NSColor(calibratedRed: 0.99, green: 0.86, blue: 0.89, alpha: 1),
            glow: NSColor(calibratedRed: 1.00, green: 0.80, blue: 0.86, alpha: 1),
            barOpacity: 0.42, particleCount: 8, particleSize: 4.2,
            particleLifetime: 1.25, driftSpeed: 10, fallGravity: 28, fallSpeed: 10, style: .petals
        ),
        ThemeDefinition(
            id: .koi,
            primary: NSColor(calibratedRed: 0.90, green: 0.62, blue: 0.30, alpha: 1),
            accent: NSColor(calibratedRed: 0.99, green: 0.83, blue: 0.46, alpha: 1),
            glow: NSColor(calibratedRed: 1.00, green: 0.76, blue: 0.36, alpha: 1),
            barOpacity: 0.38, particleCount: 5, particleSize: 5.0,
            particleLifetime: 1.0, driftSpeed: 8, fallGravity: 40, fallSpeed: 14, style: .koi
        ),
        ThemeDefinition(
            id: .vine,
            primary: NSColor(calibratedRed: 0.48, green: 0.70, blue: 0.50, alpha: 1),
            accent: NSColor(calibratedRed: 0.70, green: 0.85, blue: 0.62, alpha: 1),
            glow: NSColor(calibratedRed: 0.62, green: 0.82, blue: 0.58, alpha: 1),
            barOpacity: 0.34, particleCount: 6, particleSize: 3.2,
            particleLifetime: 1.4, driftSpeed: 4, fallGravity: 22, fallSpeed: 8, style: .vine
        ),
        ThemeDefinition(
            id: .firefly,
            primary: NSColor(calibratedRed: 0.98, green: 0.80, blue: 0.42, alpha: 1),
            accent: NSColor(calibratedRed: 1.00, green: 0.92, blue: 0.64, alpha: 1),
            glow: NSColor(calibratedRed: 1.00, green: 0.84, blue: 0.40, alpha: 1),
            barOpacity: 0.40, particleCount: 8, particleSize: 2.8,
            particleLifetime: 1.3, driftSpeed: 6, fallGravity: 30, fallSpeed: 9, style: .firefly
        ),
        ThemeDefinition(
            id: .snowtrace,
            primary: NSColor(calibratedRed: 0.86, green: 0.92, blue: 0.98, alpha: 1),
            accent: NSColor(calibratedRed: 0.98, green: 0.99, blue: 1.00, alpha: 1),
            glow: NSColor(calibratedRed: 0.90, green: 0.95, blue: 1.00, alpha: 1),
            barOpacity: 0.30, particleCount: 9, particleSize: 2.4,
            particleLifetime: 1.1, driftSpeed: 8, fallGravity: 34, fallSpeed: 12, style: .snow
        ),
    ]

    public static func theme(for id: ThemeID) -> ThemeDefinition {
        all.first { $0.id == id } ?? all[0]
    }
}
