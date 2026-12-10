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
        if let start = session.startPoint, let end = session.endPoint {
            let geometry = panel.place(spanningFrom: start, to: end)
            view.setTrail(start: geometry.startLocal, end: geometry.endLocal)
        }
        view.setBubbleAnchor(TrailGeometry.caretBubbleAnchor)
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
        let anchor = ReminderAnchorResolver.anchor(
            sessionActive: session.isActive(
                at: Date.timeIntervalSinceReferenceDate,
                pause: settings.trailPauseSeconds
            ),
            caretRect: caret.rect,
            mouse: NSEvent.mouseLocation
        )
        switch anchor {
        case .caret(let rect):
            diagnostics.recordReminderAnchor(.caret)
            view.setBubbleAnchor(TrailGeometry.caretBubbleAnchor)
            positionPanel(below: rect)
        case .mouse(let point):
            diagnostics.recordReminderAnchor(.mouse)
            // 无键入时不显示轨迹；mouseLocation 已是 AppKit 坐标，place(belowMouse:) 不翻转。
            view.setTrail(start: nil, end: nil)
            view.setBubbleAnchor(TrailGeometry.mouseBubbleAnchor)
            panel.place(
                belowMouse: point,
                viewportWidth: TrailGeometry.mousePanelSize.width,
                viewportHeight: TrailGeometry.mousePanelSize.height
            )
        }
        view.showReminder(
            text: task.name,
            symbol: task.symbol,
            duration: task.durationSeconds
        )
        if task.playsSound { sounds.play(.chime) }
        panel.orderFrontRegardless()
        startRenderLoop()
    }

    private func positionPanel(below rect: CGRect) {
        panel.place(
            belowCaret: rect,
            viewportWidth: panel.frame.width,
            viewportHeight: panel.frame.height
        )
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
