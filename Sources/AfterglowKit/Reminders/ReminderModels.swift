import Foundation

public struct ReminderTask: Codable, Identifiable, Equatable {
    public let id: String
    public var name: String
    public var symbol: String          // SF Symbols 名称
    public var intervalMinutes: Int
    public var durationSeconds: Double // 起势—停留—收束总时长，v0.4 默认 5.0 秒（起势 0.18 / 停留 4.32 / 收束 0.5）
    public var isEnabled: Bool
    public var playsSound: Bool
    public var linkedTheme: ThemeID?

    public init(
        id: String = UUID().uuidString,
        name: String,
        symbol: String = "drop.fill",
        intervalMinutes: Int = 45,
        durationSeconds: Double = ReminderTiming.defaultDuration,
        isEnabled: Bool = true,
        playsSound: Bool = false,
        linkedTheme: ThemeID? = nil
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.intervalMinutes = intervalMinutes
        self.durationSeconds = durationSeconds
        self.isEnabled = isEnabled
        self.playsSound = playsSound
        self.linkedTheme = linkedTheme
    }

    public static let defaults: [ReminderTask] = [
        ReminderTask(id: "builtin-water", name: "该喝水啦", symbol: "drop.fill", intervalMinutes: 30, isEnabled: false),
        ReminderTask(id: "builtin-eye", name: "让眼睛歇一歇", symbol: "eye.fill", intervalMinutes: 45, isEnabled: true),
        ReminderTask(id: "builtin-stretch", name: "起来动一动", symbol: "figure.walk", intervalMinutes: 60, isEnabled: false),
    ]

    public var frequencyLabel: String {
        switch intervalMinutes {
        case 15: return "15 分钟"
        case 30: return "30 分钟"
        case 45: return "45 分钟"
        case 60: return "60 分钟"
        default: return "\(intervalMinutes) 分钟"
        }
    }
}

/// v0.4 气泡呈现分段时长与 alpha（清水方案）：起势利落、收束拉长，停留中段稳定。
public enum ReminderTiming {
    public static let defaultDuration: Double = 5.0
    public static let rise: Double = 0.18
    public static let hold: Double = 4.32
    public static let fall: Double = 0.5

    /// rise / hold / fall 三段 alpha；极短时长按比例收缩，避免三段重叠。
    public static func alpha(elapsed: Double, duration: Double) -> Double {
        guard duration > 0, elapsed >= 0, elapsed <= duration else { return 0 }
        let rise = Self.rise
        let fall = Self.fall
        if rise + fall >= duration {
            let scale = duration / (rise + fall)
            let r = rise * scale
            let f = fall * scale
            if elapsed < r { return elapsed / r }
            if elapsed > duration - f { return (duration - elapsed) / f }
            return 1
        }
        if elapsed < rise { return elapsed / rise }
        if elapsed > duration - fall { return (duration - elapsed) / fall }
        return 1
    }
}

/// 一次提醒的呈现内容；由 ReminderManager 发给 Overlay 层。
public struct ReminderEvent: Equatable {
    public let taskID: String
    public let text: String
    public let symbol: String
    public let duration: Double
    public let playsSound: Bool
    public let linkedTheme: ThemeID?
}
