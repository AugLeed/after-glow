import Foundation

/// 定时提醒调度。用户自建任务、独立开关与频度；到点由闭包交给 Overlay 呈现。
/// 约束：全屏/演示、锁屏、密码框、离开状态都不触发也不补发；同一时刻最多一条。
public final class ReminderManager {
    private let settings: AppSettings
    private let isSuppressed: () -> Bool
    private let onTrigger: (ReminderTask) -> Void
    private var timer: Timer?
    private var lastFired: [String: Date] = [:]

    public init(
        settings: AppSettings,
        isSuppressed: @escaping () -> Bool,
        onTrigger: @escaping (ReminderTask) -> Void
    ) {
        self.settings = settings
        self.isSuppressed = isSuppressed
        self.onTrigger = onTrigger
    }

    public func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.check(now: Date())
        }
        RunLoop.main.add(timer!, forMode: .common)
        check(now: Date())
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    public func check(now: Date = Date()) {
        let due = Self.dueTasks(
            tasks: settings.reminders,
            now: now,
            lastFired: lastFired,
            suppressed: isSuppressed(),
            masterEnabled: settings.reminderMasterEnabled
        )
        guard let task = due.first else { return }
        // 只更新真正触发的任务：被抑制的任务不补发，稍后条件恢复时重新计时。
        lastFired[task.id] = now
        onTrigger(task)
    }

    /// 纯函数，便于测试频度、开关、抑制与「最多一条」规则。
    public static func dueTasks(
        tasks: [ReminderTask],
        now: Date,
        lastFired: [String: Date],
        suppressed: Bool,
        masterEnabled: Bool
    ) -> [ReminderTask] {
        guard masterEnabled, !suppressed else { return [] }
        var result: [ReminderTask] = []
        for task in tasks where task.isEnabled {
            let interval = TimeInterval(max(1, task.intervalMinutes) * 60)
            if let last = lastFired[task.id], now.timeIntervalSince(last) < interval { continue }
            result.append(task)
            break // 同一时刻最多一条
        }
        return result
    }
}
