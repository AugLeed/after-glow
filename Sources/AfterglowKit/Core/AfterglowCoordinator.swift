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

    /// v0.6 气泡队列：view 持有队列状态；这里只跟踪队首的跟随（panel 位置唯一写入点）。
    private enum BubbleAnchorKind { case caret, mouse }
    private struct BubbleFollowState {
        var id: UUID
        var anchor: BubbleAnchorKind
        var lastTarget: CGPoint   // AppKit 全局坐标下的 panel 原点（左下原点）
        var lastApplyAt: TimeInterval
        var isFirstFrame: Bool
        var caretMissSince: TimeInterval?
    }
    private var bubbleFollow: BubbleFollowState?
    private var bubbleAnchors: [UUID: BubbleAnchorKind] = [:]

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
        bubbleFollow = nil
        bubbleAnchors.removeAll()
        view.clearReminders()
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
            // 隐私隐藏 / 拿不到光标：立即清轨迹与气泡，绝不把内容留在密码框上。
            session.clear()
            view.clearTrailImmediately()
            view.clearReminders()
            bubbleFollow = nil
            bubbleAnchors.removeAll()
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
        let bubbleAlive = !view.bubbleQueue.items.isEmpty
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
        // v0.6.1：气泡尺寸与窄轨迹面板解耦；origin 与 place(at:) 必须共用同一尺寸。
        let size = TrailGeometry.bubblePanelSize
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
        // v0.6：时长统一走全局滑块（2–6s），per-task durationSeconds 暂不参与。
        let duration = effectiveDuration(global: settings.bubbleDurationSeconds)
        view.showReminder(
            taskID: task.id,
            text: task.name,
            symbol: task.symbol,
            duration: duration,
            now: now
        )
        guard let item = view.bubbleQueue.items.last else { return }
        bubbleAnchors[item.id] = kind
        // 只有新气泡成为队首时才重置跟随状态；后续槽位沿用队首的 panel 跟随。
        if view.bubbleQueue.items.count == 1 {
            // v0.6.1：第一条入队即切到气泡专用尺寸，避免沿用窄轨迹宽度裁掉气泡。
            panel.ensureBubbleSize()
            bubbleFollow = BubbleFollowState(
                id: item.id, anchor: kind,
                lastTarget: target, lastApplyAt: now,
                isFirstFrame: true, caretMissSince: nil
            )
        }
        if task.playsSound { sounds.play(.chime) }
        panel.orderFrontRegardless()
        startRenderLoop()
    }

    /// 气泡存活期间的当前目标位置（AppKit 全局坐标，左下原点）。
    /// caret 一路实时重取会话光标 rect；mouse 一路用 NSEvent.mouseLocation，绝不翻 Y。
    private func bubbleTarget(for kind: BubbleAnchorKind, now: TimeInterval) -> CGPoint? {
        // v0.6.1：跟随目标与 applyReminder / place(at:) 统一用 bubblePanelSize，
        // 保证面板顶边恒等于 screen.maxY - (caret 下缘 + gap)，不被轨迹高度带偏。
        let size = TrailGeometry.bubblePanelSize
        switch kind {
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

    /// renderTick 中唯一写 panel 位置的地方：只跟随队首，槽位 1–4 在 view 内相对锚点错开。
    private func followBubble(now: TimeInterval) {
        guard let head = view.bubbleQueue.items.first else {
            // v0.6.1：气泡队列清空，恢复轨迹尺寸模式；下一次 place(spanningFrom:) 写完整 frame。
            panel.clearBubbleSize()
            bubbleFollow = nil
            return
        }
        if bubbleFollow?.id != head.id {
            // 新队首顶上：沿用 v0.4 跟随，但重置平滑历史，避免从上一个气泡位置闪跳。
            // v0.6.1：确保面板已切到气泡尺寸（applyReminder 已切过则此处为幂等空操作）。
            panel.ensureBubbleSize()
            bubbleFollow = BubbleFollowState(
                id: head.id,
                anchor: bubbleAnchors[head.id] ?? .mouse,
                lastTarget: .zero,
                lastApplyAt: now,
                isFirstFrame: true,
                caretMissSince: nil
            )
        }
        guard var follow = bubbleFollow else { return }
        guard BubbleFollow.shouldAdvance(now: now, lastApplyAt: follow.lastApplyAt) else { return }
        let dt = max(0, min(0.1, now - follow.lastApplyAt))

        var target = bubbleTarget(for: follow.anchor, now: now)
        if follow.anchor == .caret {
            if target == nil {
                if let missed = follow.caretMissSince, now - missed > 0.5 {
                    // 连续 >0.5s 取不到光标：降级鼠标跟随，不闪跳。
                    follow.anchor = .mouse
                    bubbleAnchors[head.id] = .mouse
                    follow.isFirstFrame = true
                    follow.caretMissSince = nil
                    view.setBubbleAnchor(TrailGeometry.mouseBubbleAnchor)
                    target = bubbleTarget(for: follow.anchor, now: now)
                } else if follow.caretMissSince == nil {
                    follow.caretMissSince = now
                }
            } else {
                follow.caretMissSince = nil
            }
        }

        if let resolved = target {
            if follow.isFirstFrame {
                panel.place(at: resolved)
                follow.lastTarget = resolved
                follow.isFirstFrame = false
            } else if BubbleFollow.shouldMove(from: follow.lastTarget, toward: resolved) {
                let next = BubbleFollow.smoothed(from: follow.lastTarget, toward: resolved, dt: dt)
                panel.place(at: next)
                follow.lastTarget = next
            }
        }
        follow.lastApplyAt = now
        bubbleFollow = follow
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
        // 先推进队列（到期/移除/补齐），再让 panel 跟随新的队首。
        view.tick(now: now, idleSleepSeconds: settings.idleSleepSeconds)
        followBubble(now: now)
        // 轨迹 2s 生命周期独立于 3s 能量衰减；过期即清轨迹层，避免斜线/残留亮段。
        if session.expire(now: now, pause: settings.trailPauseSeconds) {
            view.setTrail(start: nil, end: nil)
        }
        if view.isAnimating {
            view.needsDisplay = true
        } else {
            renderTimer?.invalidate()
            renderTimer = nil
            panel.orderOut(nil)
        }
    }
}
