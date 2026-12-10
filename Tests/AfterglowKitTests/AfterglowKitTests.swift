import XCTest
@testable import AfterglowKit

final class AfterglowKitTests: XCTestCase {

    // MARK: - 隐私红线

    func testKeyboardMonitorReadsOnlyWhitelistedFields() {
        let whitelist = KeyboardMonitor.privacyFieldWhitelist
        XCTAssertEqual(whitelist, Set(["keyboardEventKeycode", "keyboardEventAutorepeat", "timestamp"]))
        XCTAssertFalse(whitelist.contains(where: { $0.lowercased().contains("unicode") }))
        XCTAssertFalse(whitelist.contains(where: { $0.lowercased().contains("string") }))
    }

    // MARK: - 音效合成

    func testAllSixSoundsRenderWithinAmplitudeBounds() {
        for sound in SoundID.allCases {
            XCTAssertEqual(SoundID.allCases.count, 6)
            let buffer = SoundSynthesis.renderBuffer(for: sound)
            XCTAssertGreaterThan(buffer.frameLength, 0)
            guard let channel = buffer.floatChannelData?[0] else {
                XCTFail("Missing channel data for \(sound)")
                continue
            }
            for i in 0..<Int(buffer.frameLength) {
                let sample = channel[i]
                XCTAssertTrue(sample >= -1 && sample <= 1, "\(sound) sample out of range: \(sample)")
            }
        }
    }

    func testSynthesisIsDeterministic() {
        let a = SoundSynthesis.sample(.dewdrop, at: 0.012)
        let b = SoundSynthesis.sample(.dewdrop, at: 0.012)
        XCTAssertEqual(a, b)
    }

    func testSoundDurationsUnder150ms() {
        for sound in SoundID.allCases {
            XCTAssertLessThan(SoundSynthesis.duration(for: sound), 0.15)
        }
    }

    // MARK: - 主题

    func testFiveThemesPresent() {
        XCTAssertEqual(ThemeID.allCases.count, 5)
        XCTAssertEqual(Set(ThemeCatalog.all.map(\.id)), Set(ThemeID.allCases))
    }

    // MARK: - 本地计数

    func testKeystrokeStoreCountsLocally() {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterglow-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let store = KeystrokeStore(directory: temp)
        store.record(count: 1)
        store.record(count: 2)
        // 异步写入后同步读取，queue 保证顺序
        XCTAssertEqual(store.todayCount(), 3)
        XCTAssertEqual(store.currentSnapshot().total, 3)
    }

    func testDayKeyIsLocalCalendarDate() {
        let key = KeystrokeStore.dayKey(for: Date())
        XCTAssertEqual(key.count, 10)
        XCTAssertTrue(key.contains("-"))
    }

    // MARK: - 提醒调度

    func testDueTasksHonorIntervalSuppressionAndSingleLimit() {
        let now = Date()
        let a = ReminderTask(name: "喝水", intervalMinutes: 30)
        let b = ReminderTask(name: "护眼", intervalMinutes: 45)

        XCTAssertEqual(
            ReminderManager.dueTasks(
                tasks: [a, b], now: now, lastFired: [:],
                suppressed: false, masterEnabled: true
            ).map(\.id),
            [a.id]
        )

        // 静默场景下不触发
        XCTAssertTrue(ReminderManager.dueTasks(
            tasks: [a], now: now, lastFired: [:],
            suppressed: true, masterEnabled: true
        ).isEmpty)

        // 总开关关闭时不触发
        XCTAssertTrue(ReminderManager.dueTasks(
            tasks: [a], now: now, lastFired: [:],
            suppressed: false, masterEnabled: false
        ).isEmpty)

        // 未到间隔不重复触发
        XCTAssertTrue(ReminderManager.dueTasks(
            tasks: [a], now: now.addingTimeInterval(60),
            lastFired: [a.id: now], suppressed: false, masterEnabled: true
        ).isEmpty)

        // 到间隔后可再次触发
        XCTAssertEqual(ReminderManager.dueTasks(
            tasks: [a], now: now.addingTimeInterval(1801),
            lastFired: [a.id: now], suppressed: false, masterEnabled: true
        ).count, 1)
    }
}
