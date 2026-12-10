import AppKit
import AfterglowKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = AppSettings()
    private lazy var coordinator = AfterglowCoordinator(settings: settings)
    private lazy var menuBar = MenuBarController(settings: settings, coordinator: coordinator)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        menuBar.install()

        // 不在启动时调用 AXIsProcessTrustedWithOptions：会弹窗，且 ad-hoc 重签后
        // 旧 TCC 条目失效时会静默失败。统一由设置页 / 菜单栏的显式入口引导。
        coordinator.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.stop()
        settings.flush()
    }
}

let app = NSApplication.shared
MainActor.assumeIsolated {
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
