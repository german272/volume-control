import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: MixerModel!
    private var panel: PanelController!
    private var settings: SettingsWindowController!
    private var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        model = MixerModel()
        if CommandLine.arguments.contains("--snapshot") {
            DebugSnapshot.run(model: model)
            return
        }
        LoginItem.enableOnce()
        panel = PanelController(model: model)
        settings = SettingsWindowController(model: model)
        panel.onOpenSettings = { [weak self] in self?.settings.show() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: "Микшер громкости")
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        HotKeyManager.shared.onTrigger = { [weak self] in self?.panel.toggle(anchor: .screenCenter) }
        let firstLaunch = !UserDefaults.standard.bool(forKey: "didLaunchBefore")
        UserDefaults.standard.set(true, forKey: "didLaunchBefore")
        HotKeyManager.shared.start(promptForAccessibility: firstLaunch)
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Opening the app again from Finder/Spotlight shows the mixer.
        panel.show(anchor: .screenCenter)
        return false
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: "Открыть микшер", action: #selector(openPanel), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Настройки…", action: #selector(openSettings), keyEquivalent: ",").target = self
            menu.addItem(.separator())
            menu.addItem(withTitle: "Выйти", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            statusItem.menu = menu
            sender.performClick(nil)
            statusItem.menu = nil
            return
        }
        guard let window = sender.window else { return }
        let rect = window.convertToScreen(sender.convert(sender.bounds, to: nil))
        panel.toggle(anchor: .statusItem(rect))
    }

    @objc private func openPanel() {
        guard let button = statusItem.button, let window = button.window else { return }
        panel.show(anchor: .statusItem(window.convertToScreen(button.convert(button.bounds, to: nil))))
    }

    @objc private func openSettings() { settings.show() }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
