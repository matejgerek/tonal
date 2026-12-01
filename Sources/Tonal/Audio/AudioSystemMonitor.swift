import AppKit
import CoreAudio
import Darwin
import Foundation

struct OutputDevice: Equatable {
    var id: AudioObjectID
    var uid: String
    var name: String
    var transport: UInt32
    var sampleRate: Double

    var isBluetooth: Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// Headphones Tonal turns on for by default.
    var isDefaultEQDevice: Bool {
        let n = name.lowercased()
        return n.contains("wh-1000xm") || n.contains("wf-1000xm") || n.contains("airpods")
    }

    var symbol: String {
        let n = name.lowercased()
        if n.contains("airpods max") { return "airpodsmax" }
        if n.contains("airpods pro") { return "airpods.pro" }
        if n.contains("airpods") { return "airpods" }
        if isBluetooth || n.contains("wh-") { return "headphones" }
        if transport == kAudioDeviceTransportTypeBuiltIn { return "laptopcomputer" }
        if transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI { return "display" }
        return "hifispeaker"
    }
}

struct AudioProcessInfo: Equatable {
    var pid: pid_t
    var bundleID: String
    var input: Bool
    var output: Bool
}

struct AudioActivity: Equatable {
    var outputProcesses: [AudioProcessInfo] = []
    var inputProcesses: [AudioProcessInfo] = []
    var isPlaying: Bool { !outputProcesses.isEmpty }
    var isInCall: Bool { !inputProcesses.isEmpty }
}

/// Event-driven watcher for the default output device and which apps are
/// playing / recording. No polling: everything hangs off HAL listeners.
final class AudioSystemMonitor {
    var onChange: ((OutputDevice?, AudioActivity) -> Void)?

    private let queue = DispatchQueue(label: "tonal.monitor", qos: .userInitiated)
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private let ownPID = getpid()
    private var systemListeners: [HALListener] = []
    private var deviceListeners: [HALListener] = []
    private var processListeners: [AudioObjectID: [HALListener]] = [:]
    private var watchedDevice: AudioObjectID = 0
    private var pending = false

    /// Processes that keep the microphone open without the user being in a call.
    private let inputIgnoreList: [String] = [
        "com.apple.corespeechd", "com.apple.assistantd", "com.apple.siri", "com.apple.SiriNCService",
        "com.apple.accessibility", "com.apple.CoreSpeech", "com.apple.hearingd",
    ]

    func start() {
        queue.async { [self] in
            for selector in [kAudioHardwarePropertyDefaultOutputDevice,
                             kAudioHardwarePropertyDevices,
                             kAudioHardwarePropertyProcessObjectList] {
                if let l = HALListener(object: system, selector: selector, queue: queue, handler: { [weak self] in
                    self?.scheduleRefresh()
                }) { systemListeners.append(l) }
            }
            refresh()
        }
    }

    func refreshNow() { queue.async { self.refresh() } }

    private func scheduleRefresh() {
        guard !pending else { return }
        pending = true
        // Coalesce bursts (a call starting flips several properties at once).
        queue.asyncAfter(deadline: .now() + 0.12) { [self] in
            pending = false
            refresh()
        }
    }

    private func refresh() {
        let device = readDefaultDevice()
        watch(device: device?.id ?? 0)
        let activity = readActivity()
        DispatchQueue.main.async { self.onChange?(device, activity) }
    }

    private func readDefaultDevice() -> OutputDevice? {
        let id = HAL.defaultOutputDevice()
        guard id != kAudioObjectUnknown else { return nil }
        return OutputDevice(
            id: id,
            uid: HAL.string(id, kAudioDevicePropertyDeviceUID) ?? "\(id)",
            name: HAL.string(id, kAudioObjectPropertyName) ?? "Output",
            transport: HAL.get(id, kAudioDevicePropertyTransportType, default: UInt32(0)),
            sampleRate: HAL.get(id, kAudioDevicePropertyNominalSampleRate, default: Float64(48000))
        )
    }

