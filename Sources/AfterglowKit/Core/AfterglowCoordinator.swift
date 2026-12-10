import AppKit
import Combine
import Foundation

/// 总装：键盘 → 隐私判定 → 光标定位 → 视觉/音效 → 提醒。
/// 这是唯一持有各子系统的对象，AppDelegate 只负责菜单与设置窗口。
public final class AfterglowCoordinator {
    private let settings: AppSettings
    private let keyboard = KeyboardMonitor()
    private let caretLocator = CaretLocator()
    private let privacy = PrivacyGuard()
    private let keystrokes = KeystrokeStore()
    private let sounds = SoundEngine()
    private let panel = OverlayPanel()
    private let view: AfterglowView
    private var reminderManager: ReminderManager!
    private var renderTimer: Timer?
    private var cancellables: Set<AnyCancellable> = []
    private var started = false
    private var lastCaretSecure = false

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
    }

    deinit {
        stop()
    }

    public var todayKeystrokes: Int { keystrokes.todayCount() }

    public func previewSound(_ sound: SoundID) {
        sounds.play(sound)
    }

    public static var isAccessibilityGranted: Bool { PrivacyGuard.isAccessibilityGranted }

    @discardableResult
    public static func requestAccessibilityPermission() -> Bool {
        PrivacyGuard.requestAccessibilityPermission(prompt: true)
    }

    public func start() {
        guard !started else { return }
        started = true
        _ = keyboard.start()
        reminderManager.start()
    }

    public func stop() {
        keyboard.stop()
        reminderManager.stop()
        renderTimer?.invalidate()
        renderTimer = nil
        panel.orderOut(nil)
        started = false
    }

    // MARK: - 敲击处理

    private func handleKey() {
        guard settings.isEnabled, PrivacyGuard.isAccessibilityGranted else { return }

        // 本地计数：只加一，不记录键位/时间/内容。
        keystrokes.record()

        let caret = caretLocator.currentCaret()
        lastCaretSecure = caret.isSecure
        let status = privacy.status(
            secureInput: caret.isSecure,
            idleThreshold: settings.reminderIdleThresholdSeconds
        )
        guard !status.shouldHide, let rect = caret.rect else {
            panel.orderOut(nil)
            return
        }

        positionPanel(below: rect)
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
        let caret = caretLocator.currentCaret()
        let status = privacy.status(
            secureInput: caret.isSecure,
            idleThreshold: settings.reminderIdleThresholdSeconds
        )
        guard !status.shouldSuppressReminder(
            idleThreshold: settings.reminderIdleThresholdSeconds
        ) else { return }

        if let rect = caret.rect { positionPanel(below: rect) }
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
            self?.renderTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        renderTimer = timer
    }

    private func renderTick() {
        let now = Date.timeIntervalSinceReferenceDate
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
