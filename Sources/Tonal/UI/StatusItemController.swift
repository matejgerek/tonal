import AppKit
import SwiftUI

/// Borderless glass panel that hangs below the menu bar icon.
final class FloatingPanel: NSPanel {
    var onEscape: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 344, height: 400),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

@MainActor
final class StatusItemController: NSObject {
    private let model: AppModel
    private let statusItem: NSStatusItem
    private let panel = FloatingPanel()
    private var hosting: NSHostingView<PanelView>!
    private var clickMonitor: Any?
    private var activationObserver: Any?
    private var contentSize = CGSize(width: 344, height: 400)
    private var iconObservation: Any?
    private var glass: NSGlassEffectView!

    init(model: AppModel) {
        self.model = model
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        statusItem.autosaveName = "TonalStatusItem"
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePanel)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Tonal EQ"
        }
        statusItem.isVisible = model.iconShouldBeVisible

        let glass = NSGlassEffectView()
        glass.cornerRadius = 22
        hosting = NSHostingView(rootView: PanelView(model: model) { [weak self] size in
            self?.contentSizeChanged(size)
        })
        // The hosting view must always be exactly the panel's size: if it is taller,
        // SwiftUI centres the content and the top and bottom get clipped.
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.autoresizingMask = [.width, .height]
        let container = NSView(frame: NSRect(origin: .zero, size: contentSize))
        glass.frame = container.bounds
        glass.autoresizingMask = [.width, .height]
        glass.contentView = hosting
        hosting.frame = glass.bounds
        container.addSubview(glass)
        // Clip everything to the glass shape so no rectangular window edge shows at the corners.
        container.wantsLayer = true
        container.layer?.cornerRadius = glass.cornerRadius
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        self.glass = glass
        panel.contentView = container
        panel.onEscape = { [weak self] in self?.hidePanel() }

        model.onIconVisibilityChange = { [weak self] visible in
            guard let self else { return }
            if self.statusItem.isVisible != visible { self.statusItem.isVisible = visible }
            self.updateIcon()
        }
        trackIcon()
    }

    // MARK: Icon

    /// Re-renders the icon whenever the processing state changes.
    private func trackIcon() {
        withObservationTracking {
            _ = model.isProcessing
            _ = model.enabled
            _ = model.status
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.updateIcon()
                self?.trackIcon()
            }
        }
        updateIcon()
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        let symbol: String
        switch model.status {
        case .call: symbol = "phone.badge.waveform"
        case .off: symbol = "slider.vertical.3"
        default: symbol = "slider.vertical.3"
        }
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Tonal EQ")?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        button.image = image
        button.appearsDisabled = !model.isProcessing
    }

    // MARK: Panel

    var isPanelVisible: Bool { panel.isVisible }

    /// Source of truth for open/closed (the fade-out keeps the window on screen briefly).
    private var isShown = false
    private var applyScheduled = false

    @objc func togglePanel() {
        isShown ? hidePanel() : showPanel()
    }

    func showPanel() {
        isShown = true
        model.panelVisible = true // also forces the status item visible
        // Wait one runloop so a just-inserted status item has a frame.
        DispatchQueue.main.async { [self] in
            guard isShown else { return }
            positionPanel()
            if !panel.isVisible { panel.alphaValue = 0 }
            panel.makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                panel.animator().alphaValue = 1
            }
            statusItem.button?.highlight(true)
            installMonitors()
            verifyGeometrySoon()
        }
    }

    func hidePanel() {
        guard isShown else { return }
        isShown = false
        model.markOnboarded()
        removeMonitors()
        statusItem.button?.highlight(false)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isShown else { return } // reopened during the fade
                self.panel.orderOut(nil)
                self.model.panelVisible = false
            }
        })
    }

    private func contentSizeChanged(_ size: CGSize) {
        if ProcessInfo.processInfo.environment["TONAL_TRACE"] != nil { print("  report", size, "shown", isShown) }
        guard size.height > 10 else { return }
        contentSize = size
        // Never resize the window from inside SwiftUI's layout pass; AppKit may
        // override it. Apply on the next runloop turn instead.
        guard !applyScheduled else { return }
        applyScheduled = true
        DispatchQueue.main.async { [self] in
            applyScheduled = false
            positionPanel()
            verifyGeometrySoon()
        }
    }

    /// If anything (AppKit, an animation) left the window out of sync with the content, fix it.
    private func verifyGeometrySoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self] in
            let want = NSSize(width: ceil(contentSize.width), height: ceil(contentSize.height))
            if panel.frame.size != want || hosting.frame.size != want || glass.frame.size != want {
                NSLog("Tonal: panel geometry drifted (panel \(panel.frame), hosting \(hosting.frame), want \(want)); fixing")
                positionPanel()
            }
            panel.invalidateShadow()
        }
    }

    /// Places the panel just below the menu bar, under the icon, with its top edge fixed
    /// so it grows and shrinks downward.
    private func positionPanel() {
        let size = NSSize(width: ceil(contentSize.width), height: ceil(contentSize.height))
        let buttonWindow = statusItem.isVisible ? statusItem.button?.window : nil
        let screen = buttonWindow?.screen ?? NSScreen.main ?? NSScreen.screens[0]
        let full = screen.frame, visible = screen.visibleFrame
        let menuBarBottom = min(visible.maxY, full.maxY - NSStatusBar.system.thickness)
        let top = menuBarBottom - 6
        var midX = visible.maxX - size.width / 2 - 12
        if let buttonWindow, buttonWindow.frame.width > 0, full.contains(NSPoint(x: buttonWindow.frame.midX, y: full.midY)) {
            midX = buttonWindow.frame.midX
        }
        let x = min(max(midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
        let frame = NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
        if panel.frame != frame {
            panel.setFrame(frame, display: true, animate: false)
        }
        // Belt and braces: keep the view tree exactly the panel size.
        let bounds = NSRect(origin: .zero, size: size)
        if glass.frame != bounds { glass.frame = bounds }
        if hosting.frame != bounds { hosting.frame = bounds }
    }

    func debugGeometry() -> String {
        "panel=\(panel.frame) glass=\(glass.frame) hosting=\(hosting.frame) fitting=\(hosting.fittingSize) reported=\(contentSize) screenVisible=\(panel.screen?.visibleFrame ?? .zero)"
    }

    func debugSnapshot(to path: String) {
        guard let view = panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    private func installMonitors() {
        removeMonitors()
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Clicks on our own menu bar icon are handled by togglePanel; closing here
                // too would close on mouse-down and reopen on mouse-up.
                if self.isPointOnStatusItem(NSEvent.mouseLocation) { return }
                self.hidePanel()
            }
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.hidePanel() }
        }
    }

    private func isPointOnStatusItem(_ point: NSPoint) -> Bool {
        guard let window = statusItem.button?.window, statusItem.isVisible else { return false }
        return window.frame.insetBy(dx: -2, dy: -2).contains(point)
    }

    private func removeMonitors() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        clickMonitor = nil
        activationObserver = nil
    }
}
