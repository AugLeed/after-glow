import AppKit
import AfterglowKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = AppSettings()
    private lazy var coordinator = AfterglowCoordinator(settings: settings)
    private lazy var menuBar = MenuBarController(settings: settings, coordinator: coordinator)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        menuBar.install()

        if !AfterglowCoordinator.isAccessibilityGranted {
            AfterglowCoordinator.requestAccessibilityPermission()
        }
        coordinator.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.stop()
        settings.flush()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
