import CoreAudio
import Foundation
import TonalDSP

/// Offline checks of the filter design and the realtime engine. `Tonal --selftest`
enum SelfTest {
    private static var failures = 0

    private static func expect(_ ok: Bool, _ what: String) {
        print((ok ? "  ✓ " : "  ✗ ") + what)
        if !ok { failures += 1 }
    }

    /// Runs `frames` of a stereo sine through the engine, returns output RMS of the last half.
    private static func render(_ engine: OpaquePointer, frequency: Double, amplitude: Float,
                               frames: Int, sampleRate: Double = 48000, block: Int = 512,
                               peak: UnsafeMutablePointer<Float>? = nil) -> Float {
        var input = [Float](repeating: 0, count: block * 2)
        var output = [Float](repeating: 0, count: block * 2)
        var sumSq: Double = 0
        var count = 0
        var maxOut: Float = 0
        var n = 0
        while n < frames {
            for i in 0..<block {
                let v = amplitude * Float(sin(2 * Double.pi * frequency * Double(n + i) / sampleRate))
                input[2 * i] = v
                input[2 * i + 1] = v
            }
            input.withUnsafeMutableBytes { inBytes in
                output.withUnsafeMutableBytes { outBytes in
                    var inList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: UInt32(inBytes.count), mData: inBytes.baseAddress))
                    var outList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: UInt32(outBytes.count), mData: outBytes.baseAddress))
                    tonal_engine_process(engine, &inList, &outList)
                }
            }
            for v in output {
                if !v.isFinite { maxOut = .infinity }
                maxOut = max(maxOut, abs(v))
            }
            if n >= frames / 2 {
                for v in output { sumSq += Double(v * v); count += 1 }
            }
            n += block
        }
        peak?.pointee = maxOut
        return Float(sqrt(sumSq / Double(max(count, 1))))
    }

    private static func configure(_ engine: OpaquePointer, _ eq: EQState) -> DSPConfiguration {
        let config = DSPConfiguration(eq: eq, sampleRate: 48000)
        config.biquads.withUnsafeBufferPointer { tonal_engine_set_filters(engine, $0.baseAddress, config.preampDB) }
        return config
    }

    static func run() -> Int32 {
        print("Filter design")
        let peak = FilterSpec(kind: .peak, frequency: 1000, gain: 6, q: 1.41).biquad(sampleRate: 48000)
        expect(abs(peak.magnitudeDB(at: 1000, sampleRate: 48000) - 6) < 0.01, "peak +6 dB @1k is +6 dB at 1 kHz")
        expect(abs(peak.magnitudeDB(at: 100, sampleRate: 48000)) < 0.3, "peak leaves 100 Hz alone")
        let shelf = FilterSpec(kind: .lowShelf, frequency: 110, gain: 6, q: 0.7).biquad(sampleRate: 48000)
        expect(abs(shelf.magnitudeDB(at: 20, sampleRate: 48000) - 6) < 0.3, "bass shelf +6 dB at 20 Hz")
        expect(abs(shelf.magnitudeDB(at: 5000, sampleRate: 48000)) < 0.1, "bass shelf flat at 5 kHz")
        let bass = DSPConfiguration(eq: EQState(bass: 6), sampleRate: 48000)
        expect(abs(bass.preampDB + 6) < 0.3, "Bass Boost preamp ≈ -6 dB (got \(bass.preampDB))")
        expect(DSPConfiguration(eq: .flat, sampleRate: 48000).preampDB == 0, "flat has no preamp")

        print("Engine")
        let engine = tonal_engine_create()
        defer { tonal_engine_destroy(engine) }
        tonal_engine_set_sample_rate(engine, 48000)

        _ = configure(engine, .flat)
        tonal_engine_force_mix(engine, 1)
        let flatRMS = render(engine, frequency: 1000, amplitude: 0.5, frames: 48000)
        expect(abs(flatRMS - 0.5 / sqrt(2)) < 0.002, "flat EQ is transparent (rms \(flatRMS))")

        var e = EQState.flat
        e.bands[5] = 6 // 1 kHz
        _ = configure(engine, e)
        tonal_engine_request_reset(engine)
        let boosted = render(engine, frequency: 1000, amplitude: 0.25, frames: 48000)
        // +6 dB band, -6 dB headroom => unity at 1 kHz
        expect(abs(boosted - 0.25 / sqrt(2)) < 0.01, "+6 dB band with headroom is unity at 1 kHz (rms \(boosted))")
        let off = render(engine, frequency: 100, amplitude: 0.25, frames: 48000)
        expect(abs(20 * log10(off / (0.25 / sqrt(2))) + 6) < 0.5, "other frequencies drop by the headroom (-6 dB)")

        print("Mix crossfade")
        _ = configure(engine, EQState(bass: -12))
        tonal_engine_force_mix(engine, 0)
        let dry = render(engine, frequency: 375, amplitude: 0.3, frames: 9600) // whole periods in the RMS window
        expect(abs(dry - 0.3 / sqrt(2)) < 0.002, "mix 0 passes the original signal (rms \(dry))")
        tonal_engine_set_mix(engine, 1, 0.1)
        _ = render(engine, frequency: 60, amplitude: 0.3, frames: 9600)
        expect(tonal_engine_current_mix(engine) == 1, "fade reaches fully processed")

        print("Limiter and robustness")
        // Pathological: +12 everywhere would be fully compensated by headroom, so publish
        // a raw +12 dB filter with no preamp to force the limiter.
        var raw = [TonalBiquad](repeating: .identity, count: Int(TONAL_FILTER_SLOTS))
        raw[0] = FilterSpec(kind: .lowShelf, frequency: 200, gain: 12, q: 0.7).biquad(sampleRate: 48000)
        raw.withUnsafeBufferPointer { tonal_engine_set_filters(engine, $0.baseAddress, 0) }
        tonal_engine_force_mix(engine, 1)
        var maxOut: Float = 0
        _ = render(engine, frequency: 50, amplitude: 0.9, frames: 48000, peak: &maxOut)
        expect(maxOut <= 0.978, "limiter keeps peaks under -0.2 dBFS (peak \(maxOut))")
        _ = render(engine, frequency: 50, amplitude: 0, frames: 48000 * 2)
        _ = render(engine, frequency: 50, amplitude: 0, frames: 48000, peak: &maxOut)
        expect(maxOut.isFinite && maxOut < 1e-6, "silence decays to silence (peak \(maxOut))")

        print("Performance")
        _ = configure(engine, Preset.builtIns[5].eq)
        let start = CFAbsoluteTimeGetCurrent()
        _ = render(engine, frequency: 440, amplitude: 0.3, frames: 48000 * 60)
        let seconds = CFAbsoluteTimeGetCurrent() - start
        // render() itself generates sines with sin(); the DSP share is a fraction of this.
        print(String(format: "  · 60 s of stereo audio with 12 filters in %.0f ms (%.2f%% of one core, incl. test signal generation)",
                     seconds * 1000, seconds / 60 * 100))
        expect(seconds < 1.5, "realtime cost is negligible")

        print(failures == 0 ? "All good." : "\(failures) failure(s).")
        return failures == 0 ? 0 : 1
    }
}

