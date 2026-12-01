import AppKit
import SwiftUI

/// Small glass bezel confirming a keyboard shortcut, like the system volume HUD.
@MainActor
final class HUDController {
    private let panel: NSPanel
    private let hosting: NSHostingView<HUDView>
    private var hideWork: DispatchWorkItem?

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 220, height: 48),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        hosting = NSHostingView(rootView: HUDView(symbol: "slider.vertical.3", text: ""))
        let glass = NSGlassEffectView()
        glass.cornerRadius = 24
        glass.contentView = hosting
        panel.contentView = glass
    }

    func show(symbol: String, text: String) {
        hosting.rootView = HUDView(symbol: symbol, text: text)
        let size = hosting.fittingSize
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        let frame = NSRect(x: visible.maxX - size.width - 14, y: visible.maxY - size.height - 10,
                           width: size.width, height: size.height)
        panel.setFrame(frame, display: true)
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = 1 }

        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; self.panel.animator().alphaValue = 0 },
                                                 completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    if self?.panel.alphaValue == 0 { self?.panel.orderOut(nil) }
                }
            })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3, execute: work)
    }
}

struct HUDView: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 13, weight: .semibold))
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
        .fixedSize()
    }
}
