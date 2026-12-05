import AppKit
import Foundation
import Observation
import ServiceManagement
import TonalDSP

struct DeviceProfile: Codable, Equatable {
    var eq: EQState = .flat
    var presetID: String? = "flat"
    /// nil = automatic (on for XM4 / AirPods, off otherwise)
    var enabled: Bool?
}

struct PersistedState: Codable, Equatable {
    var enabled = true
    var alwaysShowIcon = false
    var fineTuneExpanded = false
    var onboarded = false
    var customPresets: [Preset] = []
    var profiles: [String: DeviceProfile] = [:]
}

@MainActor
@Observable
final class AppModel {
    enum Status: Equatable {
        case needsPermission, permissionDenied
        case off
        case noDevice
        case unsupportedDevice
        case call(app: String)
        case starting
        case active(app: String?)
        case ready
        case error(String)
    }

    // MARK: Live system state
    private(set) var device: OutputDevice?
    private(set) var activity = AudioActivity()
    private(set) var permission: AudioPermission.Status = AudioPermission.status
    private(set) var runningUID: String?
    private(set) var engineError: String?
    private(set) var sampleRate: Double = 48000
    private(set) var lastPlaybackEnded: Date?
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    var panelVisible = false { didSet { if panelVisible { refreshPermission() }; updateIcon() } }

    // MARK: Persisted
    private(set) var state: PersistedState {
        didSet { if state != oldValue { scheduleSave() } }
    }

    // MARK: Collaborators
    let engine = TapEngine()
    let analyzer: SpectrumAnalyzer
    private let monitor = AudioSystemMonitor()
    @ObservationIgnored var onIconVisibilityChange: ((Bool) -> Void)?
    @ObservationIgnored var onHUD: ((String, String) -> Void)?
    @ObservationIgnored private var lingerTimer: Timer?
    @ObservationIgnored private var saveWork: DispatchWorkItem?
    @ObservationIgnored private var permissionTimer: Timer?

