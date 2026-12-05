import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel!
    private var statusController: StatusItemController!
    private var hud: HUDController!
    private var hotKeys: HotKeys?

    func applicationDidFinishLaunching(_ notification: Notification) {
        model = AppModel()
        statusController = StatusItemController(model: model)
        hud = HUDController()
        model.onHUD = { [weak self] symbol, text in self?.hud.show(symbol: symbol, text: text) }

        hotKeys = HotKeys { [weak self] id in
            guard let self else { return }
            switch id {
            case HotKeys.toggle.id: model.toggleEnabled()
            case HotKeys.panel.id: statusController.togglePanel()
            case HotKeys.bassUp.id: model.nudgeBass(by: 1)
            case HotKeys.bassDown.id: model.nudgeBass(by: -1)
            case HotKeys.nextPreset.id: model.nextPreset()
            default: break
            }
        }

        HubStatus.start()

        // First launch: show where Tonal lives and ask for audio access.
        if !model.onboarded || CommandLine.arguments.contains("--show") {
            statusController.showPanel()
        }
    }

    /// Launching Tonal again (Spotlight, Finder) opens the panel even when the icon is hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusController.showPanel()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
    }
}

if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    let dir = CommandLine.arguments[i + 1]
    exit(MainActor.assumeIsolated { Snapshot.run(directory: dir) })
}
if let i = CommandLine.arguments.firstIndex(of: "--render-icon"), i + 1 < CommandLine.arguments.count {
    let dir = CommandLine.arguments[i + 1]
    exit(MainActor.assumeIsolated { IconRenderer.run(directory: dir) })
}
if let i = CommandLine.arguments.firstIndex(of: "--panel-test"), i + 1 < CommandLine.arguments.count {
    let dir = CommandLine.arguments[i + 1]
    exit(MainActor.assumeIsolated { PanelTest.run(directory: dir) })
}
if CommandLine.arguments.contains("--diagnose") {
    exit(Diagnose.run())
}
if CommandLine.arguments.contains("--selftest") {
    exit(SelfTest.run())
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
