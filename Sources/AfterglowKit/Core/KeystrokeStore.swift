import Foundation

/// 本地击键统计。只保存「每天按了多少次」，绝不保存按键内容、顺序或时间明细。
public struct KeystrokeSnapshot: Codable, Equatable {
    public var days: [String: Int] = [:]
    public var total: Int = 0

    public init() {}
}

public final class KeystrokeStore {
    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.afterglow.keystrokes", qos: .utility)
    private var snapshot: KeystrokeSnapshot

    public init(directory: URL? = nil) {
        let base = directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Afterglow", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("keystrokes.json")

        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(KeystrokeSnapshot.self, from: data) {
            self.snapshot = decoded
        } else {
            self.snapshot = KeystrokeSnapshot()
        }
    }

    public func record(count: Int = 1) {
        queue.async {
            self.snapshot.total += count
            let key = Self.dayKey()
            self.snapshot.days[key, default: 0] += count
            self.persist()
        }
    }

    public func todayCount() -> Int {
        queue.sync { snapshot.days[Self.dayKey()] ?? 0 }
    }

    public func currentSnapshot() -> KeystrokeSnapshot {
        queue.sync { snapshot }
    }

    public func resetAll() {
        queue.async {
            self.snapshot = KeystrokeSnapshot()
            self.persist()
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// 本地日历日期（不是 UTC），保证「今日」符合用户直觉。
    public static func dayKey(for date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
