import Combine
import Foundation

private struct SettingsSnapshot: Codable {
    var isEnabled: Bool = true
    var selectedTheme: ThemeID = .floral
    var selectedSound: SoundID = .dewdrop
    var volume: Double = 0.35
    var isMuted: Bool = false
    var idleSleepSeconds: Double = 3.0
    var barLength: Double = 96
    var reminderMasterEnabled: Bool = true
    var reminders: [ReminderTask] = ReminderTask.defaults
    var sensitiveBundleIDs: [String] = Array(PrivacyGuard.defaultSensitiveBundles)
    var reminderIdleThresholdSeconds: Double = 60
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

    private let fileURL: URL
    private var isLoading = true

    public init(directory: URL? = nil) {
        let base = directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Afterglow", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("settings.json")

        let snapshot: SettingsSnapshot
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(SettingsSnapshot.self, from: data) {
            snapshot = decoded
        } else {
            snapshot = SettingsSnapshot()
        }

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
        self.isLoading = false
    }

    private func persist() {
        guard !isLoading else { return }
        let snapshot = SettingsSnapshot(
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
            reminderIdleThresholdSeconds: reminderIdleThresholdSeconds
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
