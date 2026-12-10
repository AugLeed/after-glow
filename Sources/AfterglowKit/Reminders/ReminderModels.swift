import Foundation

public struct ReminderTask: Codable, Identifiable, Equatable {
    public let id: String
    public var name: String
    public var symbol: String          // SF Symbols 名称
    public var intervalMinutes: Int
    public var durationSeconds: Double // 起势—停留—收束总时长，建议 2–3 秒
    public var isEnabled: Bool
    public var playsSound: Bool
    public var linkedTheme: ThemeID?

    public init(
        id: String = UUID().uuidString,
        name: String,
        symbol: String = "drop.fill",
        intervalMinutes: Int = 45,
        durationSeconds: Double = 2.6,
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

/// 一次提醒的呈现内容；由 ReminderManager 发给 Overlay 层。
public struct ReminderEvent: Equatable {
    public let taskID: String
    public let text: String
    public let symbol: String
    public let duration: Double
    public let playsSound: Bool
    public let linkedTheme: ThemeID?
}
