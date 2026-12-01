import AppKit
import CoreAudio
import SwiftUI

/// `Tonal --snapshot <dir>` renders the panel in a few states to PNGs (for design review).
@MainActor
enum Snapshot {
    static func run(directory: String) -> Int32 {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let model = AppModel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))

        render(model, to: "\(directory)/real-light.png", dark: false)

        let xm4 = OutputDevice(id: 999, uid: "snapshot-xm4", name: "WH-1000XM4",
                               transport: kAudioDeviceTransportTypeBluetooth, sampleRate: 48000)
        var playing = AudioActivity()
        playing.outputProcesses = [AudioProcessInfo(pid: -1, bundleID: "com.google.Chrome", input: false, output: true)]
        model.debugInject(device: xm4, activity: playing, processing: true)
        model.select(Preset.builtIns[1])
        var eq = model.eq
        eq.bass = 5
        model.eq = eq
        model.fineTuneExpanded = false
        render(model, to: "\(directory)/active-dark.png", dark: true)
        render(model, to: "\(directory)/active-light.png", dark: false)
        model.fineTuneExpanded = true
        model.select(Preset.builtIns[2])
        render(model, to: "\(directory)/finetune-dark.png", dark: true)

        var call = playing
        call.inputProcesses = [AudioProcessInfo(pid: -1, bundleID: "us.zoom.xos", input: true, output: true)]
        model.debugInject(device: xm4, activity: call, processing: false)
        model.fineTuneExpanded = false
        render(model, to: "\(directory)/call-light.png", dark: false)

        let hud = NSHostingView(rootView: HUDView(symbol: "speaker.wave.2", text: "Bass +5 dB"))
        save(view: hud, size: hud.fittingSize, to: "\(directory)/hud.png", dark: true, radius: 24)
        model.fineTuneExpanded = false
        model.shutdown()
        return 0
    }

    private static func render(_ model: AppModel, to path: String, dark: Bool) {
        let host = NSHostingView(rootView: PanelView(model: model))
        RunLoop.main.run(until: Date().addingTimeInterval(0.6)) // let animations settle
        let size = host.fittingSize
        save(view: host, size: size, to: path, dark: dark, radius: 22)
    }

    private static func save(view: NSView, size: CGSize, to path: String, dark: Bool, radius: CGFloat) {
        let pad: CGFloat = 24
        let frame = NSRect(x: 0, y: 0, width: size.width + pad * 2, height: size.height + pad * 2)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let backdrop = NSView(frame: frame)
        backdrop.wantsLayer = true
        backdrop.layer?.backgroundColor = (dark ? NSColor(calibratedRed: 0.12, green: 0.14, blue: 0.2, alpha: 1)
                                                : NSColor(calibratedRed: 0.78, green: 0.84, blue: 0.93, alpha: 1)).cgColor
        let card = NSView(frame: NSRect(x: pad, y: pad, width: size.width, height: size.height))
        card.wantsLayer = true
        card.layer?.cornerRadius = radius
        card.layer?.backgroundColor = (dark ? NSColor(white: 0.17, alpha: 0.96) : NSColor(white: 0.97, alpha: 0.96)).cgColor
        view.frame = card.bounds
        card.addSubview(view)
        backdrop.addSubview(card)
        window.contentView = backdrop
        window.orderBack(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        backdrop.layoutSubtreeIfNeeded()
        guard let rep = backdrop.bitmapImageRepForCachingDisplay(in: backdrop.bounds) else { return }
        backdrop.cacheDisplay(in: backdrop.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        window.orderOut(nil)
    }
}

/// `Tonal --render-icon <dir.iconset>`: draws the app icon at every size iconutil needs.
@MainActor
enum IconRenderer {
    static func run(directory: String) -> Int32 {
        _ = NSApplication.shared
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for base in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let px = base * scale
                let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
                guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                draw(size: CGFloat(px))
                NSGraphicsContext.restoreGraphicsState()
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(directory)/\(name)"))
            }
        }
        return 0
    }

    private static func draw(size s: CGFloat) {
        // macOS icon grid: ~10% margin, continuous-corner squircle.
        let inset = s * 0.09
        let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
        let shape = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
        NSGraphicsContext.current?.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
        shadow.shadowOffset = NSSize(width: 0, height: -s * 0.012)
        shadow.shadowBlurRadius = s * 0.025
        shadow.set()
        NSGradient(colors: [NSColor(calibratedRed: 0.36, green: 0.45, blue: 1.0, alpha: 1),
                            NSColor(calibratedRed: 0.55, green: 0.25, blue: 0.95, alpha: 1)])?
            .draw(in: shape, angle: -65)
        NSGraphicsContext.current?.restoreGraphicsState()

        // Three EQ faders.
        let levels: [CGFloat] = [0.68, 0.36, 0.55]
        let trackW = rect.width * 0.075
        let knobD = rect.width * 0.17
        let top = rect.minY + rect.height * 0.80, bottom = rect.minY + rect.height * 0.20
        for (i, level) in levels.enumerated() {
            let x = rect.minX + rect.width * (0.27 + 0.23 * CGFloat(i))
            let track = NSBezierPath(roundedRect: NSRect(x: x - trackW / 2, y: bottom, width: trackW, height: top - bottom),
                                     xRadius: trackW / 2, yRadius: trackW / 2)
            NSColor.white.withAlphaComponent(0.32).setFill()
            track.fill()
            let y = bottom + (top - bottom) * level
            let fill = NSBezierPath(roundedRect: NSRect(x: x - trackW / 2, y: bottom, width: trackW, height: y - bottom),
                                    xRadius: trackW / 2, yRadius: trackW / 2)
            NSColor.white.withAlphaComponent(0.9).setFill()
            fill.fill()
            NSGraphicsContext.current?.saveGraphicsState()
            let ks = NSShadow()
            ks.shadowColor = NSColor.black.withAlphaComponent(0.25)
            ks.shadowOffset = NSSize(width: 0, height: -knobD * 0.06)
            ks.shadowBlurRadius = knobD * 0.15
            ks.set()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: x - knobD / 2, y: y - knobD / 2, width: knobD, height: knobD)).fill()
            NSGraphicsContext.current?.restoreGraphicsState()
        }
    }
}

/// `Tonal --panel-test <dir>`: opens the real panel, toggles Fine-tune and logs geometry.
@MainActor
enum PanelTest {
    static func run(directory: String) -> Int32 {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let model = AppModel()
        let controller = StatusItemController(model: model)
        func step(_ name: String) {
            RunLoop.main.run(until: Date().addingTimeInterval(1.0))
            print(name, controller.debugGeometry())
            controller.debugSnapshot(to: "\(directory)/\(name).png")
        }
        model.fineTuneExpanded = false
        controller.showPanel()
        step("1-open")
        model.fineTuneExpanded = true
        step("2-expanded")
        model.fineTuneExpanded = false
        step("3-collapsed")
        controller.hidePanel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        controller.showPanel()
        step("4-reopened")
        model.fineTuneExpanded = true
        step("5-expanded")
        controller.hidePanel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        print("hidden", controller.debugGeometry())
        controller.togglePanel()
        step("6-reopened-expanded")
        model.fineTuneExpanded = false
        step("7-collapsed")
        controller.hidePanel()
        model.shutdown()
        return 0
    }
}
