import AppKit
import Combine
import Foundation

/// 总装：键盘 → 隐私判定 → 光标定位 → 视觉/音效 → 提醒。
/// 这是唯一持有各子系统的对象，AppDelegate 只负责菜单与设置窗口。
@MainActor
public final class AfterglowCoordinator {
    private let settings: AppSettings
    private let keyboard = KeyboardMonitor()
    private let caretLocator = CaretLocator()
    private let privacy = PrivacyGuard()
    private let keystrokes = KeystrokeStore()
    private let sounds = SoundEngine()
    private let panel = OverlayPanel()
    private let view: AfterglowView

    /// 权限状态与诊断（内存态，只含状态枚举与计数）。
    public let permissions = PermissionCoordinator()
    public let diagnostics = AppDiagnostics()

    private var reminderManager: ReminderManager!
    private var renderTimer: Timer?
    private var permissionTimer: Timer?
    private var activeObserver: NSObjectProtocol?
    private var cancellables: Set<AnyCancellable> = []
    private var started = false
    private var lastCaretSecure = false
    private var lastPreviewAcceptedAt: TimeInterval?
    private let previewDebounceInterval: TimeInterval = 0.2
    /// AX 定位走后台队列，用请求序号丢弃迟到结果，避免旧帧覆盖新轨迹。
    private var keystrokeRequestID: UInt64 = 0
    private var lastProcessedRequestID: UInt64 = 0
    /// 连续输入会话：轨迹起止锚点与 2s 生命周期，同时决定提醒气泡贴光标还是贴鼠标。
    private var session = TrailSession()

    /// v0.4 提醒气泡会话：唯一状态源；renderTick 是 panel 位置的唯一写入点。
    private enum BubbleAnchorKind { case caret, mouse }
    private struct ActiveBubble {
        var anchor: BubbleAnchorKind
        let startedAt: TimeInterval
        let duration: TimeInterval
        var lastTarget: CGPoint   // AppKit 全局坐标下的 panel 原点（左下原点）
        var lastApplyAt: TimeInterval
        var isFirstFrame: Bool
        var caretMissSince: TimeInterval?
    }
    private var activeBubble: ActiveBubble?

