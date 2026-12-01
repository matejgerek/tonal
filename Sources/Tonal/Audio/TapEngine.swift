import AudioToolbox
import CoreAudio
import Foundation
import TonalDSP

/// Captures everything headed for one output device with a Core Audio process
/// tap (the original is muted while we read it), runs it through the DSP core
/// and plays the result on that same device through a private aggregate device.
///
/// All HAL work happens on `queue` so the UI never stalls on coreaudiod.
final class TapEngine {
    let dsp: OpaquePointer

    private let queue = DispatchQueue(label: "tonal.engine", qos: .userInteractive)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var runningUID: String?
    private var generation = 0

    /// Called on the main queue: (running device UID or nil, error message or nil, sample rate).
    var onStateChange: ((String?, String?, Double) -> Void)?

    init() {
        dsp = tonal_engine_create()
    }

    deinit {
        teardown()
        tonal_engine_destroy(dsp)
    }

    /// Bring the engine to the desired state. `nil` stops it.
    func setTarget(deviceUID: String?, fade: Bool = true) {
        queue.async { [self] in
            generation += 1
            let gen = generation
            if runningUID == deviceUID {
                // A superseded stop may have started fading out; undo it.
                if deviceUID != nil { tonal_engine_set_mix(dsp, 1, 0.15) }
                return
            }
            if runningUID != nil {
                if fade {
                    tonal_engine_set_mix(dsp, 0, 0.12)
                    Thread.sleep(forTimeInterval: 0.14)
                    if gen != generation { return } // superseded by a newer request
                }
                teardown()
                publish(error: nil)
            }
            guard let deviceUID else { return }
            do {
                try build(deviceUID: deviceUID)
                publish(error: nil)
            } catch {
                teardown()
                publish(error: error.localizedDescription)
            }
        }
    }

    func stopSync() {
        queue.sync { teardown() }
    }

    private func publish(error: String?) {
        let uid = runningUID
        let rate = aggregateID != kAudioObjectUnknown
            ? HAL.get(aggregateID, kAudioDevicePropertyNominalSampleRate, default: Float64(48000)) : 48000
        DispatchQueue.main.async { self.onStateChange?(uid, error, rate) }
    }

    private func build(deviceUID: String) throws {
        // 1. Tap everything going to this device, except ourselves.
        let own = HAL.processObject(for: getpid())
        let exclude: [AudioObjectID] = own != kAudioObjectUnknown ? [own] : []
        let description = CATapDescription(excludingProcesses: exclude, deviceUID: deviceUID, stream: 0)
        description.uuid = UUID()
        description.name = "Tonal EQ"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        var tap = AudioObjectID(kAudioObjectUnknown)
        NSLog("Tonal: creating tap on \(deviceUID), excluding own process object \(own)")
        try HAL.check(AudioHardwareCreateProcessTap(description, &tap), "Creating the audio tap")
        tapID = tap
        NSLog("Tonal: tap \(tap) created")

        // 2. Private aggregate: the real device for output + the tap as input.
        let aggregateUID = "com.tonal.eq.aggregate.\(UUID().uuidString)"
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Tonal",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: deviceUID,
            kAudioAggregateDeviceClockDeviceKey: deviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: deviceUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        try HAL.check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate),
                      "Creating the output device")
        aggregateID = aggregate
        NSLog("Tonal: aggregate \(aggregate) created")

        let rate = HAL.get(aggregate, kAudioDevicePropertyNominalSampleRate, default: Float64(48000))
        tonal_engine_set_sample_rate(dsp, rate)
        tonal_engine_request_reset(dsp)
        tonal_engine_force_mix(dsp, 0)

        // 3. Realtime callback (pure C, no allocations or locks).
        var proc: AudioDeviceIOProcID?
        try HAL.check(AudioDeviceCreateIOProcID(aggregate, tonal_engine_ioproc,
                                                UnsafeMutableRawPointer(dsp), &proc), "Creating the audio callback")
        procID = proc
        isolateTapInput(aggregate: aggregate, proc: proc)
        try HAL.check(AudioDeviceStart(aggregate, proc), "Starting audio")
        runningUID = deviceUID
        NSLog("Tonal: started, \(rate) Hz, \(HAL.objectList(aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).count) input / \(HAL.objectList(aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).count) output streams")

        // Fade in from the untouched signal so switching on is seamless.
        tonal_engine_set_mix(dsp, 1, 0.25)
    }

    /// The aggregate's inputs are the sub-device's own inputs (if any) followed by the tap.
    /// Read only the tap, and switch the others off so a headset mic is never opened
    /// (which would also drop Bluetooth headphones into low-quality call mode).
    private func isolateTapInput(aggregate: AudioObjectID, proc: AudioDeviceIOProcID?) {
        let streams = HAL.objectList(aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        let count = streams.count
        tonal_engine_set_input_offset(dsp, Int32(max(count - 1, 0)))
        guard count > 1, let proc else { return }
        let size = MemoryLayout<AudioHardwareIOProcStreamUsage>.size + MemoryLayout<UInt32>.stride * (count - 1)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { raw.deallocate() }
        let usage = raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(count)
        withUnsafeMutablePointer(to: &usage.pointee.mStreamIsOn) { first in
            first.withMemoryRebound(to: UInt32.self, capacity: count) { flags in
                for i in 0..<count { flags[i] = i == count - 1 ? 1 : 0 }
            }
        }
        var addr = HAL.address(kAudioDevicePropertyIOProcStreamUsage, scope: kAudioObjectPropertyScopeInput)
        let status = AudioObjectSetPropertyData(aggregate, &addr, 0, nil, UInt32(size), raw)
        if status != noErr { NSLog("Tonal: could not disable sub-device inputs (\(HAL.fourCC(status)))") }
    }

    private func teardown() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        runningUID = nil
    }
}
