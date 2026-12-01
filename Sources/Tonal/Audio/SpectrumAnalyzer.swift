import Accelerate
import Foundation
import QuartzCore
import TonalDSP

/// Turns the post-EQ scope buffer into smoothed log-spaced bands for drawing.
/// Only does work while the panel is open and asks for frames.
final class SpectrumAnalyzer {
    static let bandCount = 56
    private let fftSize = 4096
    private let log2n: vDSP_Length = 12
    private let engine: OpaquePointer
    private let fft: FFTSetup
    private var window: [Float]
    private var samples: [Float]
    private var real: [Float]
    private var imag: [Float]
    private var power: [Float]
    private(set) var bands: [Float]
    private var lastCycles: UInt64 = 0
    private var lastTime: CFTimeInterval = 0

    init(engine: OpaquePointer) {
        self.engine = engine
        fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        samples = [Float](repeating: 0, count: fftSize)
        real = [Float](repeating: 0, count: fftSize / 2)
        imag = [Float](repeating: 0, count: fftSize / 2)
        power = [Float](repeating: 0, count: fftSize / 2)
        bands = [Float](repeating: 0, count: Self.bandCount)
    }

    deinit { vDSP_destroy_fftsetup(fft) }

    /// Advance one frame. Returns band levels 0...1.
    func update(sampleRate: Double, active: Bool) -> [Float] {
        let now = CACurrentMediaTime()
        let dt = Float(min(max(now - lastTime, 1.0 / 120), 0.1))
        lastTime = now

        let cycles = tonal_engine_cycles(engine)
        let fresh = active && cycles != lastCycles
        lastCycles = cycles

        var target = [Float](repeating: 0, count: Self.bandCount)
        if fresh {
            samples.withUnsafeMutableBufferPointer { tonal_engine_copy_scope(engine, $0.baseAddress, Int32(fftSize)) }
            vDSP_vmul(samples, 1, window, 1, &samples, 1, vDSP_Length(fftSize))
            real.withUnsafeMutableBufferPointer { r in
                imag.withUnsafeMutableBufferPointer { i in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    samples.withUnsafeBufferPointer { s in
                        s.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(fftSize / 2))
                        }
                    }
                    vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(fftSize / 2))
                }
            }
            let binHz = sampleRate / Double(fftSize)
            let norm = Float(fftSize) * Float(fftSize) / 4
            for b in 0..<Self.bandCount {
                let lo = 25 * pow(800, Double(b) / Double(Self.bandCount))
                let hi = 25 * pow(800, Double(b + 1) / Double(Self.bandCount))
                var i0 = Int(lo / binHz), i1 = Int(hi / binHz)
                i0 = min(max(i0, 1), fftSize / 2 - 1)
                i1 = min(max(i1, i0), fftSize / 2 - 1)
                var sum: Float = 0
                for i in i0...i1 { sum += power[i] }
                let mean = sum / Float(i1 - i0 + 1) / norm
                // Gentle pink tilt so music looks level across the range.
                let tilt = Float(10 * log10(sqrt(lo * hi) / 1000)) * 0.9
                let db = 10 * log10(max(mean, 1e-12)) + tilt
                target[b] = min(max((db + 72) / 64, 0), 1)
            }
        }
        // Fast rise, slow fall.
        let rise: Float = 1 - expf(-dt * 30), fall: Float = 1 - expf(-dt * 6)
        for b in 0..<Self.bandCount {
            let t = target[b]
            bands[b] += (t - bands[b]) * (t > bands[b] ? rise : fall)
        }
        return bands
    }
}
