import SwiftUI

struct PanelView: View {
    @Bindable var model: AppModel
    var onSizeChange: (CGSize) -> Void = { _ in }

    private enum Naming: Equatable { case new, rename(Preset) }
    @State private var naming: Naming?
    @State private var nameText = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            notice
            ResponseGraph(eq: model.eq,
                          active: model.isProcessing,
                          showSpectrum: model.isProcessing && model.panelVisible,
                          analyzer: model.analyzer,
                          sampleRate: model.sampleRate)
                .frame(height: 112)
            presets
            adjust
            footer
        }
        .padding(16)
        .frame(width: 344)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { onSizeChange($0) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.smooth(duration: 0.25), value: naming)
        .animation(.smooth(duration: 0.25), value: model.status)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(model.isProcessing ? AnyShapeStyle(Color.accentColor.gradient)
                                             : AnyShapeStyle(Color.primary.opacity(0.08)))
                Image(systemName: model.device?.symbol ?? "speaker.slash")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(model.isProcessing ? Color.white : Color.secondary)
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(model.device?.name ?? "No Output")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 6, height: 6)
                    Text(statusText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .contentTransition(.opacity)
                }
            }
            Spacer(minLength: 8)
            Toggle("EQ", isOn: $model.enabled)
                .toggleStyle(.switch)
                .labelsHidden()
                .help("Turn EQ on or off (\(HotKeys.toggle.display))")
        }
    }

    private var statusText: String {
        switch model.status {
        case .active(let app): return app.map { "Playing from \($0)" } ?? "On"
        case .ready: return "Ready, starts when music plays"
        case .starting: return "Starting…"
        case .call(let app): return "Paused while \(app) uses the mic"
        case .off: return "Off"
        case .unsupportedDevice: return "Not used with this output"
        case .noDevice: return "No output device"
        case .needsPermission: return "Needs audio access"
        case .permissionDenied: return "Audio access is turned off"
        case .error: return "Couldn’t start"
        }
    }

    private var statusColor: Color {
        switch model.status {
        case .active: return .green
        case .call, .needsPermission, .permissionDenied: return .orange
        case .error: return .red
        case .starting: return .yellow
        default: return Color.secondary.opacity(0.6)
        }
    }

    // MARK: Notices

    @ViewBuilder private var notice: some View {
        switch model.status {
        case .needsPermission:
            NoticeCard(symbol: "waveform.badge.mic", tint: .accentColor,
                       title: "Allow audio access",
                       message: "Tonal needs the System Audio Recording permission to change how your music sounds. Audio is processed on your Mac and never recorded.",
                       action: "Continue") { model.requestPermission() }
        case .permissionDenied:
            NoticeCard(symbol: "lock.fill", tint: .orange,
                       title: "Audio access is off",
                       message: "Turn on Tonal under Privacy & Security › Screen & System Audio Recording › System Audio Recording Only.",
                       action: "Open System Settings") { model.requestPermission() }
        case .unsupportedDevice:
            if let device = model.device {
                NoticeCard(symbol: device.symbol, tint: .secondary,
                           title: "Off for \(device.name)",
                           message: "Tonal switches on by itself for your headphones (XM4 and AirPods).",
                           action: "Use with \(device.name)") { model.setDeviceEnabled(true) }
            }
        case .call:
            NoticeCard(symbol: "phone.fill", tint: .orange, title: "On hold during your call",
                       message: "Meeting audio stays untouched. Your EQ comes back when the call ends.",
                       action: nil, perform: {})
        case .error(let message):
            NoticeCard(symbol: "exclamationmark.triangle.fill", tint: .red, title: "Couldn’t start the EQ",
                       message: message, action: "Try Again") {
                model.enabled = false
                model.enabled = true
            }
        default:
            EmptyView()
        }
    }

    // MARK: Presets

    private var presets: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 2) {
                SectionLabel(title: "Presets")
                Spacer()
                if naming == nil {
                    if model.isEdited, model.selectedPreset != nil {
                        LinkButton(title: "Revert") {
                            withAnimation(.smooth(duration: 0.35)) { model.revertToPreset() }
                        }
                    }
                    if model.isEdited, let selected = model.selectedPreset, !selected.builtIn {
                        LinkButton(title: "Update", prominent: true) { model.updateSelectedPreset() }
                    }
                    if model.isEdited {
                        LinkButton(title: "Save as New…", prominent: true) { startNaming(.new) }
                    }
                }
            }
            .frame(height: 20)

            if let naming {
                HStack(spacing: 8) {
                    TextField(naming == .new ? "Preset name" : "New name", text: $nameText)
                        .textFieldStyle(.roundedBorder)
                        .focused($nameFocused)
                        .onSubmit(commitNaming)
                        .onExitCommand { self.naming = nil }
                    Button("Cancel") { self.naming = nil }
                        .controlSize(.small)
                    Button("Save", action: commitNaming)
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(nameText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(model.allPresets) { preset in
                    let selected = model.profile.presetID == preset.id
                    PresetChip(title: preset.name, selected: selected, edited: selected && model.isEdited) {
                        withAnimation(.smooth(duration: 0.35)) { model.select(preset) }
                    }
                    .contextMenu {
                        if !preset.builtIn {
                            Button("Rename…") { startNaming(.rename(preset)) }
                            Button("Delete", role: .destructive) { model.delete(preset) }
                        } else {
                            Text("Built-in preset")
                        }
                    }
                }
            }
        }
    }

    private func startNaming(_ mode: Naming) {
        if case .rename(let p) = mode { nameText = p.name } else { nameText = model.suggestedPresetName() }
        naming = mode
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { nameFocused = true }
    }

    private func commitNaming() {
        let text = nameText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let naming else { return }
        switch naming {
        case .new: model.saveNewPreset(named: text)
        case .rename(let preset): model.rename(preset, to: text)
        }
        self.naming = nil
    }

    // MARK: Tone

    private var tone: some View {
        VStack(spacing: 20) {
            ToneRow(title: "Bass", value: $model.eq.bass)
            ToneRow(title: "Treble", value: $model.eq.treble)
        }
    }

    // MARK: Adjust (Simple / Fine-tune)

    /// Both modes share one fixed-height area, so switching never resizes the panel.
    private static let adjustHeight: CGFloat = 104

    private var adjust: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                SectionLabel(title: "Sound")
                Spacer()
                if model.fineTuneExpanded && model.eq.bands.contains(where: { $0 != 0 }) {
                    LinkButton(title: "Reset Bands") {
                        withAnimation(.smooth(duration: 0.3)) { model.resetBands() }
                    }
                    .transition(.opacity)
                }
                Picker("Mode", selection: Binding(
                    get: { model.fineTuneExpanded },
                    set: { new in withAnimation(.easeInOut(duration: 0.18)) { model.fineTuneExpanded = new } })) {
                    Text("Simple").tag(false)
                    Text("Fine-tune").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
            .frame(height: 20)

            ZStack(alignment: .top) {
                if model.fineTuneExpanded {
                    bands.transition(.opacity)
                } else {
                    tone
                        .frame(maxHeight: .infinity) // centred in the shared area
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, minHeight: Self.adjustHeight, maxHeight: Self.adjustHeight, alignment: .top)
        }
    }

    private var bands: some View {
        HStack(spacing: 0) {
            ForEach(0..<10, id: \.self) { i in
                VStack(spacing: 5) {
                    Text(shortDB(model.eq.bands[i]))
                        .font(.system(size: 9, weight: .medium).monospacedDigit())
                        .foregroundStyle(model.eq.bands[i] == 0 ? .tertiary : .secondary)
                        .frame(height: 10)
                    CenteredSlider(value: $model.eq.bands[i], vertical: true,
                                   label: "\(EQState.bandLabels[i]) Hz")
                        .frame(height: 70)
                    Text(EQState.bandLabels[i])
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func shortDB(_ v: Double) -> String {
        if v == 0 { return "0" }
        let s = v == v.rounded() ? String(format: "%.0f", abs(v)) : String(format: "%.1f", abs(v))
        return (v > 0 ? "+" : "−") + s
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Menu {
                if let device = model.device {
                    Toggle("Use with \(device.name)", isOn: Binding(
                        get: { model.deviceEnabled }, set: { model.setDeviceEnabled($0) }))
                }
                Toggle("Always Show in Menu Bar", isOn: $model.alwaysShowIcon)
                Toggle("Open at Login", isOn: Binding(
                    get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                Divider()
                Section("Keyboard Shortcuts") {
                    ForEach(HotKeys.all, id: \.id) { s in
                        Text("\(s.title)  \(s.display)")
                    }
                }
                Divider()
                Button("Quit Tonal") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Settings")

            Spacer()
            Text(footerHint)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .contentTransition(.opacity)
        }
    }
}

extension PanelView {
    fileprivate var footerHint: String {
        if !model.alwaysShowIcon && !model.iconVisibleForListening && !model.needsSetup {
            return "Icon returns when music plays · \(HotKeys.panel.display) opens"
        }
        return "\(HotKeys.toggle.display) on/off · \(HotKeys.bassUp.display)\(HotKeys.bassDown.display.suffix(1)) bass"
    }
}

private struct ToneRow: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 44, alignment: .leading)
            CenteredSlider(value: $value, label: title)
            Text(Format.dB(value))
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(value == 0 ? .tertiary : .secondary)
                .frame(width: 50, alignment: .trailing)
                .contentTransition(.numericText(value: value))
                .onTapGesture(count: 2) { withAnimation(.smooth(duration: 0.25)) { value = 0 } }
        }
    }
}

private struct NoticeCard: View {
    let symbol: String
    let tint: Color
    let title: String
    let message: String
    let action: String?
    let perform: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 20)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let action {
                    Button(action, action: perform)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint.opacity(0.10)))
        .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
    }
}