/// `Tonal --diagnose`: prints what Tonal sees right now (device, playing apps, calls, permission).
enum Diagnose {
    static func run() -> Int32 {
        let monitor = AudioSystemMonitor()
        let done = DispatchSemaphore(value: 0)
        monitor.onChange = { device, activity in
            MainActor.assumeIsolated {
                print("Output device : \(device.map { "\($0.name)  [\($0.isBluetooth ? "Bluetooth" : "wired/other"), \(Int($0.sampleRate)) Hz]" } ?? "none")")
                print("EQ by default : \(device?.isDefaultEQDevice == true ? "yes" : "no")")
                print("Playing       : \(activity.outputProcesses.map { "\(AppNames.displayName(for: $0)) (\($0.bundleID))" }.joined(separator: ", ").ifEmpty("nothing"))")
                print("Using the mic : \(activity.inputProcesses.map { "\(AppNames.displayName(for: $0)) (\($0.bundleID))" }.joined(separator: ", ").ifEmpty("nothing"))")
                if let data = try? Data(contentsOf: AppModel.statusFileURL),
                   let text = String(data: data, encoding: .utf8) {
                    print("\nRunning app reports (\(AppModel.statusFileURL.path)):")
                    print(text)
                } else {
                    print("\nRunning app has not reported a status yet.")
                }
            }
            done.signal()
        }
        monitor.start()
        while done.wait(timeout: .now()) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return 0
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
