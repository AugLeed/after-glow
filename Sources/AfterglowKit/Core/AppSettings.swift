import Combine
import Foundation

private struct SettingsSnapshot: Codable {
    /// 旧文件缺字段解码为 1；v0.4 迁移后写回 2，保证迁移只跑一次。
    var schemaVersion: Int = 1
    var isEnabled: Bool = true
    var selectedTheme: ThemeID = .floral
    var selectedSound: SoundID = .dewdrop
    var volume: Double = 0.45
    var isMuted: Bool = false
    var idleSleepSeconds: Double = 3.0
    var barLength: Double = 96
    var reminderMasterEnabled: Bool = true
    var reminders: [ReminderTask] = ReminderTask.defaults
    var sensitiveBundleIDs: [String] = Array(PrivacyGuard.defaultSensitiveBundles)
    var reminderIdleThresholdSeconds: Double = 60
    var trailPauseSeconds: Double = 2.0
    /// v0.6 气泡展示时长（秒）：旧文件缺字段时为 5.0，读后统一 clamp 到 [2,6]。
    var bubbleDurationSeconds: Double = 5.0

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, isEnabled, selectedTheme, selectedSound, volume, isMuted
        case idleSleepSeconds, barLength, reminderMasterEnabled, reminders
        case sensitiveBundleIDs, reminderIdleThresholdSeconds, trailPauseSeconds
        case bubbleDurationSeconds
    }

    init(
        schemaVersion: Int = 1,
        isEnabled: Bool = true,
        selectedTheme: ThemeID = .floral,
        selectedSound: SoundID = .dewdrop,
        volume: Double = 0.45,
        isMuted: Bool = false,
        idleSleepSeconds: Double = 3.0,
        barLength: Double = 96,
        reminderMasterEnabled: Bool = true,
        reminders: [ReminderTask] = ReminderTask.defaults,
        sensitiveBundleIDs: [String] = Array(PrivacyGuard.defaultSensitiveBundles),
        reminderIdleThresholdSeconds: Double = 60,
        trailPauseSeconds: Double = 2.0,
        bubbleDurationSeconds: Double = 5.0
    ) {
        self.schemaVersion = schemaVersion
        self.isEnabled = isEnabled
        self.selectedTheme = selectedTheme
        self.selectedSound = selectedSound
        self.volume = volume
        self.isMuted = isMuted
        self.idleSleepSeconds = idleSleepSeconds
        self.barLength = barLength
        self.reminderMasterEnabled = reminderMasterEnabled
        self.reminders = reminders
        self.sensitiveBundleIDs = sensitiveBundleIDs
        self.reminderIdleThresholdSeconds = reminderIdleThresholdSeconds
        self.trailPauseSeconds = trailPauseSeconds
        self.bubbleDurationSeconds = effectiveDuration(global: bubbleDurationSeconds)
    }

    /// 旧文件缺字段（含 schemaVersion）一律用默认值补齐，保证 v0.3 设置不被整体丢弃。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        selectedTheme = try c.decodeIfPresent(ThemeID.self, forKey: .selectedTheme) ?? .floral
        selectedSound = try c.decodeIfPresent(SoundID.self, forKey: .selectedSound) ?? .dewdrop
        volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? 0.45
        isMuted = try c.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        idleSleepSeconds = try c.decodeIfPresent(Double.self, forKey: .idleSleepSeconds) ?? 3.0
        barLength = try c.decodeIfPresent(Double.self, forKey: .barLength) ?? 96
        reminderMasterEnabled = try c.decodeIfPresent(Bool.self, forKey: .reminderMasterEnabled) ?? true
        reminders = try c.decodeIfPresent([ReminderTask].self, forKey: .reminders) ?? ReminderTask.defaults
        sensitiveBundleIDs = try c.decodeIfPresent([String].self, forKey: .sensitiveBundleIDs)
            ?? Array(PrivacyGuard.defaultSensitiveBundles)
        reminderIdleThresholdSeconds = try c.decodeIfPresent(Double.self, forKey: .reminderIdleThresholdSeconds) ?? 60
        trailPauseSeconds = try c.decodeIfPresent(Double.self, forKey: .trailPauseSeconds) ?? 2.0
        bubbleDurationSeconds = effectiveDuration(
            global: try c.decodeIfPresent(Double.self, forKey: .bubbleDurationSeconds) ?? 5.0
        )
    }
}

/// 全部用户设置，本地 JSON 持久化。不含任何输入内容字段。
public final class AppSettings: ObservableObject {
    @Published public var isEnabled: Bool {
        didSet { persist() }
    }
    @Published public var selectedTheme: ThemeID {
        didSet { persist() }
    }
    @Published public var selectedSound: SoundID {
        didSet { persist() }
    }
    @Published public var volume: Double {
        didSet { persist() }
    }
    @Published public var isMuted: Bool {
        didSet { persist() }
    }
    @Published public var idleSleepSeconds: Double {
        didSet { persist() }
    }
    @Published public var barLength: Double {
        didSet { persist() }
    }
    @Published public var reminderMasterEnabled: Bool {
        didSet { persist() }
    }
    @Published public var reminders: [ReminderTask] {
        didSet { persist() }
    }
    @Published public var sensitiveBundleIDs: [String] {
        didSet { persist() }
    }
    @Published public var reminderIdleThresholdSeconds: Double {
        didSet { persist() }
    }
    /// 连续输入轨迹会话阈值（2s）：同时用于「提醒触发时是否在键入」，与 60s 抑制阈值独立。
    @Published public var trailPauseSeconds: Double {
        didSet { persist() }
    }
    /// v0.6 全局气泡时长（2–6s）。
    /// 注意：didSet 内不可给自己赋值——那会递归触发 didSet 导致闪退
    /// （真机 EXC_BAD_ACCESS，栈为 didset→setter→didset 无限循环）。
    /// 范围约束由 slider(2...6) 与 effectiveDuration 的 clamp 兜底，这里只负责持久化。
    @Published public var bubbleDurationSeconds: Double {
        didSet { persist() }
    }

