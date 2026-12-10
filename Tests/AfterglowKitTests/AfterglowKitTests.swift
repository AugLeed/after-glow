import AVFoundation
import XCTest

import AfterglowAudioBridge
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

    // MARK: - 诊断白名单（本次修复新增）

    func testDiagnosticsPayloadContainsOnlyStatesAndCounts() {
        let diagnostics = AppDiagnostics()
        diagnostics.updatePermission(.ready)
        diagnostics.updateTap(TapDiagnostics())
        diagnostics.recordCaretSource(.selectedRangeBounds)
        diagnostics.updateAudio(.ready, counters: AudioCounters())

        let allowed = Set(
            PermissionState.allCases.map(\.rawValue)
                + TapState.allCases.map(\.rawValue)
                + CaretSource.allCases.map(\.rawValue)
                + AudioFailure.allCases.map(\.rawValue)
                + ["idle", "preparing", "ready", "degraded", "-"]
        )

        for (key, value) in diagnostics.payload() {
            if Int(value) != nil { continue } // 纯计数
            XCTAssertTrue(
                allowed.contains(value),
                "诊断载荷出现非白名单值，疑似内容泄漏：\(key)=\(value)"
            )
        }
    }

    func testTapHealthDetectsSilentTapOnlyWithRecentSystemActivity() {
        XCTAssertEqual(
            TapHealth.evaluate(eventsObservedDelta: 0, systemIdleSeconds: 0.5, tapEnabled: true),
            .noEventsDetected
        )
        // 用户离开（系统长时间无键盘活动）不应误报。
        XCTAssertNil(TapHealth.evaluate(eventsObservedDelta: 0, systemIdleSeconds: 30, tapEnabled: true))
        XCTAssertEqual(
            TapHealth.evaluate(eventsObservedDelta: 0, systemIdleSeconds: 0.5, tapEnabled: false),
            .disabledBySystem
        )
        XCTAssertNil(TapHealth.evaluate(eventsObservedDelta: 2, systemIdleSeconds: 0.5, tapEnabled: true))
    }

    // MARK: - 提醒模型层写入（本次修复新增）

    func testReminderModelMutationsUseSingleWritePath() {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterglow-settings-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let settings = AppSettings(directory: temp)
        let initial = settings.reminders.count

        XCTAssertNil(settings.addReminder(name: "   "))
        guard let added = settings.addReminder(name: "  护眼  ") else {
            XCTFail("addReminder failed")
            return
        }
        XCTAssertEqual(added.name, "护眼")
        XCTAssertEqual(settings.reminders.count, initial + 1)

        var edited = added
        edited.name = "改名"
        settings.updateReminder(edited)
        XCTAssertEqual(settings.reminders.first(where: { $0.id == added.id })?.name, "改名")

        settings.removeReminder(id: added.id)
        XCTAssertEqual(settings.reminders.count, initial)
        XCTAssertNil(settings.reminders.first(where: { $0.id == added.id }))
    }

    func testReminderAddRemoveRegressionLoopAndCap() {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterglow-reminder-loop-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let settings = AppSettings(directory: temp)
        let initial = settings.reminders.count

        // 模拟设置页连点添加 / 删除 20 轮。
        for i in 0..<20 {
            guard let task = settings.addReminder(name: "提醒\(i)") else {
                XCTFail("addReminder failed at \(i)")
                return
            }
            XCTAssertEqual(settings.reminders.filter { $0.id == task.id }.count, 1)
            settings.removeReminder(id: task.id)
            settings.removeReminder(id: task.id) // 幂等
        }
        XCTAssertEqual(settings.reminders.count, initial)

        // 上限校验。
        for i in 0..<(AppSettings.maxReminderCount + 3) {
            _ = settings.addReminder(name: "批量\(i)")
        }
        XCTAssertEqual(settings.reminders.count, AppSettings.maxReminderCount)
    }

    // MARK: - 纯函数（本次修复新增的可测性）

    func testCaretResolverPicksFirstAvailableLayerAndStops() {
        let provider = FakeCaretProvider(results: [
            (.selectedRangeBounds, nil),
            (.previousCharacterEdge, nil),
            (.visibleRangeBounds, CGRect(x: 1, y: 2, width: 3, height: 4)),
            (.focusedElementFrame, CGRect(x: 9, y: 9, width: 9, height: 9)),
        ])
        var attempts: [CaretSource] = []
        let resolved = CaretResolver.firstAvailable(from: provider) { attempts.append($0) }
        XCTAssertEqual(resolved?.source, .visibleRangeBounds)
        XCTAssertEqual(resolved?.rect, CGRect(x: 1, y: 2, width: 3, height: 4))
        XCTAssertEqual(attempts, [.selectedRangeBounds, .previousCharacterEdge, .visibleRangeBounds])

        let allNil = FakeCaretProvider(results: [(.selectedRangeBounds, nil), (.ancestorFrame, nil)])
        XCTAssertNil(CaretResolver.firstAvailable(from: allNil))
    }

    func testAudioDedupeSuppressesTooSoonRepeats() {
        let now: TimeInterval = 100
        XCTAssertTrue(AudioDedupe.shouldPlay(
            lastPlayed: [:], now: now, sound: .dewdrop, minimumInterval: 0.07
        ))
        XCTAssertFalse(AudioDedupe.shouldPlay(
            lastPlayed: [.dewdrop: now - 0.03], now: now, sound: .dewdrop, minimumInterval: 0.07
        ))
        XCTAssertTrue(AudioDedupe.shouldPlay(
            lastPlayed: [.dewdrop: now - 0.1], now: now, sound: .dewdrop, minimumInterval: 0.07
        ))
        XCTAssertTrue(AudioDedupe.shouldPlay(
            lastPlayed: [.dewdrop: now - 0.01], now: now, sound: .chime, minimumInterval: 0.07
        ))
    }

    // MARK: - v0.1.2 真机修复新增纯函数

    func testSchedulingGateRequiresPlayingStateAndBothRuntimeFlags() {
        // 真机崩溃现场：engine.isRunning == true 但 player.isPlaying == false。
        XCTAssertFalse(AudioSchedulingGate.canSchedule(
            state: .playing, engineRunning: true, nodePlaying: false
        ))
        XCTAssertFalse(AudioSchedulingGate.canSchedule(
            state: .preparing, engineRunning: true, nodePlaying: true
        ))
        XCTAssertFalse(AudioSchedulingGate.canSchedule(
            state: .failed, engineRunning: true, nodePlaying: true
        ))
        XCTAssertTrue(AudioSchedulingGate.canSchedule(
            state: .playing, engineRunning: true, nodePlaying: true
        ))
    }

    func testPreviewDebounceSuppressesRapidRepeats() {
        let now: TimeInterval = 100
        XCTAssertTrue(AudioPreviewDebounce.shouldAccept(
            lastAcceptedAt: nil, now: now, interval: 0.2
        ))
        XCTAssertFalse(AudioPreviewDebounce.shouldAccept(
            lastAcceptedAt: now - 0.05, now: now, interval: 0.2
        ))
        XCTAssertTrue(AudioPreviewDebounce.shouldAccept(
            lastAcceptedAt: now - 0.25, now: now, interval: 0.2
        ))
    }

    /// 直接验证桥接：未 play 的节点调度会抛 ObjC NSException，Swift do/catch 抓不住，
    /// 必须经 @try/@catch 转成 NSError 返回 NO，绝不让异常冒泡崩进程。
    func testObjCBridgeCatchesScheduleBufferException() {
        let node = AVAudioPlayerNode()
        let buffer = SoundSynthesis.renderBuffer(for: .dewdrop)
        // 连续 100 次异常调度都不允许冒泡（对应真机 100 次连点试听不崩）。
        for _ in 0..<100 {
            var error: NSError?
            let scheduled = AGSafeScheduleBuffer(node, buffer, 0, &error)
            XCTAssertFalse(scheduled, "未 play 的节点调度应被桥接捕获为失败")
            XCTAssertEqual(error?.domain, "AfterglowAudio")
            XCTAssertNotNil(error?.localizedDescription)
        }
    }

    /// 回归：buffer 格式必须单声道，且与 renderFormat 一致。
    /// 真机无声的根因是节点按默认双声道连接、buffer 却是单声道，
    /// scheduleBuffer 因声道数不匹配抛 NSException 被桥接吞掉，表现为永久无声。
    func testRenderBufferFormatIsMonoAndMatchesRenderFormat() {
        XCTAssertEqual(SoundSynthesis.renderFormat.channelCount, 1)
        for sound in SoundID.allCases {
            let buffer = SoundSynthesis.renderBuffer(for: sound)
            XCTAssertEqual(buffer.format.channelCount, SoundSynthesis.renderFormat.channelCount,
                           "\(sound.rawValue) 的 buffer 声道数必须与节点连接格式一致")
            XCTAssertEqual(buffer.format.sampleRate, SoundSynthesis.renderFormat.sampleRate)
        }
    }

    /// 回归：单声道连接的节点对单声道 buffer 调度不得抛异常（真机有声的最小验证）。
    func testMonoNodeSchedulesBufferWithoutException() {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: SoundSynthesis.renderFormat)
        XCTAssertNoThrow(try engine.start())
        if !player.isPlaying { player.play() }
        XCTAssertEqual(player.outputFormat(forBus: 0).channelCount, 1)
        for _ in 0..<20 {
            var error: NSError?
            let ok = AGSafeScheduleBuffer(player, SoundSynthesis.renderBuffer(for: .dewdrop), 0, &error)
            XCTAssertTrue(ok, "单声道连接下调度应成功，不应因声道不匹配抛异常: \(error?.localizedDescription ?? "")")
        }
        player.stop()
        engine.stop()
    }

    func testPermissionDisplayDerivesFromPublishedState() {
        XCTAssertFalse(PermissionDisplay.accessibilityGranted(for: .needsAccessibility))
        XCTAssertTrue(PermissionDisplay.accessibilityGranted(for: .needsInputMonitoring))
        XCTAssertTrue(PermissionDisplay.accessibilityGranted(for: .ready))
        XCTAssertFalse(PermissionDisplay.inputMonitoringGranted(for: .needsInputMonitoring))
        XCTAssertTrue(PermissionDisplay.inputMonitoringGranted(for: .ready))
        XCTAssertTrue(PermissionDisplay.needsRestart(for: .waitingForRestart))
        XCTAssertTrue(PermissionDisplay.needsRestart(for: .denied))
        XCTAssertFalse(PermissionDisplay.needsRestart(for: .ready))
    }
}

private final class FakeCaretProvider: CaretProviding {
    let results: [(CaretSource, CGRect?)]

    init(results: [(CaretSource, CGRect?)]) {
        self.results = results
    }

    func candidates() -> [(source: CaretSource, resolve: () -> CGRect?)] {
        results.map { source, rect in (source: source, resolve: { rect }) }
    }
}