    private var fallbackScreenFrame: CGRect {
        NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)
    }

    public init(settings: AppSettings) {
        self.settings = settings
        self.view = AfterglowView(
            theme: ThemeCatalog.theme(for: settings.selectedTheme),
            barLength: CGFloat(settings.barLength)
        )
        panel.contentView = view
        privacy.sensitiveBundleIDs = Set(settings.sensitiveBundleIDs)
        sounds.setVolume(settings.volume)
        sounds.setMuted(settings.isMuted)

        // 诊断聚合：只接状态/计数回调，不传任何键位、坐标或内容。
        keyboard.onDiagnostics = { [weak self] snapshot in
            self?.diagnostics.updateTap(snapshot)
        }
        // 只用诊断快照回调（其中 successes 已按来源计数），避免与 onCaretSource 重复计数。
        caretLocator.onCaretDiagnostics = { [weak self] snapshot in
            self?.diagnostics.updateCaret(snapshot)
        }
        sounds.statusHandler = { [weak self] status, counters in
            self?.diagnostics.updateAudio(status, counters: counters)
        }

        settings.$volume
            .sink { [weak self] in self?.sounds.setVolume($0) }
            .store(in: &cancellables)
        settings.$isMuted
            .sink { [weak self] in self?.sounds.setMuted($0) }
            .store(in: &cancellables)
        settings.$sensitiveBundleIDs
            .sink { [weak self] in self?.privacy.sensitiveBundleIDs = Set($0) }
            .store(in: &cancellables)

        reminderManager = ReminderManager(
            settings: settings,
            isSuppressed: { [weak self] in
                guard let self else { return true }
                let status = self.privacy.status(
                    secureInput: self.lastCaretSecure,
                    idleThreshold: self.settings.reminderIdleThresholdSeconds
                )
                return status.shouldSuppressReminder(
                    idleThreshold: self.settings.reminderIdleThresholdSeconds
                )
            },
            onTrigger: { [weak self] task in
                guard let self else { return }
                DispatchQueue.main.async { self.presentReminder(task) }
            }
        )

        keyboard.handler = { [weak self] event in
            guard let self, !event.isAutoRepeat else { return }
            DispatchQueue.main.async { self.handleKey() }
        }

        // TCC 授权常在应用运行时变更：回到前台或轮询时重查状态并重试。
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleBecameActive() }
        }
    }

    // 不在 deinit 调 stop()：stop 是 @MainActor 隔离的，deinit 无法保证在主 Actor 上执行。
    // AppDelegate.applicationWillTerminate 会显式调用 stop()，各子系统自身 deinit 也会释放资源。

    public var todayKeystrokes: Int { keystrokes.todayCount() }

    public var permissionState: PermissionState { permissions.refresh() }

    /// 供菜单 / 设置调用：请求输入监控并在就绪时立刻重试启动监听。
    public func requestInputMonitoring() {
        permissions.requestInputMonitoring()
        handleBecameActive()
    }

    /// 试听走非阻塞入口：主线程不碰 AVAudioEngine；连点防抖，避免叠加调度触发真机异常。
    public func previewSound(_ sound: SoundID) {
        let now = Date.timeIntervalSinceReferenceDate
        guard AudioPreviewDebounce.shouldAccept(
            lastAcceptedAt: lastPreviewAcceptedAt,
            now: now,
            interval: previewDebounceInterval
        ) else { return }
        lastPreviewAcceptedAt = now
        sounds.preview(sound)
    }

    public func retryAudio() {
        sounds.restart()
    }

    /// 清零诊断计数（仅内存态），供电设置页按钮调用。
    public func resetDiagnostics() {
        keyboard.resetDiagnostics()
        caretLocator.resetDiagnostics()
        sounds.resetDiagnostics()
        diagnostics.reset()
    }

    public static var isAccessibilityGranted: Bool {
        PermissionCoordinator.isAccessibilityGranted
    }

    @discardableResult
    public static func requestAccessibilityPermission() -> Bool {
        PermissionCoordinator.requestAccessibilityPermission()
    }

    public func start() {
        guard !started else { return }
        started = true
        diagnostics.updatePermission(permissions.refresh())
        retryStartIfReady()

        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollPermissions() }
        }
        RunLoop.main.add(permissionTimer!, forMode: .common)

        reminderManager.start()
    }

    public func stop() {
        keyboard.stop()
        reminderManager.stop()
        renderTimer?.invalidate()
        renderTimer = nil
        permissionTimer?.invalidate()
        permissionTimer = nil
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
            self.activeObserver = nil
        }
        panel.orderOut(nil)
        session.clear()
        activeBubble = nil
        view.clearTrailImmediately()
        started = false
    }

    // MARK: - 权限与 tap 启动门禁

    private func retryStartIfReady() {
        let state = permissions.refresh()
        diagnostics.updatePermission(state)
        // tap 只有在辅助功能 + 输入监控都到位时才可能创建成功；否则保持停止，
        // 状态与引导入口由菜单 / 设置展示。
        guard state == .ready else { return }
        keyboard.start()
        diagnostics.updateTap(keyboard.currentDiagnostics)
    }

    private func pollPermissions() {
        guard started else { return }
        let state = permissions.refresh()
        if state != diagnostics.permission {
            diagnostics.updatePermission(state)
        }
        if state == .ready && !keyboard.isListening {
            retryStartIfReady()
        }
    }

    private func handleBecameActive() {
        guard started else { return }
        pollPermissions()
    }

    // MARK: - 敲击处理

    private func handleKey() {
        guard settings.isEnabled, PermissionCoordinator.isAccessibilityGranted else { return }

        // 本地计数：只加一，不记录键位/时间/内容。
        keystrokes.record()

        keystrokeRequestID += 1
        let requestID = keystrokeRequestID
        caretLocator.locate { [weak self] caret in
            guard let self, requestID >= self.lastProcessedRequestID else { return }
            self.lastProcessedRequestID = requestID
            self.apply(caret: caret)
        }
    }

    /// 主线程应用一次 AX 定位结果（结果/诊断已由 CaretLocator 投递到主线程）。
    private func apply(caret: CaretInfo) {
        lastCaretSecure = caret.isSecure
        let status = privacy.status(
            secureInput: caret.isSecure,
            idleThreshold: settings.reminderIdleThresholdSeconds
        )
        guard !status.shouldHide, let rect = caret.rect else {
            // 隐私隐藏 / 拿不到光标：立即清轨迹，绝不把轨迹留在密码框上。
            session.clear()
            view.clearTrailImmediately()
            panel.orderOut(nil)
            return
        }

        let now = Date.timeIntervalSinceReferenceDate
        session.feed(
            rect: rect,
            source: caret.source,
            now: now,
            pause: settings.trailPauseSeconds,
            lineTolerance: TrailGeometry.lineTolerance
        )
        let bubbleAlive = activeBubble.map { now < $0.startedAt + $0.duration } ?? false
        if let start = session.startPoint, let end = session.endPoint {
            let geometry: TrailGeometry.PanelGeometry
            if bubbleAlive {
                // v0.4：气泡存活期间 place 由跟随独占，这里只取局部坐标画轨迹。
                let screen = TrailGeometry.screenFrame(
                    containingAX: end,
                    screens: NSScreen.screens.map(\.frame),
                    fallback: fallbackScreenFrame
                )
                geometry = TrailGeometry.trailGeometry(start: start, end: end, in: screen)
            } else {
                geometry = panel.place(spanningFrom: start, to: end)
            }
            view.setTrail(start: geometry.startLocal, end: geometry.endLocal)
        }
        if !bubbleAlive { view.setBubbleAnchor(TrailGeometry.caretBubbleAnchor) }
        view.theme = ThemeCatalog.theme(for: settings.selectedTheme)
        view.barLength = CGFloat(settings.barLength)
        view.registerKey()
        sounds.play(settings.selectedSound)
        panel.orderFrontRegardless()
        startRenderLoop()
    }

    // MARK: - 提醒呈现

    private func presentReminder(_ task: ReminderTask) {
        guard settings.isEnabled, settings.reminderMasterEnabled else { return }
        caretLocator.locate { [weak self] caret in
            guard let self else { return }
            self.applyReminder(task, caret: caret)
        }
    }

    private func applyReminder(_ task: ReminderTask, caret: CaretInfo) {
        let status = privacy.status(
            secureInput: caret.isSecure,
            idleThreshold: settings.reminderIdleThresholdSeconds
        )
        guard !status.shouldSuppressReminder(
            idleThreshold: settings.reminderIdleThresholdSeconds
        ) else { return }

        // 2s 会话内算「正在键入」贴光标；否则贴鼠标。60s 抑制门控在上方，互不混用。
        let now = Date.timeIntervalSinceReferenceDate
        let anchor = ReminderAnchorResolver.anchor(
            sessionActive: session.isActive(at: now, pause: settings.trailPauseSeconds),
            caretRect: caret.rect,
            mouse: NSEvent.mouseLocation
        )
        let size = panel.frame.size
        let kind: BubbleAnchorKind
        let target: CGPoint
        switch anchor {
        case .caret(let rect):
            kind = .caret
            diagnostics.recordReminderAnchor(.caret)
            view.setBubbleAnchor(TrailGeometry.caretBubbleAnchor)
            // AX→AppKit 翻转只发生在 BubbleFollow 内，这里不重复转换。
            target = BubbleFollow.caretPanelOrigin(
                axRect: rect,
                viewportWidth: size.width, viewportHeight: size.height,
                screens: NSScreen.screens.map(\.frame), fallback: fallbackScreenFrame
            )
        case .mouse(let point):
            kind = .mouse
            diagnostics.recordReminderAnchor(.mouse)
            // 无键入时不显示轨迹；mouseLocation 已是 AppKit 坐标，原样传入不翻 Y。
            view.setTrail(start: nil, end: nil)
            view.setBubbleAnchor(TrailGeometry.mouseBubbleAnchor)
            target = BubbleFollow.mousePanelOrigin(
                point: point,
                viewportWidth: size.width, viewportHeight: size.height,
                screens: NSScreen.screens.map(\.frame), fallback: fallbackScreenFrame
            )
        }
        // 唯一状态源；panel.place 留给 renderTick 首帧，避免出现第二处写入点。
        let duration = task.durationSeconds
        activeBubble = ActiveBubble(
            anchor: kind, startedAt: now, duration: duration,
            lastTarget: target, lastApplyAt: now, isFirstFrame: true, caretMissSince: nil
        )
        view.showReminder(
            text: task.name,
            symbol: task.symbol,
            duration: duration,
            now: now
        )
        if task.playsSound { sounds.play(.chime) }
        panel.orderFrontRegardless()
        startRenderLoop()
    }

    /// 气泡存活期间的当前目标位置（AppKit 全局坐标，左下原点）。
    /// caret 一路实时重取会话光标 rect；mouse 一路用 NSEvent.mouseLocation，绝不翻 Y。
    private func bubbleTarget(for bubble: ActiveBubble, now: TimeInterval) -> CGPoint? {
        let size = panel.frame.size
        switch bubble.anchor {
        case .mouse:
            return BubbleFollow.mousePanelOrigin(
                point: NSEvent.mouseLocation,
                viewportWidth: size.width, viewportHeight: size.height,
                screens: NSScreen.screens.map(\.frame), fallback: fallbackScreenFrame
            )
        case .caret:
            guard session.isActive(at: now, pause: settings.trailPauseSeconds),
                  let rect = session.lastRect else { return nil }
            return BubbleFollow.caretPanelOrigin(
                axRect: rect,
                viewportWidth: size.width, viewportHeight: size.height,
                screens: NSScreen.screens.map(\.frame), fallback: fallbackScreenFrame
            )
        }
    }

    /// renderTick 中唯一写 panel 位置的地方：首帧直接落位，之后 30fps 限频 + 1.5pt 死区 + τ≈70ms 平滑。
    private func followBubble(now: TimeInterval) {
        guard var bubble = activeBubble else { return }
        guard now < bubble.startedAt + bubble.duration else {
            activeBubble = nil      // 消失即停跟随，位置交还轨迹层
            return
        }
        guard BubbleFollow.shouldAdvance(now: now, lastApplyAt: bubble.lastApplyAt) else { return }
        let dt = max(0, min(0.1, now - bubble.lastApplyAt))

        var target = bubbleTarget(for: bubble, now: now)
        if bubble.anchor == .caret {
            if target == nil {
                if let missed = bubble.caretMissSince, now - missed > 0.5 {
                    // 连续 >0.5s 取不到光标：降级鼠标跟随，不闪跳。
                    bubble.anchor = .mouse
                    bubble.isFirstFrame = true
                    bubble.caretMissSince = nil
                    view.setBubbleAnchor(TrailGeometry.mouseBubbleAnchor)
                    target = bubbleTarget(for: bubble, now: now)
                } else if bubble.caretMissSince == nil {
                    bubble.caretMissSince = now
                }
            } else {
                bubble.caretMissSince = nil
            }
        }

        if let resolved = target {
            if bubble.isFirstFrame {
                panel.place(at: resolved)
                bubble.lastTarget = resolved
                bubble.isFirstFrame = false
            } else if BubbleFollow.shouldMove(from: bubble.lastTarget, toward: resolved) {
                let next = BubbleFollow.smoothed(from: bubble.lastTarget, toward: resolved, dt: dt)
                panel.place(at: next)
                bubble.lastTarget = next
            }
        }
        bubble.lastApplyAt = now
        activeBubble = bubble
    }

    // MARK: - 渲染循环（空闲即停）

    private func startRenderLoop() {
        guard renderTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.renderTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        renderTimer = timer
    }

    private func renderTick() {
        let now = Date.timeIntervalSinceReferenceDate
        // 气泡跟随先跑：此时还能用到尚未过期的会话光标 rect；也是 panel 位置唯一写入点。
        followBubble(now: now)
        // 轨迹 2s 生命周期独立于 3s 能量衰减；过期即清轨迹层，避免斜线/残留亮段。
        if session.expire(now: now, pause: settings.trailPauseSeconds) {
            view.setTrail(start: nil, end: nil)
        }
        view.tick(now: now, idleSleepSeconds: settings.idleSleepSeconds)
        if view.isAnimating {
            view.needsDisplay = true
        } else {
            renderTimer?.invalidate()
            renderTimer = nil
            panel.orderOut(nil)
        }
    }
}
