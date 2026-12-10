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

// MARK: - v0.6 气泡队列（清水方案：纯函数 reducer，最多 5 个槽位）

public enum BubbleState: Equatable {
    case visible
    case expiring
}

public struct BubbleItem: Identifiable, Equatable {
    public let id: UUID
    public let taskID: String
    public let title: String
    public let symbol: String
    public let alpha: Double
    public let duration: TimeInterval
    public let startedAt: TimeInterval
    public var state: BubbleState = .visible

    public init(
        id: UUID = UUID(),
        taskID: String,
        title: String,
        symbol: String,
        alpha: Double = 0.95,
        duration: TimeInterval,
        startedAt: TimeInterval
    ) {
        self.id = id
        self.taskID = taskID
        self.title = title
        self.symbol = symbol
        self.alpha = alpha
        self.duration = duration
        self.startedAt = startedAt
    }
}

public struct BubbleQueueState: Equatable {
    public var items: [BubbleItem] = []
    public static let capacity = 5
    public init() {}
}

public enum BubbleQueueEvent {
    case enqueue(BubbleItem)
    case tick(now: TimeInterval)
    case expire(id: UUID)
    case clear
}

/// 队列状态机纯函数：满队丢新、同任务去重、到期先标记再移除、数组紧凑即补齐。
public func reduce(_ state: BubbleQueueState, _ event: BubbleQueueEvent) -> BubbleQueueState {
    var state = state
    switch event {
    case .enqueue(let item):
        guard !state.items.contains(where: { $0.taskID == item.taskID }) else { return state }
        guard state.items.count < BubbleQueueState.capacity else { return state }
        state.items.append(item)
    case .tick(let now):
        for i in state.items.indices
        where state.items[i].state == .visible
              && now - state.items[i].startedAt >= state.items[i].duration {
            state.items[i].state = .expiring
        }
    case .expire(let id):
        state.items.removeAll { $0.id == id }
    case .clear:
        state.items.removeAll()
    }
    return state
}

/// v0.6 时长统一由全局滑块控制并 clamp 到 [2,6]；per-task durationSeconds 暂不参与。
public func effectiveDuration(global value: Double) -> TimeInterval {
    min(6, max(2, value))
}