    /// 本次启动迁移了多少条旧默认 2.6s 提醒；仅内存计数，schema 版本负责“只跑一次”。
    public private(set) var reminderDurationMigrationCount: Int = 0

    private let fileURL: URL
    private let persistQueue = DispatchQueue(label: "com.afterglow.settings.persist", qos: .utility)
    private var persistWork: DispatchWorkItem?
    private var isLoading = true

    public init(directory: URL? = nil) {
        let base = directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Afterglow", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("settings.json")

        var migratedLegacyVolume = false
        var migratedSchema = false
        var migratedDurationCount = 0
        let snapshot: SettingsSnapshot
        if let data = try? Data(contentsOf: fileURL),
           var decoded = try? JSONDecoder().decode(SettingsSnapshot.self, from: data) {
            // v0.3 默认音量 0.35 → v0.7 默认 0.45：仅迁移仍是旧默认值的用户，不覆盖显式调节。
            if decoded.volume == 0.35 {
                decoded.volume = 0.45
                migratedLegacyVolume = true
            }
            // v0.4 schema 2：旧默认 2.6s（±0.01）视为未设置 → 5.0；用户真改过的值保留。
            if decoded.schemaVersion < 2 {
                for index in decoded.reminders.indices
                where abs(decoded.reminders[index].durationSeconds - 2.6) <= 0.01 {
                    decoded.reminders[index].durationSeconds = ReminderTiming.defaultDuration
                    migratedDurationCount += 1
                }
                decoded.schemaVersion = 2
                migratedSchema = true
            }
            snapshot = decoded
        } else {
            snapshot = SettingsSnapshot()
        }
        self.reminderDurationMigrationCount = migratedDurationCount

        self.isEnabled = snapshot.isEnabled
        self.selectedTheme = snapshot.selectedTheme
        self.selectedSound = snapshot.selectedSound
        self.volume = snapshot.volume
        self.isMuted = snapshot.isMuted
        self.idleSleepSeconds = snapshot.idleSleepSeconds
        self.barLength = snapshot.barLength
        self.reminderMasterEnabled = snapshot.reminderMasterEnabled
        self.reminders = snapshot.reminders
        self.sensitiveBundleIDs = snapshot.sensitiveBundleIDs
        self.reminderIdleThresholdSeconds = snapshot.reminderIdleThresholdSeconds
        self.trailPauseSeconds = snapshot.trailPauseSeconds
        self.bubbleDurationSeconds = snapshot.bubbleDurationSeconds
        self.isLoading = false
        if migratedLegacyVolume || migratedSchema { persist() }
    }

    // MARK: - 提醒模型层单一写入口
    //
    // 视图不得自行 append / removeAll 这个 @Published 数组；结构变更统一走
    // 这里，并由调用方延后到主线程下一拍执行，避开 ForEach 迭代中同步改数组
    // 造成的 SwiftUI 重入崩溃。字段编辑也通过 `updateReminder(_:)` 写回。

    /// 提醒条数上限（防止误操作堆积；模型层统一校验）。
    public static let maxReminderCount = 12

    @discardableResult
    public func addReminder(name: String) -> ReminderTask? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, reminders.count < Self.maxReminderCount else { return nil }
        let task = ReminderTask(name: trimmed)
        reminders.append(task)
        return task
    }

    public func removeReminder(id: String) {
        reminders.removeAll { $0.id == id }
    }

    public func updateReminder(_ task: ReminderTask) {
        guard let index = reminders.firstIndex(where: { $0.id == task.id }) else { return }
        reminders[index] = task
    }

    /// 应用退出前把防抖未落盘的更改同步写回（退出时唯一一次主线程写）。
    public func flush() {
        guard !isLoading else { return }
        persistWork?.cancel()
        persistWork = nil
        writeSettings()
    }

    // MARK: - 持久化

    private func persist() {
        guard !isLoading else { return }
        // 在主线程做值拷贝与编码，真正的文件写入放到串行后台队列并防抖，
        // 避免快速编辑提醒名称时反复主线程 I/O 造成卡顿。
        let snapshot = currentSnapshot()
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        persistWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            try? data.write(to: self.fileURL, options: .atomic)
        }
        persistWork = work
        persistQueue.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func writeSettings() {
        let snapshot = currentSnapshot()
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private func currentSnapshot() -> SettingsSnapshot {
        SettingsSnapshot(
            schemaVersion: 2,
            isEnabled: isEnabled,
            selectedTheme: selectedTheme,
            selectedSound: selectedSound,
            volume: volume,
            isMuted: isMuted,
            idleSleepSeconds: idleSleepSeconds,
            barLength: barLength,
            reminderMasterEnabled: reminderMasterEnabled,
            reminders: reminders,
            sensitiveBundleIDs: sensitiveBundleIDs,
            reminderIdleThresholdSeconds: reminderIdleThresholdSeconds,
            trailPauseSeconds: trailPauseSeconds,
            bubbleDurationSeconds: bubbleDurationSeconds
        )
    }
}
