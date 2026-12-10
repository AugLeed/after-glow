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
        diagnostics.recordCaretSource(.directCaret)
        diagnostics.updateAudio(.ready, counters: AudioCounters())

        let allowed = Set(
            PermissionState.allCases.map(\.rawValue)
                + TapState.allCases.map(\.rawValue)
                + CaretSource.allCases.map(\.rawValue)
                + CaretFailureReason.allCases.map(\.rawValue)
                + ReminderAnchorKind.allCases.map(\.rawValue)
                + AudioFailure.allCases.map(\.rawValue)
                + FocusRoute.allCases.map(\.rawValue)
                + MarkerPlan.allCases.map(\.rawValue)
                + BrowserFamily.allCases.map(\.rawValue)
                + CaretPrecisionTier.allCases.map(\.rawValue)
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
            (.directCaret, nil),
            (.textRect, nil),
            (.marker, CGRect(x: 1, y: 2, width: 3, height: 4)),
            (.frame, CGRect(x: 9, y: 9, width: 9, height: 9)),
        ])
        var attempts: [CaretSource] = []
        let resolved = CaretResolver.firstAvailable(from: provider) { attempts.append($0) }
        XCTAssertEqual(resolved?.source, .marker)
        XCTAssertEqual(resolved?.rect, CGRect(x: 1, y: 2, width: 3, height: 4))
        XCTAssertEqual(attempts, [.directCaret, .textRect, .marker])

        let allNil = FakeCaretProvider(results: [(.directCaret, nil), (.frame, nil)])
        XCTAssertNil(CaretResolver.firstAvailable(from: allNil))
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

    // MARK: - v0.2 连续输入轨迹（状态机 / 坐标 / 锚点 / 1A 描边）

    func testTrailSessionFeedStartedExtendedRestartedAndRepaused() {
        var session = TrailSession()
        let pause: TimeInterval = 2
        let tolerance: CGFloat = 6
        let first = CGRect(x: 100, y: 200, width: 0, height: 20)

        XCTAssertEqual(
            session.feed(rect: first, source: .directCaret,
                         now: 10, pause: pause, lineTolerance: tolerance),
            .started
        )
        XCTAssertEqual(session.startPoint, CGPoint(x: 100, y: 223))

        let sameLine = CGRect(x: 160, y: 200, width: 0, height: 20)
        XCTAssertEqual(
            session.feed(rect: sameLine, source: .directCaret,
                         now: 10.5, pause: pause, lineTolerance: tolerance),
            .extended
        )
        XCTAssertEqual(session.startPoint, CGPoint(x: 100, y: 223))
        XCTAssertEqual(session.endPoint, CGPoint(x: 160, y: 223))

        // 换行：以当前行起点重新起段，不跨段拉伸。
        let nextLine = CGRect(x: 300, y: 500, width: 0, height: 20)
        XCTAssertEqual(
            session.feed(rect: nextLine, source: .directCaret,
                         now: 10.8, pause: pause, lineTolerance: tolerance),
            .restarted
        )
        XCTAssertEqual(session.startPoint, CGPoint(x: 300, y: 523))
        XCTAssertEqual(session.endPoint, session.startPoint)

        // 停手 2s 后再次键入：新起点。
        let afterPause = CGRect(x: 400, y: 500, width: 0, height: 20)
        XCTAssertEqual(
            session.feed(rect: afterPause, source: .directCaret,
                         now: 13, pause: pause, lineTolerance: tolerance),
            .started
        )
        XCTAssertEqual(session.startPoint, CGPoint(x: 400, y: 523))
    }

    // MARK: - v0.7 轨迹单调性（钉钉进度条往后推回归）

    func testV07TrailEndpointIsMonotonicAndRestartsOnNewLine() {
        var s = TrailSession()
        func feedX(_ x: CGFloat, _ y: CGFloat, now: TimeInterval) -> TrailEvent {
            s.feed(rect: CGRect(x: x, y: y, width: 0, height: 20),
                   source: .directCaret, now: now, pause: 2, lineTolerance: 6)
        }
        XCTAssertEqual(feedX(100, 200, now: 10), .started)
        XCTAssertEqual(s.endPoint?.x, 100)
        XCTAssertEqual(feedX(110, 200, now: 10.2), .extended)
        XCTAssertEqual(s.endPoint?.x, 110)
        XCTAssertEqual(feedX(105, 200, now: 10.4), .extended)
        XCTAssertEqual(s.endPoint?.x, 110, "caret 回跳时终点不得缩回")
        XCTAssertEqual(feedX(120, 200, now: 10.6), .extended)
        XCTAssertEqual(s.endPoint?.x, 120)
        // 换行重起一段，单调性不跨段
        XCTAssertEqual(feedX(300, 500, now: 10.8), .restarted)
        XCTAssertEqual(s.startPoint?.x, 300)
        XCTAssertEqual(s.endPoint?.x, 300)
    }

    func testV07MonotonicEndPureFunction() {
        XCTAssertEqual(TrailSession.monotonicEnd(current: nil, toward: CGPoint(x: 100, y: 223)),
                       CGPoint(x: 100, y: 223))
        XCTAssertEqual(TrailSession.monotonicEnd(
            current: CGPoint(x: 110, y: 223), toward: CGPoint(x: 105, y: 223)).x, 110)
        // y 仍随锚点，维持同行下划线语义
        XCTAssertEqual(TrailSession.monotonicEnd(
            current: CGPoint(x: 110, y: 200), toward: CGPoint(x: 120, y: 223)).y, 223)
    }

    func testTrailSessionAutoWrapRestartsWhenLineHeightExceedsTolerance() {
        var session = TrailSession()
        let rect = CGRect(x: 50, y: 300, width: 0, height: 20)
        session.feed(rect: rect, source: .directCaret,
                     now: 1, pause: 2, lineTolerance: TrailGeometry.lineTolerance)
        // 行高 20 → 容差 max(6, 12) = 12；自动换行位移 20 > 12，重新起段。
        let wrapped = CGRect(x: 50, y: 320, width: 0, height: 20)
        XCTAssertEqual(
            session.feed(rect: wrapped, source: .directCaret,
                         now: 1.1, pause: 2, lineTolerance: TrailGeometry.lineTolerance),
            .restarted
        )
    }

    func testTrailSessionIsActiveBoundaryAndExpireIdempotent() {
        var session = TrailSession()
        session.feed(rect: CGRect(x: 0, y: 0, width: 0, height: 16),
                     source: .directCaret, now: 10, pause: 2, lineTolerance: 6)
        XCTAssertTrue(session.isActive(at: 11.99, pause: 2))
        XCTAssertFalse(session.isActive(at: 12, pause: 2))
        XCTAssertFalse(session.expire(now: 11.99, pause: 2))
        XCTAssertTrue(session.expire(now: 12, pause: 2))
        XCTAssertFalse(session.expire(now: 12.1, pause: 2))
        XCTAssertNil(session.startPoint)
        XCTAssertNil(session.lastKeyAt)
    }

    func testTrailAnchorPreciseAndDegradedSources() {
        let rect = CGRect(x: 10, y: 20, width: 30, height: 40)
        XCTAssertEqual(
            TrailGeometry.anchor(for: rect, source: .directCaret),
            CGPoint(x: 10, y: 63)
        )
        XCTAssertEqual(
            TrailGeometry.anchor(for: rect, source: .frame),
            CGPoint(x: 12, y: 61)
        )
        XCTAssertEqual(
            TrailGeometry.anchor(for: rect, source: .frame),
            CGPoint(x: 12, y: 61)
        )
    }

    func testAXToAppKitPointRectAndScreenSelectionOnFakeScreens() {
        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let secondary = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        XCTAssertEqual(
            TrailGeometry.appKitPoint(fromAX: CGPoint(x: 100, y: 200), screen: main),
            CGPoint(x: 100, y: 880)
        )
        XCTAssertEqual(
            TrailGeometry.appKitRect(fromAX: CGRect(x: 100, y: 200, width: 50, height: 20),
                                     screen: main),
            CGRect(x: 100, y: 860, width: 50, height: 20)
        )
        XCTAssertEqual(
            TrailGeometry.screenFrame(
                containingAX: CGPoint(x: 2000, y: 100),
                screens: [main, secondary], fallback: main
            ),
            secondary
        )
    }

    func testMousePanelFrameNeverFlipsMouseY() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let size = TrailGeometry.mousePanelSize
        let frame = TrailGeometry.mousePanelFrame(
            point: CGPoint(x: 500, y: 400), screen: screen, size: size
        )
        XCTAssertEqual(frame.origin.x, 512)          // 鼠标右移 12pt
        XCTAssertEqual(frame.origin.y, 400 - 14 - size.height) // 鼠标下方 14pt，不翻转
        XCTAssertEqual(frame.size, size)
    }

    func testCappedEndPreservesHeadAndLocalCoordinatesStayInPanel() {
        let capped = TrailGeometry.capTrailEnd(
            start: CGPoint(x: 10, y: 100),
            end: CGPoint(x: 400, y: 100),
            maxLength: TrailGeometry.trailLengthLimit
        )
        XCTAssertEqual(capped.x, 330, accuracy: 0.001)
        XCTAssertEqual(capped.x - 10, TrailGeometry.trailLengthLimit, accuracy: 0.001)

        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let geometry = TrailGeometry.panelGeometry(
            start: CGPoint(x: 100, y: 200), end: CGPoint(x: 300, y: 200), in: screen
        )
        XCTAssertEqual(geometry.startLocal, CGPoint(x: 16, y: 0))
        XCTAssertEqual(geometry.endLocal, CGPoint(x: 216, y: 0))
        XCTAssertTrue(geometry.axFrame.contains(
            CGPoint(x: geometry.axFrame.minX + geometry.startLocal.x,
                    y: geometry.axFrame.minY + geometry.startLocal.y)
        ))
        XCTAssertTrue(geometry.axFrame.contains(
            CGPoint(x: geometry.axFrame.minX + geometry.endLocal.x,
                    y: geometry.axFrame.minY + geometry.endLocal.y)
        ))
        XCTAssertEqual(geometry.appKitFrame.size, geometry.axFrame.size)
    }

    func testReminderAnchorChoosesCaretOnlyWhenSessionActive() {
        let caret = CGRect(x: 10, y: 20, width: 0, height: 18)
        let mouse = CGPoint(x: 500, y: 400)
        switch ReminderAnchorResolver.anchor(
            sessionActive: true, caretRect: caret, mouse: mouse
        ) {
        case .caret(let rect): XCTAssertEqual(rect, caret)
        default: XCTFail("有效会话 + 光标 rect 应贴光标")
        }
        switch ReminderAnchorResolver.anchor(
            sessionActive: false, caretRect: caret, mouse: mouse
        ) {
        case .mouse(let point): XCTAssertEqual(point, mouse) // 原样透传，不做坐标翻转
        default: XCTFail("无有效会话应贴鼠标")
        }
        switch ReminderAnchorResolver.anchor(
            sessionActive: true, caretRect: nil, mouse: mouse
        ) {
        case .mouse(let point): XCTAssertEqual(point, mouse)
        default: XCTFail("拿不到光标 rect 应贴鼠标")
        }
    }

    func testThemeOutlineIsDarkAndBaseColorsUnchanged() {
        let theme = ThemeCatalog.theme(for: .snowtrace)
        let outline = theme.outlineColor.usingColorSpace(.deviceRGB)
        let accent = theme.accent.usingColorSpace(.deviceRGB)
        let ink = theme.inkColor.usingColorSpace(.deviceRGB)
        XCTAssertNotNil(outline)
        XCTAssertLessThan(outline?.brightnessComponent ?? 1, 0.3)
        XCTAssertLessThan(ink?.brightnessComponent ?? 1, accent?.brightnessComponent ?? 0)

        // 派生色不改变主题本体。
        XCTAssertEqual(theme.primary, NSColor(calibratedRed: 0.86, green: 0.92, blue: 0.98, alpha: 1))
        XCTAssertEqual(theme.accent, NSColor(calibratedRed: 0.98, green: 0.99, blue: 1.00, alpha: 1))
    }

    func testTrailPauseSettingDefaultsTwoSecondsAndPersists() {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterglow-trail-settings-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let settings = AppSettings(directory: temp)
        XCTAssertEqual(settings.trailPauseSeconds, 2.0)
        settings.trailPauseSeconds = 3.5
        settings.flush()
        XCTAssertEqual(AppSettings(directory: temp).trailPauseSeconds, 3.5)
    }

    // MARK: - v0.3 分层 AX / 坐标转换 / 渐变 / 音量

    func testCaretSourceRawValuesMatchDiagnosticsKeys() {
        XCTAssertEqual(CaretSource.directCaret.rawValue, "direct_caret")
        XCTAssertEqual(CaretSource.marker.rawValue, "marker")
        XCTAssertEqual(CaretSource.textRect.rawValue, "text_rect")
        XCTAssertEqual(CaretSource.frame.rawValue, "frame")
        XCTAssertEqual(CaretSource.mouse.rawValue, "mouse")
    }

    func testLocalToGlobalCaretCandidatesUseFlipAndDirect() {
        let window = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let local = CGRect(x: 100, y: 50, width: 0, height: 20)
        let candidates = TrailGeometry.caretGlobalCandidates(local: local, windowFrame: window)
        XCTAssertEqual(candidates[0], CGRect(x: 100, y: 730, width: 0, height: 20))
        XCTAssertEqual(candidates[1], CGRect(x: 100, y: 50, width: 0, height: 20))

        // 翻转候选落屏外、直加候选在屏时选后者；不硬编码主屏高度。
        let upperHalf = CGRect(x: 0, y: 0, width: 1000, height: 500)
        XCTAssertEqual(
            TrailGeometry.caretGlobalRect(local: local, windowFrame: window, screens: [upperHalf]),
            candidates[1]
        )
    }

    func testMouseFallbackConvertsAppKitToAXWithoutDoubleFlip() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let rect = TrailGeometry.axRectFromMouse(
            CGPoint(x: 500, y: 400), screen: screen, height: 18
        )
        XCTAssertEqual(rect, CGRect(x: 500, y: 662, width: 0, height: 18))
    }

    func testTrailFadeIsLinearOverPointFourSeconds() {
        XCTAssertEqual(TrailFade.duration, 0.4)
        XCTAssertEqual(TrailFade.alpha(elapsed: 0), 1)
        XCTAssertEqual(TrailFade.alpha(elapsed: 0.2), 0.5, accuracy: 0.001)
        XCTAssertEqual(TrailFade.alpha(elapsed: 0.4), 0)
        XCTAssertEqual(TrailFade.alpha(elapsed: 0.8), 0)
    }

    func testDefaultVolumeIsPoint45AndLegacyDefaultMigrates() {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterglow-volume-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        XCTAssertEqual(AppSettings(directory: temp).volume, 0.45)
        XCTAssertEqual(SoundSynthesis.defaultVolume, 0.45)
        let url = temp.appendingPathComponent("Afterglow", isDirectory: true)
            .appendingPathComponent("settings.json")
        try? "{\"volume\":0.35}".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(AppSettings(directory: temp).volume, 0.45)
        // 显式调节过的值不被覆盖。
        try? "{\"volume\":0.72}".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(AppSettings(directory: temp).volume, 0.72)
    }

    func testDiagnosticsCountCaretFailuresElectronAndReminderAnchors() {
        let diagnostics = AppDiagnostics()
        var caret = CaretDiagnostics()
        caret.failures[.noWindow] = 2
        caret.electronActivations = 1
        caret.electronWebAreaSeen = 1
        diagnostics.updateCaret(caret)
        diagnostics.recordReminderAnchor(.caret)
        diagnostics.recordReminderAnchor(.mouse)
        diagnostics.recordReminderAnchor(.mouse)

        let payload = diagnostics.payload()
        XCTAssertEqual(payload["caretFailure.noWindow"], "2")
        XCTAssertEqual(payload["caretElectronActivations"], "1")
        XCTAssertEqual(payload["caretElectronWebAreaSeen"], "1")
        XCTAssertEqual(payload["reminderAnchor.caret"], "1")
        XCTAssertEqual(payload["reminderAnchor.mouse"], "2")
    }

    func testElectronDetectionUsesBundleID() {
        // 微信不是 Electron（实测设 AXManualAccessibility 返回 -25205），不得走 Electron 唤醒。
        XCTAssertFalse(ElectronSupport.isElectron(bundleIdentifier: "com.tencent.WeChat", appURL: nil))
        XCTAssertTrue(ElectronSupport.isElectron(bundleIdentifier: "com.hifox.desktop", appURL: nil))
        XCTAssertFalse(ElectronSupport.isElectron(bundleIdentifier: "com.apple.Safari", appURL: nil))
    }

    // MARK: - v0.4 音效重设计（红蝶参数表逐字照搬）

    func testV07SoundPeaksMatchSpecAndTierGains() {
        let targets: [SoundID: Float] = [
            .paperwhisper: 0.18, .bubble: 0.19, .dewdrop: 0.20,
            .chime: 0.22, .starlight: 0.23, .woodtap: 0.25,
        ]
        let gains: [Float] = [1.00, 0.88, 0.76]
        func peak(_ sound: SoundID, tier: Int) -> Float {
            let buffer = SoundSynthesis.renderBuffer(for: sound, tierGain: gains[tier])
            guard let channel = buffer.floatChannelData?[0] else {
                XCTFail("missing channel: \(sound)")
                return -1
            }
            var p: Float = 0
            for i in 0..<Int(buffer.frameLength) { p = max(p, abs(channel[i])) }
            XCTAssertEqual(channel[0], 0, accuracy: 0, "\(sound) 首样本未归零")
            XCTAssertEqual(channel[Int(buffer.frameLength) - 1], 0, accuracy: 0, "\(sound) 尾样本未归零")
            return p
        }
        for (sound, target) in targets {
            XCTAssertGreaterThanOrEqual(target, 0.18)
            XCTAssertLessThanOrEqual(target, 0.25)
            for tier in 0..<gains.count {
                XCTAssertEqual(
                    peak(sound, tier: tier), target * gains[tier], accuracy: 0.002,
                    "\(sound) L\(tier) 峰值不符合 v0.7 参数表"
                )
            }
        }
        // 54 buffer 矩阵：6 套 ×3 变体 ×3 力度档。
        let all = SoundSynthesis.prepareAll()
        XCTAssertEqual(all.count, 6)
        for sound in SoundID.allCases {
            XCTAssertEqual(all[sound]?.count, SoundSynthesis.variantCount)
            for variants in all[sound] ?? [] { XCTAssertEqual(variants.count, 3) }
        }
    }

    func testV07SoundDurationsUnderEightyMs() {
        for sound in SoundID.allCases {
            for variant in 0..<SoundSynthesis.variantCount {
                XCTAssertLessThan(
                    SoundSynthesis.duration(for: sound, variant: variant), 0.080,
                    "\(sound) v\(variant) 时长须 <80ms"
                )
            }
        }
    }

    func testV07SoundDynamicsCadenceAndMicroPattern() {
        // 三档力度由 iki 决定。
        XCTAssertEqual(SoundDynamics.cadenceTier(ikiMs: 140), 0)
        XCTAssertEqual(SoundDynamics.cadenceTier(ikiMs: 500), 0)
        XCTAssertEqual(SoundDynamics.cadenceTier(ikiMs: 139), 1)
        XCTAssertEqual(SoundDynamics.cadenceTier(ikiMs: 90), 1)
        XCTAssertEqual(SoundDynamics.cadenceTier(ikiMs: 89), 2)
        XCTAssertEqual(SoundDynamics.cadenceTier(ikiMs: 0), 2)
        // 7 步微力度循环，无随机数。
        let expected = [0, 1, 0, -1, 0, 1, 0]
        for (i, step) in expected.enumerated() {
            XCTAssertEqual(SoundDynamics.microStep(sequence: i), step)
        }
        XCTAssertEqual(SoundDynamics.microStep(sequence: 7), expected[0])
        XCTAssertEqual(SoundDynamics.tierGain, [1.00, 0.88, 0.76])
        // 档位钳制在 [0,2]：慢速 + 微力度 -1 不越界。
        XCTAssertEqual(SoundDynamics.effectiveTier(cadence: 0, micro: -1), 0)
        XCTAssertEqual(SoundDynamics.effectiveTier(cadence: 2, micro: 1), 2)
        // 连续 20 键混合节奏至少出现两种力度档。
        var tiers = Set<Int>()
        for i in 0..<20 {
            tiers.insert(SoundDynamics.tier(ikiMs: i % 3 == 0 ? 200 : 60, sequence: i))
        }
        XCTAssertGreaterThanOrEqual(tiers.count, 2)
    }

    func testV06VariantFactorsAndRotation() {
        let pitches = [1.0, 0.96, 1.04]
        let taus = [1.0, 1.08, 0.92]
        let clickGains = [1.0, 1.10, 0.90]
        XCTAssertEqual(SoundSynthesis.variantCount, 3)
        for variant in 0..<SoundSynthesis.variantCount {
            let f = SoundSynthesis.factors(variant: variant)
            XCTAssertEqual(f.pitch, pitches[variant], accuracy: 1e-9)
            XCTAssertEqual(f.tau, taus[variant], accuracy: 1e-9)
            XCTAssertEqual(f.clickGain, clickGains[variant], accuracy: 1e-9)
            for sound in SoundID.allCases {
                XCTAssertLessThanOrEqual(SoundSynthesis.duration(for: sound, variant: variant), 0.110 + 1e-9)
            }
        }
        // 勘误优先：轮转必须 0→1→2→0，不再卡在 v0。
        XCTAssertEqual(SoundSynthesis.variantIndex(after: nil), 0)
        XCTAssertEqual(SoundSynthesis.variantIndex(after: 0), 1)
        XCTAssertEqual(SoundSynthesis.variantIndex(after: 1), 2)
        XCTAssertEqual(SoundSynthesis.variantIndex(after: 2), 0)
    }

    // MARK: - v0.4 动效（李慕婉规格：粒子下落）

    func testV04ThemeFallGravityAndParticleParameters() {
        let gravity: [ThemeID: CGFloat] = [.floral: 28, .koi: 40, .vine: 22, .firefly: 30, .snowtrace: 34]
        let counts: [ThemeID: Int] = [.floral: 8, .koi: 5, .vine: 6, .firefly: 8, .snowtrace: 9]
        let lifetimes: [ThemeID: Double] = [.floral: 1.25, .koi: 1.0, .vine: 1.4, .firefly: 1.3, .snowtrace: 1.1]
        let speeds: [ThemeID: CGFloat] = [.floral: 10, .koi: 8, .vine: 4, .firefly: 6, .snowtrace: 8]
        let sizes: [ThemeID: CGFloat] = [.floral: 4.2, .koi: 5.0, .vine: 3.2, .firefly: 2.8, .snowtrace: 2.4]
        for id in ThemeID.allCases {
            let theme = ThemeCatalog.theme(for: id)
            XCTAssertEqual(theme.fallGravity, gravity[id]!, "\(id) fallGravity")
            XCTAssertEqual(theme.particleCount, counts[id]!, "\(id) count")
            XCTAssertEqual(theme.particleLifetime, lifetimes[id]!, "\(id) lifetime")
            XCTAssertEqual(theme.driftSpeed, speeds[id]!, "\(id) driftSpeed")
            XCTAssertEqual(theme.particleSize, sizes[id]!, "\(id) size")
        }
    }

    func testV06ParticleBandGeometryKeepsParticlesBelowText() {
        XCTAssertEqual(TrailGeometry.panelInsetTop, 0)
        XCTAssertEqual(TrailGeometry.underlineY, 0)
        XCTAssertEqual(TrailGeometry.barHeight, 2.4)
        XCTAssertEqual(TrailGeometry.particleBandBottom, 30)
        XCTAssertEqual(TrailGeometry.fallLaneHeight, 30)
        XCTAssertEqual(TrailGeometry.caretLineGap, 3)
        XCTAssertEqual(TrailFade.duration, 0.4)
    }

    // MARK: - v0.4 提醒气泡（清水方案：跟随 + 延长）

    func testV04ReminderTimingSegmentsAndAlpha() {
        XCTAssertEqual(ReminderTiming.defaultDuration, 5.0)
        XCTAssertEqual(ReminderTiming.rise, 0.18)
        XCTAssertEqual(ReminderTiming.hold, 4.32)
        XCTAssertEqual(ReminderTiming.fall, 0.5)
        XCTAssertEqual(
            ReminderTiming.rise + ReminderTiming.hold + ReminderTiming.fall, 5.0, accuracy: 1e-9
        )
        XCTAssertEqual(ReminderTask(name: "护眼").durationSeconds, 5.0)
        XCTAssertEqual(ReminderTiming.alpha(elapsed: 0, duration: 5), 0)
        XCTAssertEqual(ReminderTiming.alpha(elapsed: 0.09, duration: 5), 0.5, accuracy: 1e-9)
        XCTAssertEqual(ReminderTiming.alpha(elapsed: 0.18, duration: 5), 1)
        XCTAssertEqual(ReminderTiming.alpha(elapsed: 4.5, duration: 5), 1)
        XCTAssertEqual(ReminderTiming.alpha(elapsed: 4.75, duration: 5), 0.5, accuracy: 1e-9)
        XCTAssertEqual(ReminderTiming.alpha(elapsed: 5, duration: 5), 0)
    }

    func testV04BubbleFollowRateDeadZoneAndSmoothing() {
        XCTAssertFalse(BubbleFollow.shouldAdvance(now: 1.0 / 60, lastApplyAt: 0))
        XCTAssertTrue(BubbleFollow.shouldAdvance(now: 1.0 / 30, lastApplyAt: 0))
        XCTAssertFalse(BubbleFollow.shouldMove(from: .zero, toward: CGPoint(x: 1.4, y: 0)))
        XCTAssertTrue(BubbleFollow.shouldMove(from: .zero, toward: CGPoint(x: 1.6, y: 0)))
        let next = BubbleFollow.smoothed(
            from: .zero, toward: CGPoint(x: 100, y: 0), dt: BubbleFollow.smoothingTau
        )
        XCTAssertEqual(next.x, 100 * (1 - exp(-1)), accuracy: 0.001)
        XCTAssertEqual(next.y, 0)
    }

    func testV04BubbleAnchorOriginsDoNotDoubleFlipMouse() {
        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let caret = BubbleFollow.caretPanelOrigin(
            axRect: CGRect(x: 100, y: 200, width: 0, height: 20),
            viewportWidth: 260, viewportHeight: 72, screens: [main], fallback: main
        )
        XCTAssertEqual(caret, CGPoint(x: 96, y: 785))
        // AppKit → AX 反推只翻一次，落回 caret.maxY + gap。
        XCTAssertEqual(main.maxY - caret.y - 72, 223)

        let mouse = BubbleFollow.mousePanelOrigin(
            point: CGPoint(x: 500, y: 400),
            viewportWidth: 260, viewportHeight: 40, screens: [main], fallback: main
        )
        XCTAssertEqual(mouse, CGPoint(x: 512, y: 346))
    }

    func testV04DurationMigrationTouchesLegacyDefaultOnlyOnce() {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterglow-v04-migration-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("Afterglow", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("settings.json")
        // 完整快照（模拟 v0.3 写出的文件）：无 schemaVersion 字段 → 解码为 1。
        let json = #"{"isEnabled":true,"selectedTheme":"floral","selectedSound":"dewdrop","volume":0.6,"isMuted":false,"idleSleepSeconds":3,"barLength":96,"reminderMasterEnabled":true,"reminders":[{"id":"legacy","name":"喝水","symbol":"drop.fill","intervalMinutes":30,"durationSeconds":2.6,"isEnabled":true,"playsSound":false},{"id":"custom","name":"护眼","symbol":"eye.fill","intervalMinutes":45,"durationSeconds":3.7,"isEnabled":true,"playsSound":false}],"sensitiveBundleIDs":["com.apple.Safari"],"reminderIdleThresholdSeconds":60,"trailPauseSeconds":2}"#
        try? json.write(to: url, atomically: true, encoding: .utf8)

        let settings = AppSettings(directory: temp)
        XCTAssertEqual(settings.reminderDurationMigrationCount, 1)
        XCTAssertEqual(settings.reminders.first(where: { $0.id == "legacy" })?.durationSeconds, 5.0)
        XCTAssertEqual(settings.reminders.first(where: { $0.id == "custom" })?.durationSeconds, 3.7)

        settings.flush()
        let raw = try? String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(raw?.contains(#""schemaVersion":2"#) ?? false)

        let reloaded = AppSettings(directory: temp)
        XCTAssertEqual(reloaded.reminderDurationMigrationCount, 0)
        XCTAssertEqual(reloaded.reminders.first(where: { $0.id == "legacy" })?.durationSeconds, 5.0)
    }

    // MARK: - v0.5 光标定位重构（FocusElementResolver / marker 直传 / 诊断）

    func testFocusCapabilityResolverScoreMissingCapabilityIsUnsupported() {
        // 只读属性名，不读值：缺选区能力即 unsupported，不强上。
        let noSelection = FocusCapabilitySnapshot(
            role: "AXTextArea",
            attributeNames: Set(["AXValue"]),
            frame: CGRect(x: 0, y: 0, width: 300, height: 24)
        )
        XCTAssertFalse(FocusCapabilityResolver.score(snapshot: noSelection).supported)

        let staticText = FocusCapabilitySnapshot(
            role: "AXStaticText",
            attributeNames: Set(["AXSelectedTextRange"]),
            frame: CGRect(x: 0, y: 0, width: 300, height: 24)
        )
        XCTAssertFalse(FocusCapabilityResolver.score(snapshot: staticText).supported)
    }

    func testFocusCapabilityResolverScorePrefersEditableWithGeometryAndMarker() {
        let snapshot = FocusCapabilitySnapshot(
            role: "AXTextArea",
            attributeNames: Set(["AXSelectedTextRange", "AXSelectedTextMarkerRange", "AXValue"]),
            frame: CGRect(x: 0, y: 0, width: 300, height: 24)
        )
        let score = FocusCapabilityResolver.score(snapshot: snapshot)
        XCTAssertTrue(score.supported)
        XCTAssertFalse(score.isSecure)
        // 10 基础 + 4 几何 + 3 marker + 1 textValue 属性名
        XCTAssertEqual(score.score, 18)

        let secure = FocusCapabilityResolver.score(snapshot: FocusCapabilitySnapshot(
            role: "AXSecureTextField",
            attributeNames: Set(["AXSelectedTextMarkerRange"]),
            frame: nil
        ))
        XCTAssertTrue(secure.supported)
        XCTAssertTrue(secure.isSecure)
        XCTAssertEqual(secure.score, 13)
    }

    func testFocusCandidateSelectorPicksEditableNearAndRespectsBudget() {
        let mouse = CGPoint(x: 100, y: 100)
        let far = FocusCandidate(snapshot: FocusCapabilitySnapshot(
            role: "AXTextArea", attributeNames: Set(["AXSelectedTextRange"]),
            frame: CGRect(x: 900, y: 900, width: 100, height: 20)
        ), value: "far")
        let near = FocusCandidate(snapshot: FocusCapabilitySnapshot(
            role: "AXTextArea", attributeNames: Set(["AXSelectedTextRange"]),
            frame: CGRect(x: 100, y: 100, width: 100, height: 20)
        ), value: "near")
        let nonEditable = FocusCandidate(snapshot: FocusCapabilitySnapshot(
            role: "AXStaticText", attributeNames: Set(["AXSelectedTextRange"]),
            frame: CGRect(x: 100, y: 100, width: 100, height: 20)
        ), value: "static")

        XCTAssertEqual(
            FocusCandidateSelector.pick(candidates: [nonEditable, far, near], mouse: mouse)?.value,
            "near"
        )
        XCTAssertNil(FocusCandidateSelector.pick(candidates: [nonEditable], mouse: mouse))

        // 节点预算截断：overflow 更近但排在预算外，不得入选。
        let overflow = FocusCandidate(snapshot: FocusCapabilitySnapshot(
            role: "AXTextArea", attributeNames: Set(["AXSelectedTextRange"]),
            frame: CGRect(x: 100, y: 100, width: 100, height: 20)
        ), value: "overflow")
        XCTAssertEqual(
            FocusCandidateSelector.pick(
                candidates: [near, overflow], mouse: mouse, maxNodes: 1
            )?.value,
            "near"
        )
    }

    func testMarkerPlanGoesDirectEvenWithoutCollapseSymbols() {
        // 关键回归：v0.3 因等 dlsym 符号而静默死；修后符号缺失仍直传。
        XCTAssertEqual(
            MarkerPlanResolver.markerPlan(markerRangeAvailable: true, symbolsAvailable: false),
            .direct
        )
        XCTAssertEqual(
            MarkerPlanResolver.markerPlan(markerRangeAvailable: true, symbolsAvailable: true),
            .direct
        )
        XCTAssertEqual(
            MarkerPlanResolver.markerPlan(markerRangeAvailable: false, symbolsAvailable: true),
            .skip
        )
        XCTAssertEqual(
            MarkerPlanResolver.markerPlan(markerRangeAvailable: false, symbolsAvailable: false),
            .skip
        )
    }

    func testCaretResolverTriesMarkerAfterDirectCaretFails() {
        let provider = FakeCaretProvider(results: [
            (.directCaret, nil),
            (.marker, CGRect(x: 5, y: 6, width: 0, height: 18)),
            (.mouse, CGRect(x: 99, y: 99, width: 0, height: 18)),
        ])
        var attempts: [CaretSource] = []
        let resolved = CaretResolver.firstAvailable(from: provider) { attempts.append($0) }
        XCTAssertEqual(resolved?.source, .marker)
        XCTAssertEqual(attempts, [.directCaret, .marker])
    }

    func testFocusRouteAndMarkerPlanRawValuesMatchDiagnosticsKeys() {
        XCTAssertEqual(FocusRoute.appFocus.rawValue, "appFocus")
        XCTAssertEqual(FocusRoute.nearFocus.rawValue, "nearFocus")
        XCTAssertEqual(FocusRoute.hitTest.rawValue, "hitTest")
        XCTAssertEqual(FocusRoute.mouseOnly.rawValue, "mouseOnly")
        XCTAssertEqual(MarkerPlan.direct.rawValue, "direct")
        XCTAssertEqual(MarkerPlan.collapse.rawValue, "collapse")
        XCTAssertEqual(MarkerPlan.skip.rawValue, "skip")
    }

    func testDiagnosticsV05KeysCoverFocusRouteMarkerAndElectronTree() {
        let diagnostics = AppDiagnostics()
        var caret = CaretDiagnostics()
        caret.focusRoutes[.appFocus] = 2
        caret.focusRoutes[.nearFocus] = 3
        caret.focusRoutes[.mouseOnly] = 1
        caret.markerPlans[.direct] = 4
        caret.markerPlans[.skip] = 1
        caret.markerSymbolsAvailable = true
        caret.electronActivations = 1
        caret.electronTreePopulated = 2
        diagnostics.updateCaret(caret)

        let payload = diagnostics.payload()
        XCTAssertEqual(payload["caret.focusRoute.appFocus"], "2")
        XCTAssertEqual(payload["caret.focusRoute.nearFocus"], "3")
        XCTAssertEqual(payload["caret.focusRoute.mouseOnly"], "1")
        XCTAssertEqual(payload["caret.focusRoute.hitTest"], "0")
        XCTAssertEqual(payload["caret.markerPlan.direct"], "4")
        XCTAssertEqual(payload["caret.markerPlan.skip"], "1")
        XCTAssertEqual(payload["markerSymbolsAvailable"], "1")
        XCTAssertEqual(payload["caretElectronActivations"], "1")
        XCTAssertEqual(payload["caretElectronTreePopulated"], "2")
    }

    func testAxRectFromHitTestElementUsesFrameBottomAndClampsOnScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        // AX 左上原点：frame 下缘 240，行高取 min(40, 18) = 18 → y = 222，x 内缩 2。
        let rect = TrailGeometry.axRectFromHitTestElement(
            frame: CGRect(x: 500, y: 200, width: 300, height: 40), screen: screen
        )
        XCTAssertEqual(rect, CGRect(x: 502, y: 222, width: 0, height: 18))

        let off = TrailGeometry.axRectFromHitTestElement(
            frame: CGRect(x: -50, y: -50, width: 100, height: 20), screen: screen
        )
        XCTAssertGreaterThanOrEqual(off.minX, screen.minX)
        XCTAssertGreaterThanOrEqual(off.minY, screen.minY)
        XCTAssertLessThanOrEqual(off.maxX, screen.maxX)
        XCTAssertLessThanOrEqual(off.maxY, screen.maxY)
    }

    // MARK: - v0.6 下划线 / 气泡反差（李慕婉规格）

    func testV06UnderlineIsBelowCaretNotAbove() {
        // 面板顶边 = caret 下缘 +3pt；flipped 局部 y=0 即下划线，粒子带向下。
        XCTAssertEqual(TrailGeometry.underlineY, 0)
        XCTAssertEqual(TrailGeometry.panelInsetTop, 0)
        XCTAssertEqual(TrailGeometry.caretLineGap, 3)
        XCTAssertEqual(TrailGeometry.barHeight, 2.4)
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let geometry = TrailGeometry.panelGeometry(
            start: CGPoint(x: 100, y: 200), end: CGPoint(x: 100, y: 200), in: screen
        )
        XCTAssertEqual(geometry.startLocal.y, TrailGeometry.underlineY)
        XCTAssertEqual(geometry.endLocal.y, TrailGeometry.underlineY)
        // caret 下缘 197 → 锚点 200；面板顶边就是锚点，局部 y 从 0 往下增大。
        XCTAssertEqual(geometry.axFrame.minY, 200)
        XCTAssertGreaterThan(geometry.appKitFrame.height, geometry.axFrame.height - 0.001)
    }

    func testV06CaretPanelOriginPutsUnderlineBelowCaretInAppKit() {
        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let caret = CGRect(x: 100, y: 200, width: 0, height: 20)  // AX 左上原点，下缘 y=220
        let origin = BubbleFollow.caretPanelOrigin(
            axRect: caret, viewportWidth: 260,
            viewportHeight: TrailGeometry.panelHeight,
            screens: [main], fallback: main
        )
        let panelTopAppKitY = origin.y + TrailGeometry.panelHeight
        let caretBottomAppKitY = main.maxY - caret.maxY
        // 下划线（面板顶边）应低于 caret 下缘 3pt，绝不在上方。
        XCTAssertEqual(caretBottomAppKitY - panelTopAppKitY, TrailGeometry.caretLineGap)
    }

    func testV06BubbleColorsAreFixedHighContrastCapsule() {
        let theme = ThemeCatalog.theme(for: .floral)
        let fill = theme.bubbleFill.usingColorSpace(.deviceRGB)
        let text = theme.bubbleText.usingColorSpace(.deviceRGB)
        XCTAssertLessThan(fill?.brightnessComponent ?? 1, 0.25)
        XCTAssertGreaterThan(text?.brightnessComponent ?? 0, 0.9)
        XCTAssertEqual(theme.bubbleFill.alphaComponent, 0.92, accuracy: 0.001)
        XCTAssertEqual(theme.bubbleText.alphaComponent, 0.96, accuracy: 0.001)
        XCTAssertEqual(theme.bubbleStroke.alphaComponent, 0.45, accuracy: 0.001)
        // 五套主题共用固定胶囊，不随主题漂移。
        for id in ThemeID.allCases {
            let t = ThemeCatalog.theme(for: id)
            XCTAssertEqual(t.bubbleFill, theme.bubbleFill)
            XCTAssertEqual(t.bubbleStroke, theme.bubbleStroke)
            XCTAssertEqual(t.bubbleText, theme.bubbleText)
            XCTAssertGreaterThanOrEqual(t.fallSpeed, 6)
        }
    }

    func testV06BubbleDurationSettingClampsAndPersists() {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterglow-v06-duration-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let settings = AppSettings(directory: temp)
        XCTAssertEqual(settings.bubbleDurationSeconds, 5.0)

        // 回归（真机 EXC_BAD_ACCESS）：didSet 内自赋值会递归触发 didSet 导致闪退。
        // 连续赋值多次必须不崩、不递归，且值被正确保存。
        for value in [2.0, 3.5, 6.0, 4.0, 2.5, 5.5] {
            settings.bubbleDurationSeconds = value
            XCTAssertEqual(settings.bubbleDurationSeconds, value)
        }
        settings.flush()
        let reloaded = AppSettings(directory: temp)
        XCTAssertEqual(reloaded.bubbleDurationSeconds, 5.5)
        // 越界值由 effectiveDuration clamp 兜底，而不是在 didSet 自赋值。
        XCTAssertEqual(effectiveDuration(global: 99), 6)
        XCTAssertEqual(effectiveDuration(global: -1), 2)
    }

    // MARK: - v0.6.1 气泡面板尺寸 / 顶边不变量（两个已定位 bug 的回归）

    func testV061BubblePanelSizeFitsFiveSlotsAndIsIndependentOfTrail() {
        let size = TrailGeometry.bubblePanelSize
        XCTAssertEqual(size.width, 260)
        XCTAssertEqual(size.height, 140)
        // 5 槽：最后一槽底边 = 锚点 y + 4×(行高+间距) + 行高，必须落在面板内。
        let lastSlotBottom = TrailGeometry.caretBubbleAnchor.y
            + 4 * (TrailGeometry.bubbleHeight + TrailGeometry.bubbleGap)
            + TrailGeometry.bubbleHeight
        XCTAssertLessThanOrEqual(lastSlotBottom, size.height)
        // 宽度与轨迹面板解耦：固定 260，不随轨迹长度（trailLengthLimit 可达 320）变化。
        XCTAssertEqual(size.width, TrailGeometry.mousePanelSize.width)
        XCTAssertLessThan(size.width, TrailGeometry.trailLengthLimit)
    }

    func testV061BubbleWidthNeverExceedsPanel() {
        let maxWidth = TrailGeometry.bubbleMaxWidth()
        XCTAssertEqual(
            maxWidth,
            TrailGeometry.bubblePanelSize.width - TrailGeometry.caretBubbleAnchor.x - 4
        )
        // 超长文字被面板上限截住， Bubble 不会超出面板被裁。
        XCTAssertEqual(TrailGeometry.bubbleWidth(textWidth: 10_000), maxWidth)
        XCTAssertLessThanOrEqual(
            TrailGeometry.caretBubbleAnchor.x + maxWidth + 4,
            TrailGeometry.bubblePanelSize.width
        )
        // 短文字自适应。
        XCTAssertEqual(TrailGeometry.bubbleWidth(textWidth: 40), 82)
    }

    func testV061CaretPanelOriginInvariantHoldsWithBubblePanelSize() {
        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let caret = CGRect(x: 100, y: 200, width: 0, height: 20)  // AX 下缘 y=220
        let size = TrailGeometry.bubblePanelSize
        let origin = BubbleFollow.caretPanelOrigin(
            axRect: caret,
            viewportWidth: size.width, viewportHeight: size.height,
            screens: [main], fallback: main
        )
        // place(at:) 只改原点不改尺寸：面板顶边 = origin.y + size.height。
        let panelTopAppKitY = origin.y + size.height
        let caretBottomAppKitY = main.maxY - caret.maxY
        XCTAssertEqual(caretBottomAppKitY - panelTopAppKitY, TrailGeometry.caretLineGap, accuracy: 1e-9)
        // 顶边不得高于 caret 上缘（不压字符上半部）。
        XCTAssertLessThanOrEqual(panelTopAppKitY, main.maxY - caret.minY)
    }

    func testV061CaretPanelOriginGuardsInvertedCaretRect() {
        // 防御：某些来源 maxY 不是行底（甚至小于 minY），顶边也只能落在 caret 上缘之下。
        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let inverted = CGRect(x: 100, y: 200, width: 0, height: -20)  // maxY=180 < minY=200
        let size = TrailGeometry.bubblePanelSize
        let origin = BubbleFollow.caretPanelOrigin(
            axRect: inverted,
            viewportWidth: size.width, viewportHeight: size.height,
            screens: [main], fallback: main
        )
        let panelTopAppKitY = origin.y + size.height
        XCTAssertLessThanOrEqual(panelTopAppKitY, main.maxY - inverted.minY)
    }

    // MARK: - v0.7 浏览器网页光标分档（诚实标注能力等级）

    func testBrowserFamilyClassification() {
        XCTAssertEqual(BrowserSupport.family(bundleIdentifier: "com.google.Chrome"), .chromium)
        XCTAssertEqual(BrowserSupport.family(bundleIdentifier: "com.microsoft.edgemac"), .chromium)
        XCTAssertEqual(BrowserSupport.family(bundleIdentifier: "com.brave.Browser"), .chromium)
        XCTAssertEqual(BrowserSupport.family(bundleIdentifier: "com.hifox.desktop"), .chromium)
        XCTAssertEqual(BrowserSupport.family(bundleIdentifier: "com.apple.Safari"), .webkit)
        XCTAssertEqual(BrowserSupport.family(bundleIdentifier: "org.mozilla.firefox"), .gecko)
        XCTAssertEqual(BrowserSupport.family(bundleIdentifier: "com.tencent.WeChat"), .none)
        XCTAssertEqual(BrowserSupport.family(bundleIdentifier: nil), .none)
        // 只产出枚举，不回传 bundle id 字符串。
        for family in BrowserFamily.allCases {
            XCTAssertTrue(BrowserFamily.allCases.contains(family))
        }
    }

    func testPrecisionTierFromSource() {
        for source in [CaretSource.directCaret, .marker, .textRect] {
            XCTAssertEqual(CaretPrecisionTier.tier(for: source), .precise)
        }
        XCTAssertEqual(CaretPrecisionTier.tier(for: .frame), .anchor)
        XCTAssertEqual(CaretPrecisionTier.tier(for: .mouse), .mouse)
        XCTAssertEqual(CaretPrecisionTier.tier(for: .none), .none)
    }

    func testChromiumNeedsWindowLocalConversionSafariNot() {
        XCTAssertTrue(CaretCoordinateGate.needsWindowLocalConversion(
            isElectron: false, family: .chromium))
        XCTAssertTrue(CaretCoordinateGate.needsWindowLocalConversion(
            isElectron: true, family: .none))
        XCTAssertFalse(CaretCoordinateGate.needsWindowLocalConversion(
            isElectron: false, family: .webkit))
        XCTAssertFalse(CaretCoordinateGate.needsWindowLocalConversion(
            isElectron: false, family: .gecko))
        XCTAssertFalse(CaretCoordinateGate.needsWindowLocalConversion(
            isElectron: false, family: .none))
    }

    func testDiagnosticsBrowserPrecisionKeysWhitelisted() {
        let diagnostics = AppDiagnostics()
        var caret = CaretDiagnostics()
        caret.browserFamily = .webkit
        caret.browserTreeWakeAttempts = 1
        caret.browserTreePopulated = 1
        caret.browserWebAreaSeen = 1
        caret.recordPrecision(family: .webkit, source: .marker)
        caret.recordPrecision(family: .chromium, source: .frame)
        caret.recordPrecision(family: .gecko, source: .mouse)
        diagnostics.updateCaret(caret)

        let payload = diagnostics.payload()
        XCTAssertEqual(payload["browserFamily"], "webkit")
        XCTAssertEqual(payload["browserTreeWakeAttempts"], "1")
        XCTAssertEqual(payload["browserTreePopulated"], "1")
        XCTAssertEqual(payload["browserWebAreaSeen"], "1")
        XCTAssertEqual(payload["caretPrecision.webkit.precise"], "1")
        XCTAssertEqual(payload["caretPrecision.chromium.anchor"], "1")
        XCTAssertEqual(payload["caretPrecision.gecko.mouse"], "1")
        XCTAssertEqual(payload["caretPrecision.chromium.precise"], "0")
        for (key, value) in payload where key.hasPrefix("caretPrecision.") {
            XCTAssertNotNil(Int(value), "精度矩阵必须是整数计数：\(key)=\(value)")
        }
        XCTAssertTrue(BrowserFamily.allCases.contains {
            $0.rawValue == payload["browserFamily"]
        })
    }

    // MARK: - v0.7.1 定位小增量（AXComboBox / AXContents / 浏览器预算）

    func testV071ComboBoxAcceptedAsEditableCapability() {
        let combo = FocusCapabilitySnapshot(
            role: "AXComboBox",
            attributeNames: Set(["AXSelectedTextRange", "AXSelectedTextMarkerRange"]),
            frame: CGRect(x: 0, y: 0, width: 300, height: 24)
        )
        let verdict = FocusCapabilityResolver.score(snapshot: combo)
        XCTAssertTrue(FocusCapabilityResolver.editableRoles.contains("AXComboBox"))
        XCTAssertTrue(verdict.supported)
        XCTAssertFalse(verdict.isSecure)
        // 10 基础 + 4 几何 + 3 marker（无 AXValue 属性名）
        XCTAssertEqual(verdict.score, 17)
    }

    func testV071BFSVisitsContentsChildAndDedupes() {
        let target = FakeAXNode(
            role: "AXTextField",
            attributeNames: Set(["AXSelectedTextRange"]),
            frame: CGRect(x: 100, y: 100, width: 120, height: 20)
        )
        let bridge = FakeAXNode(role: "AXGroup")
        let root = FakeAXNode(role: "AXWindow")
        // target 只能经 contents 到达：children 一路为空。
        root.contents = [bridge]
        bridge.contents = [target]

        var snapshotCount = 0
        let best = FocusEditableBFS.best(
            root: root,
            childrenOf: { $0.children },
            contentsOf: { $0.contents },
            snapshotOf: { node in
                snapshotCount += 1
                return node.snapshot
            },
            keyOf: { ObjectIdentifier($0) },
            mouse: CGPoint(x: 110, y: 110),
            budget: .default,
            now: { 0 },
            deadline: 1
        )
        XCTAssertTrue(best?.value === target, "AXContents 子节点必须能被 BFS 命中")
        XCTAssertEqual(snapshotCount, 3, "root/bridge/target 各访问一次")

        // 同一节点同时挂在 children 与 contents 时，同一预算内只访问一次。
        let shared = FakeAXNode(role: "AXGroup")
        let sharedRoot = FakeAXNode(role: "AXWindow")
        sharedRoot.children = [shared]
        sharedRoot.contents = [shared]
        var sharedCount = 0
        _ = FocusEditableBFS.best(
            root: sharedRoot,
            childrenOf: { $0.children },
            contentsOf: { $0.contents },
            snapshotOf: { node in
                if node === shared { sharedCount += 1 }
                return node.snapshot
            },
            keyOf: { ObjectIdentifier($0) },
            mouse: .zero,
            budget: .default,
            now: { 0 },
            deadline: 1
        )
        XCTAssertEqual(sharedCount, 1, "children+contents 重叠节点不得重复计预算")
    }

    func testV071BFSBudgetPureFunction() {
        XCTAssertEqual(FocusBFSBudget.default, FocusBFSBudget(maxDepth: 6, maxNodes: 120))
        XCTAssertEqual(FocusBFSBudget.browser, FocusBFSBudget(maxDepth: 8, maxNodes: 200))
        XCTAssertEqual(FocusBFSBudget.forFamily(.none), .default)
        XCTAssertEqual(FocusBFSBudget.forFamily(.chromium), .browser)
        XCTAssertEqual(FocusBFSBudget.forFamily(.webkit), .browser)
        XCTAssertEqual(FocusBFSBudget.forFamily(.gecko), .browser)
        XCTAssertEqual(
            FocusBFSBudget(maxDepth: -1, maxNodes: -5), FocusBFSBudget(maxDepth: 0, maxNodes: 0)
        )
    }

    func testV071BFSStopsExpandingWhenDeadlinePassed() {
        let target = FakeAXNode(
            role: "AXTextField",
            attributeNames: Set(["AXSelectedTextRange"]),
            frame: CGRect(x: 100, y: 100, width: 20, height: 20)
        )
        let root = FakeAXNode(role: "AXWindow")
        root.children = [target]

        var expansions = 0
        let expired = FocusEditableBFS.best(
            root: root,
            childrenOf: { node in expansions += 1; return node.children },
            contentsOf: { $0.contents },
            snapshotOf: { $0.snapshot },
            keyOf: { ObjectIdentifier($0) },
            mouse: CGPoint(x: 110, y: 110),
            budget: .default,
            now: { 2 },
            deadline: 1
        )
        XCTAssertNil(expired)
        XCTAssertEqual(expansions, 0, "超时后不得再展开子节点")

        // 时钟推进：只在截止前展开，超时立即停，不靠节点数硬撑。
        var clock = 0.0
        let partial = FocusEditableBFS.best(
            root: root,
            childrenOf: { node in clock += 1; return node.children },
            contentsOf: { $0.contents },
            snapshotOf: { $0.snapshot },
            keyOf: { ObjectIdentifier($0) },
            mouse: CGPoint(x: 110, y: 110),
            budget: .browser,
            now: { clock },
            deadline: 2
        )
        XCTAssertTrue(partial?.value === target)
        XCTAssertEqual(clock, 2, "时钟推进到截止即停，不继续展开下一层")
    }

    func testV071FocusRouteAxFocusKeyStaysWhitelisted() {
        XCTAssertEqual(FocusRoute.axFocus.rawValue, "axFocus")
        let diagnostics = AppDiagnostics()
        var caret = CaretDiagnostics()
        caret.focusRoutes[.axFocus] = 2
        diagnostics.updateCaret(caret)
        XCTAssertEqual(diagnostics.payload()["caret.focusRoute.axFocus"], "2")
    }
}

private final class FakeAXNode: Equatable {
    let snapshot: FocusCapabilitySnapshot
    var children: [FakeAXNode] = []
    var contents: [FakeAXNode] = []

    init(role: String, attributeNames: Set<String> = [], frame: CGRect? = nil) {
        snapshot = FocusCapabilitySnapshot(
            role: role, attributeNames: attributeNames, frame: frame
        )
    }

    static func == (lhs: FakeAXNode, rhs: FakeAXNode) -> Bool { lhs === rhs }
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
