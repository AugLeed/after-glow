import AppKit
import SwiftUI

/// 菜单栏常驻入口。应用本身是 accessory（无 Dock 图标、不抢焦点）。
@MainActor
public final class MenuBarController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let settings: AppSettings
    private let coordinator: AfterglowCoordinator
    private var settingsWindowController: NSWindowController?

    public init(settings: AppSettings, coordinator: AfterglowCoordinator) {
        self.settings = settings
        self.coordinator = coordinator
        super.init()
    }

    public func install() {
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "余光 Afterglow")
            button.image?.isTemplate = true
            button.toolTip = "余光 Afterglow"
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    // MARK: - 动作

    @objc private func toggleEnabled() {
        settings.isEnabled.toggle()
    }

    @objc private func selectTheme(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let theme = ThemeID(rawValue: raw) else { return }
        settings.selectedTheme = theme
    }

    @objc private func selectSound(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let sound = SoundID(rawValue: raw) else { return }
        settings.selectedSound = sound
        coordinator.previewSound(sound)
    }

    @objc private func toggleMute() {
        settings.isMuted.toggle()
    }

    @objc private func openSettings() {
        if settingsWindowController == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 540, height: 480),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            window.title = "余光 Afterglow · 设置"
            window.center()
            window.contentViewController = NSHostingController(
                rootView: SettingsView(settings: settings, coordinator: coordinator)
            )
            settingsWindowController = NSWindowController(window: window)
        }
        settingsWindowController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindowController?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func requestPermission() {
        AfterglowCoordinator.requestAccessibilityPermission()
    }

    @objc private func requestInputMonitoring() {
        coordinator.requestInputMonitoring()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

// MARK: - NSMenuDelegate：每次打开重建，反映最新状态

extension MenuBarController: NSMenuDelegate {
    public func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: "余光 Afterglow", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(NSMenuItem.separator())

        let state = AfterglowCoordinator.isAccessibilityGranted ? "已授权" : "未授权 · 点此授权"
        menu.addItem(item("辅助功能权限：\(state)", #selector(requestPermission)))

        let inputMonitoringGranted = PermissionCoordinator.isInputMonitoringGranted
        let inputItem = item(
            inputMonitoringGranted
                ? "输入监控权限：已授权"
                : "输入监控权限：未授权 · 点此授权",
            #selector(requestInputMonitoring)
        )
        inputItem.isEnabled = !inputMonitoringGranted
        menu.addItem(inputItem)
        menu.addItem(NSMenuItem.separator())

        menu.addItem(item(settings.isEnabled ? "暂停动效" : "恢复动效", #selector(toggleEnabled)))

        let themeMenu = NSMenu()
        for theme in ThemeID.allCases {
            let menuItem = item(theme.displayName, #selector(selectTheme(_:)))
            menuItem.representedObject = theme.rawValue
            menuItem.state = settings.selectedTheme == theme ? .on : .off
            themeMenu.addItem(menuItem)
        }
        let themeItem = NSMenuItem(title: "主题", action: nil, keyEquivalent: "")
        themeItem.submenu = themeMenu
        menu.addItem(themeItem)

        let soundMenu = NSMenu()
        for sound in SoundID.allCases {
            let menuItem = item(sound.displayName, #selector(selectSound(_:)))
            menuItem.representedObject = sound.rawValue
            menuItem.state = settings.selectedSound == sound ? .on : .off
            soundMenu.addItem(menuItem)
        }
        let soundItem = NSMenuItem(title: "音效", action: nil, keyEquivalent: "")
        soundItem.submenu = soundMenu
        menu.addItem(soundItem)

        menu.addItem(item(settings.isMuted ? "取消静音" : "全局静音", #selector(toggleMute)))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(item("设置…", #selector(openSettings)))
        menu.addItem(NSMenuItem.separator())
        let quit = item("退出余光", #selector(quit))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        menuItem.target = self
        return menuItem
    }
}