    /// Keep the engine alive briefly between tracks; keep the icon around longer.
    private let engineLinger: TimeInterval = 20
    private let iconLinger: TimeInterval = 120
    private static let defaultsKey = "tonal.state.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) {
            state = decoded
        } else {
            state = PersistedState()
        }
        analyzer = SpectrumAnalyzer(engine: engine.dsp)

        engine.onStateChange = { [weak self] uid, error, rate in
            guard let self, !self.frozen else { return }
            self.runningUID = uid
            self.engineError = error
            if uid != nil { self.sampleRate = rate; self.lastAudible = Date() }
            self.updateLevelSampler()
            if let error { NSLog("Tonal: engine error: \(error)") }
            NSLog("Tonal: engine \(uid != nil ? "running on \(uid!) @ \(Int(rate)) Hz" : "stopped")")
            self.pushDSP()
            self.scheduleStatusWrite()
        }
        monitor.onChange = { [weak self] device, activity in
            self?.apply(device: device, activity: activity)
        }
        pushDSP()
        monitor.start()
    }

    func shutdown() {
        saveNow()
        engine.stopSync()
    }

    // MARK: - Derived

    private var profileKey: String { device?.uid ?? "default" }

    var profile: DeviceProfile {
        get { state.profiles[profileKey] ?? DeviceProfile() }
        set { state.profiles[profileKey] = newValue; pushDSP() }
    }

    var eq: EQState {
        get { profile.eq }
        set {
            var p = profile
            p.eq = clamp(newValue)
            profile = p
        }
    }

    var enabled: Bool {
        get { state.enabled }
        set { state.enabled = newValue; reconcile() }
    }

    var alwaysShowIcon: Bool {
        get { state.alwaysShowIcon }
        set { state.alwaysShowIcon = newValue; updateIcon() }
    }

    var fineTuneExpanded: Bool {
        get { state.fineTuneExpanded }
        set { state.fineTuneExpanded = newValue }
    }

    var onboarded: Bool { state.onboarded }

    var deviceEnabled: Bool {
        guard let device else { return false }
        return profile.enabled ?? device.isDefaultEQDevice
    }

    func setDeviceEnabled(_ on: Bool) {
        var p = profile
        p.enabled = on
        profile = p
        reconcile()
    }

    var allPresets: [Preset] { Preset.builtIns + state.customPresets }

    var selectedPreset: Preset? {
        guard let id = profile.presetID else { return nil }
        return allPresets.first { $0.id == id }
    }

    /// The selected preset no longer matches the sliders.
    var isEdited: Bool {
        guard let selected = selectedPreset else { return !eq.isFlat }
        return selected.eq != eq
    }

    var isProcessing: Bool { runningUID != nil && runningUID == device?.uid }

    /// Set when the permission API could not settle the question; creating the tap
    /// will then show the system prompt itself.
    @ObservationIgnored private var permissionAssumed = false

    private var permissionOK: Bool {
        permission == .granted || !AudioPermission.canQuery || permissionAssumed
    }

    private func recentlyPlaying(within linger: TimeInterval) -> Bool {
        if activity.isPlaying { return true }
        guard let ended = lastPlaybackEnded else { return false }
        return Date().timeIntervalSince(ended) < linger
    }

    var callApp: String? {
        activity.inputProcesses.first.map { AppNames.displayName(for: $0) }
    }

    var playingApp: String? {
        activity.outputProcesses.first.map { AppNames.displayName(for: $0) }
    }

    var status: Status {
        if AudioPermission.canQuery && permission == .denied { return .permissionDenied }
        if AudioPermission.canQuery && permission == .unknown && !permissionAssumed { return .needsPermission }
        if !state.enabled { return .off }
        guard device != nil else { return .noDevice }
        if !deviceEnabled { return .unsupportedDevice }
        if let callApp { return .call(app: callApp) }
        if let engineError, runningUID == nil { return .error(engineError) }
        if isProcessing { return activity.isPlaying ? .active(app: playingApp) : .active(app: nil) }
        if recentlyPlaying(within: engineLinger) { return .starting }
        return .ready
    }

    // MARK: - System events

    /// Used by `--snapshot` to render specific states.
    @ObservationIgnored private var frozen = false
    func debugInject(device: OutputDevice?, activity: AudioActivity, processing: Bool) {
        frozen = true
        self.device = device
        self.activity = activity
        permission = .granted
        runningUID = processing ? device?.uid : nil
        engineError = nil
    }

    private func apply(device newDevice: OutputDevice?, activity newActivity: AudioActivity) {
        guard !frozen else { return }
        if activity.isPlaying && !newActivity.isPlaying { lastPlaybackEnded = Date() }
        if newActivity.isPlaying { lastPlaybackEnded = nil }
        let deviceChanged = newDevice?.uid != device?.uid || newDevice?.sampleRate != device?.sampleRate
        if device != newDevice { device = newDevice }
        if activity != newActivity { activity = newActivity }
        if newActivity.isPlaying, permission != .granted { refreshPermission() }
        if deviceChanged {
            // The device we were rendering to is gone or changed format: rebuild without a fade.
            engine.setTarget(deviceUID: nil, fade: false)
            pushDSP()
        }
        reconcile()
        scheduleLingerCheck()
    }

    // MARK: - Signal level (is anything actually audible?)

    @ObservationIgnored private var lastAudible: Date?
    @ObservationIgnored private var lastPeak: Float = 0
    @ObservationIgnored private var levelTimer: Timer?
    @ObservationIgnored private var wasAudible = true

    private func updateLevelSampler() {
        if runningUID != nil {
            guard levelTimer == nil else { return }
            levelTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.sampleLevel() }
            }
        } else {
            levelTimer?.invalidate()
            levelTimer = nil
            lastAudible = nil
        }
    }

    private func sampleLevel() {
        lastPeak = tonal_engine_take_input_peak(engine.dsp)
        if lastPeak > 0.0003 { lastAudible = Date() } // about -70 dBFS
        let audible = iconVisibleForListening
        if audible != wasAudible {
            wasAudible = audible
            updateIcon()
        }
    }

    private func scheduleLingerCheck() {
        lingerTimer?.invalidate()
        guard let ended = lastPlaybackEnded else { return }
        let remaining = [engineLinger, iconLinger]
            .map { $0 - Date().timeIntervalSince(ended) }
            .filter { $0 > 0 }
            .min()
        guard let remaining else { return }
        lingerTimer = Timer.scheduledTimer(withTimeInterval: remaining + 0.1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcile()
                self?.scheduleLingerCheck()
            }
        }
    }

    func reconcile() {
        defer { scheduleStatusWrite() }
        let shouldRun = state.enabled
            && permissionOK
            && device != nil
            && deviceEnabled
            && !activity.isInCall
            && recentlyPlaying(within: engineLinger)
        engine.setTarget(deviceUID: shouldRun ? device?.uid : nil)
        updateIcon()
    }

    var iconShouldBeVisible: Bool {
        state.alwaysShowIcon || panelVisible || iconVisibleForListening || needsSetup
    }

    /// Keep the icon reachable until audio access is sorted out.
    var needsSetup: Bool {
        switch status {
        case .needsPermission, .permissionDenied: return true
        default: return false
        }
    }

    /// The icon would be visible right now even with the panel closed.
    var iconVisibleForListening: Bool {
        guard device != nil, deviceEnabled, !activity.isInCall else { return false }
        guard recentlyPlaying(within: iconLinger) else { return false }
        // Browsers keep their audio stream open long after you pause, so while we can
        // hear the signal, use the actual level instead.
        if isProcessing, let lastAudible {
            return Date().timeIntervalSince(lastAudible) < iconLinger
        }
        return true
    }

    private func updateIcon() {
        onIconVisibilityChange?(iconShouldBeVisible)
    }

    // MARK: - Permission

    func refreshPermission() {
        let new = AudioPermission.status
        if new != permission {
            NSLog("Tonal: permission \(permission) -> \(new) (preflight raw \(AudioPermission.rawPreflight.map(String.init) ?? "n/a"))")
            permission = new
            reconcile()
            updateIcon()
            HubStatus.report()
        }
        permissionTimer?.invalidate()
        // While waiting for the user to flip the switch in System Settings, re-check gently.
        if new != .granted && panelVisible && AudioPermission.canQuery {
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshPermission() }
            }
        }
    }

    func requestPermission() {
        state.onboarded = true
        if permission == .denied {
            AudioPermission.openSystemSettings()
            refreshPermission()
            return
        }
        AudioPermission.requestAccess { [weak self] granted in
            guard let self else { return }
            NSLog("Tonal: permission request returned \(granted), preflight raw \(AudioPermission.rawPreflight.map(String.init) ?? "n/a")")
            self.refreshPermission()
            if self.permission == .unknown {
                self.permissionAssumed = true
                self.reconcile()
            }
            self.monitor.refreshNow()
        }
    }

    func markOnboarded() { state.onboarded = true }

    // MARK: - EQ actions

    func select(_ preset: Preset) {
        var p = profile
        p.eq = preset.eq
        p.presetID = preset.id
        profile = p
    }

    func resetBands() {
        var e = eq
        e.bands = Array(repeating: 0, count: 10)
        eq = e
    }

    func revertToPreset() {
        if let selectedPreset { select(selectedPreset) }
    }

    @discardableResult
    func saveNewPreset(named name: String) -> Preset {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let preset = Preset(id: UUID().uuidString, name: trimmed.isEmpty ? "My Sound" : trimmed, eq: eq)
        state.customPresets.append(preset)
        var p = profile
        p.presetID = preset.id
        profile = p
        return preset
    }

    func updateSelectedPreset() {
        guard let selected = selectedPreset, !selected.builtIn,
              let index = state.customPresets.firstIndex(where: { $0.id == selected.id }) else { return }
        state.customPresets[index].eq = eq
    }

    func rename(_ preset: Preset, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = state.customPresets.firstIndex(where: { $0.id == preset.id }) else { return }
        state.customPresets[index].name = trimmed
    }

    func delete(_ preset: Preset) {
        state.customPresets.removeAll { $0.id == preset.id }
        for (key, var p) in state.profiles where p.presetID == preset.id {
            p.presetID = nil
            state.profiles[key] = p
        }
    }

    func suggestedPresetName() -> String {
        let base = "My Sound"
        let names = Set(state.customPresets.map(\.name))
        if !names.contains(base) { return base }
        var i = 2
        while names.contains("\(base) \(i)") { i += 1 }
        return "\(base) \(i)"
    }

    // MARK: - Shortcuts

    func toggleEnabled() {
        enabled.toggle()
        onHUD?(enabled ? "slider.vertical.3" : "speaker.slash", enabled ? "EQ On" : "EQ Off")
    }

    func nudgeBass(by delta: Double) {
        var e = eq
        e.bass = min(max(e.bass + delta, EQState.range.lowerBound), EQState.range.upperBound)
        eq = e
        onHUD?("speaker.wave.2", "Bass " + Format.dB(e.bass))
    }

    func nextPreset() {
        let presets = allPresets
        let index = presets.firstIndex { $0.id == profile.presetID } ?? -1
        let next = presets[(index + 1) % presets.count]
        select(next)
        onHUD?("slider.vertical.3", next.name)
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Tonal: launch at login change failed: \(error)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: - DSP

    private func clamp(_ e: EQState) -> EQState {
        let r = EQState.range
        return EQState(bands: e.bands.map { min(max($0, r.lowerBound), r.upperBound) },
                       bass: min(max(e.bass, r.lowerBound), r.upperBound),
                       treble: min(max(e.treble, r.lowerBound), r.upperBound))
    }

    private func pushDSP() {
        let rate = runningUID != nil ? sampleRate : (device?.sampleRate ?? 48000)
        let config = DSPConfiguration(eq: eq, sampleRate: rate)
        config.biquads.withUnsafeBufferPointer { buffer in
            tonal_engine_set_filters(engine.dsp, buffer.baseAddress, config.preampDB)
        }
    }

    // MARK: - Live status (read by `Tonal --diagnose`)

    @ObservationIgnored private var statusWork: DispatchWorkItem?
    @ObservationIgnored private var statusTimer: Timer?

    static var statusFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tonal", isDirectory: true)
        return dir.appendingPathComponent("status.json")
    }

    private func scheduleStatusWrite() {
        statusWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.writeStatus() } }
        statusWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        // While processing, refresh every 2 s so diagnostics can see audio flowing.
        if runningUID != nil, statusTimer == nil {
            statusTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.writeStatus() }
            }
        } else if runningUID == nil {
            statusTimer?.invalidate()
            statusTimer = nil
        }
    }

    private func writeStatus() {
        guard !frozen else { return }
        let peak = lastPeak
        let limiter = tonal_engine_take_limiter_min_gain(engine.dsp)
        let info: [String: Any] = [
            "time": ISO8601DateFormatter().string(from: Date()),
            "pid": Int(getpid()),
            "status": "\(status)",
            "enabled": state.enabled,
            "permission": "\(permission)",
            "permissionPreflightRaw": AudioPermission.rawPreflight ?? -1,
            "permissionAssumed": permissionAssumed,
            "device": device?.name ?? "none",
            "deviceUID": device?.uid ?? "",
            "deviceEnabled": deviceEnabled,
            "playing": activity.outputProcesses.map { AppNames.displayName(for: $0) },
            "usingMic": activity.inputProcesses.map { AppNames.displayName(for: $0) },
            "engineRunningOn": runningUID ?? "",
            "engineError": engineError ?? "",
            "sampleRate": sampleRate,
            "ioCycles": Int(tonal_engine_cycles(engine.dsp)),
            "inputPeakDBFS": peak > 0 ? Double(20 * log10(peak)) : -200,
            "limiterMinGain": Double(limiter),
            "mix": Double(tonal_engine_current_mix(engine.dsp)),
            "preset": selectedPreset?.name ?? "custom",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: Self.statusFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.statusFileURL, options: .atomic)
    }

    // MARK: - Persistence

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.saveNow() } }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func saveNow() {
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

enum Format {
    static func dB(_ value: Double) -> String {
        if abs(value) < 0.05 { return "0 dB" }
        let s = abs(value.rounded() - value) < 0.05 ? String(format: "%.0f", abs(value)) : String(format: "%.1f", abs(value))
        return (value > 0 ? "+" : "−") + s + " dB"
    }
}