    private func watch(device: AudioObjectID) {
        guard device != watchedDevice else { return }
        watchedDevice = device
        deviceListeners = []
        guard device != 0 else { return }
        for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyStreamConfiguration,
                         kAudioDevicePropertyDeviceIsAlive] {
            if let l = HALListener(object: device, selector: selector,
                                   scope: selector == kAudioDevicePropertyStreamConfiguration ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeGlobal,
                                   queue: queue, handler: { [weak self] in self?.scheduleRefresh() }) {
                deviceListeners.append(l)
            }
        }
    }

    private func readActivity() -> AudioActivity {
        let processes = HAL.objectList(system, kAudioHardwarePropertyProcessObjectList)
        let live = Set(processes)
        for id in processListeners.keys where !live.contains(id) { processListeners[id] = nil }

        var activity = AudioActivity()
        for id in processes {
            if processListeners[id] == nil {
                processListeners[id] = [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput].compactMap {
                    HALListener(object: id, selector: $0, queue: queue) { [weak self] in self?.scheduleRefresh() }
                }
            }
            let pid: pid_t = HAL.get(id, kAudioProcessPropertyPID, default: pid_t(-1))
            guard pid != ownPID, pid > 0 else { continue }
            let input: UInt32 = HAL.get(id, kAudioProcessPropertyIsRunningInput, default: UInt32(0))
            let output: UInt32 = HAL.get(id, kAudioProcessPropertyIsRunningOutput, default: UInt32(0))
            guard input != 0 || output != 0 else { continue }
            let bundle = HAL.string(id, kAudioProcessPropertyBundleID) ?? ""
            let info = AudioProcessInfo(pid: pid, bundleID: bundle, input: input != 0, output: output != 0)
            if info.output { activity.outputProcesses.append(info) }
            if info.input && !inputIgnoreList.contains(where: { bundle.hasPrefix($0) }) {
                activity.inputProcesses.append(info)
            }
        }
        return activity
    }
}

enum AppNames {
    private static let known: [String: String] = [
        "us.zoom.xos": "Zoom", "us.zoom": "Zoom",
        "com.microsoft.teams2": "Teams", "com.microsoft.teams": "Teams",
        "com.google.Chrome": "Chrome", "com.apple.Safari": "Safari", "company.thebrowser.Browser": "Arc",
        "org.mozilla.firefox": "Firefox", "com.microsoft.edgemac": "Edge", "com.brave.Browser": "Brave",
        "com.apple.FaceTime": "FaceTime", "com.tinyspeck.slackmacgap": "Slack", "com.hnc.Discord": "Discord",
        "com.cisco.webexmeetingsapp": "Webex", "com.webex.meetingmanager": "Webex",
        "com.apple.Music": "Music", "com.spotify.client": "Spotify", "com.apple.WebKit": "Safari",
    ]

    /// "com.google.Chrome.helper" -> "Chrome"
    @MainActor static func displayName(for process: AudioProcessInfo) -> String {
        let bundleID = process.bundleID
        if let match = known.keys.filter({ bundleID == $0 || bundleID.hasPrefix($0 + ".") }).max(by: { $0.count < $1.count }) {
            return known[match]!
        }
        let apps = NSWorkspace.shared.runningApplications
        if let app = apps.first(where: { $0.processIdentifier == process.pid }),
           app.activationPolicy == .regular, let name = app.localizedName {
            return name
        }
        let bundle = process.bundleID
        if !bundle.isEmpty {
            let best = apps
                .filter { app in
                    guard let id = app.bundleIdentifier, app.activationPolicy == .regular else { return false }
                    return bundle == id || bundle.hasPrefix(id + ".")
                }
                .max { ($0.bundleIdentifier?.count ?? 0) < ($1.bundleIdentifier?.count ?? 0) }
            if let name = best?.localizedName { return name }
        }
        if let app = apps.first(where: { $0.processIdentifier == process.pid }), let name = app.localizedName {
            return name.replacingOccurrences(of: " Helper", with: "")
                .replacingOccurrences(of: " (Renderer)", with: "")
        }
        if let last = bundle.split(separator: ".").last { return String(last) }
        var buffer = [CChar](repeating: 0, count: 256)
        if proc_name(process.pid, &buffer, UInt32(buffer.count)) > 0 {
            let name = String(cString: buffer)
            if !name.isEmpty { return name }
        }
        return "An app"
    }
}
