import Foundation
import TonalDSP

// MARK: - User-facing EQ state

struct EQState: Codable, Equatable, Hashable {
    static let bandFrequencies: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let bandLabels = ["32", "64", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
    static let range: ClosedRange<Double> = -12...12

    var bands: [Double] = Array(repeating: 0, count: 10)
    var bass: Double = 0
    var treble: Double = 0

    static let flat = EQState()

    init(bands: [Double] = Array(repeating: 0, count: 10), bass: Double = 0, treble: Double = 0) {
        self.bands = bands.count == 10 ? bands : Array(repeating: 0, count: 10)
        self.bass = bass
        self.treble = treble
    }

    var isFlat: Bool { bands.allSatisfy { $0 == 0 } && bass == 0 && treble == 0 }

    /// Filters for the user's sound (bands + tone controls), in slot order.
    func filters() -> [FilterSpec] {
        var out: [FilterSpec] = []
        for (i, f) in Self.bandFrequencies.enumerated() {
            if i == Self.bandFrequencies.count - 1 {
                out.append(FilterSpec(kind: .highShelf, frequency: f, gain: bands[i], q: 0.7))
            } else {
                out.append(FilterSpec(kind: .peak, frequency: f, gain: bands[i], q: 1.41))
            }
        }
        out.append(FilterSpec(kind: .lowShelf, frequency: 110, gain: bass, q: 0.7))
        out.append(FilterSpec(kind: .highShelf, frequency: 6500, gain: treble, q: 0.7))
        return out
    }
}

// MARK: - Presets

struct Preset: Codable, Identifiable, Equatable, Hashable {
    var id: String
    var name: String
    var eq: EQState
    var builtIn: Bool = false

    static let builtIns: [Preset] = [
        Preset(id: "flat", name: "Flat", eq: .flat, builtIn: true),
        Preset(id: "bass", name: "Bass Boost", eq: EQState(bass: 6), builtIn: true),
        Preset(id: "deep", name: "Deep Bass",
               eq: EQState(bands: [6, 5, 2, 0, 0, 0, 0, 0, 0, 0]), builtIn: true),
        Preset(id: "less", name: "Less Bass", eq: EQState(bass: -4), builtIn: true),
        Preset(id: "warm", name: "Warm",
               eq: EQState(bands: [0, 0, 0, 1, 0.5, 0, 0, 0, 0, 0], bass: 3, treble: -2), builtIn: true),
        Preset(id: "vocal", name: "Vocal",
               eq: EQState(bands: [0, 0, -1, -1, 0, 1.5, 3, 2.5, 1, 0], bass: -1), builtIn: true),
        Preset(id: "bright", name: "Bright",
               eq: EQState(bands: [0, 0, 0, 0, 0, 0, 0, 1, 0, 0], treble: 4), builtIn: true),
        Preset(id: "loud", name: "Loudness", eq: EQState(bass: 4, treble: 3), builtIn: true),
    ]
}

// MARK: - Filter design (RBJ Audio EQ Cookbook)

struct FilterSpec: Equatable, Hashable {
    enum Kind { case peak, lowShelf, highShelf }
    var kind: Kind
    var frequency: Double
    var gain: Double
    var q: Double

    func biquad(sampleRate fs: Double) -> TonalBiquad {
        guard gain != 0, frequency < fs * 0.49 else { return .identity }
        let A = pow(10, gain / 40)
        let w0 = 2 * Double.pi * frequency / fs
        let cosw = cos(w0), sinw = sin(w0)
        let alpha = sinw / (2 * q)
        var b0, b1, b2, a0, a1, a2: Double
        switch kind {
        case .peak:
            b0 = 1 + alpha * A; b1 = -2 * cosw; b2 = 1 - alpha * A
            a0 = 1 + alpha / A; a1 = -2 * cosw; a2 = 1 - alpha / A
        case .lowShelf:
            let s = 2 * sqrt(A) * alpha
            b0 = A * ((A + 1) - (A - 1) * cosw + s)
            b1 = 2 * A * ((A - 1) - (A + 1) * cosw)
            b2 = A * ((A + 1) - (A - 1) * cosw - s)
            a0 = (A + 1) + (A - 1) * cosw + s
            a1 = -2 * ((A - 1) + (A + 1) * cosw)
            a2 = (A + 1) + (A - 1) * cosw - s
        case .highShelf:
            let s = 2 * sqrt(A) * alpha
            b0 = A * ((A + 1) + (A - 1) * cosw + s)
            b1 = -2 * A * ((A - 1) + (A + 1) * cosw)
            b2 = A * ((A + 1) + (A - 1) * cosw - s)
            a0 = (A + 1) - (A - 1) * cosw + s
            a1 = 2 * ((A - 1) - (A + 1) * cosw)
            a2 = (A + 1) - (A - 1) * cosw - s
        }
        return TonalBiquad(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }
}

extension TonalBiquad {
    static let identity = TonalBiquad(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    /// Magnitude response in dB at `frequency`.
    func magnitudeDB(at frequency: Double, sampleRate fs: Double) -> Double {
        let w = 2 * Double.pi * frequency / fs
        let c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w)
        let nr = b0 + b1 * c1 + b2 * c2, ni = -(b1 * s1 + b2 * s2)
        let dr = 1 + a1 * c1 + a2 * c2, di = -(a1 * s1 + a2 * s2)
        let num = nr * nr + ni * ni, den = dr * dr + di * di
        return 10 * log10(max(num, 1e-30) / max(den, 1e-30))
    }
}

/// Everything the audio thread needs, built from the user's state.
struct DSPConfiguration {
    var biquads: [TonalBiquad]
    var preampDB: Float

    static let responseFrequencies: [Double] = (0..<160).map { i in
        20 * pow(1000, Double(i) / 159) // 20 Hz ... 20 kHz, log spaced
    }

    init(eq: EQState, sampleRate: Double) {
        let specs = eq.filters()
        var quads = specs.map { $0.biquad(sampleRate: sampleRate) }
        while quads.count < Int(TONAL_FILTER_SLOTS) { quads.append(.identity) }
        let slots = Array(quads.prefix(Int(TONAL_FILTER_SLOTS)))
        biquads = slots

        // Headroom: pull the level down by the highest boost so nothing clips.
        let peak = Self.responseFrequencies.map { f in
            slots.reduce(0) { $0 + $1.magnitudeDB(at: f, sampleRate: sampleRate) }
        }.max() ?? 0
        preampDB = Float(-max(0, peak))
    }

    /// Response curve of the user's EQ for drawing.
    static func displayCurve(for eq: EQState, sampleRate: Double = 48000, points: Int = 120) -> [Double] {
        let quads = eq.filters().map { $0.biquad(sampleRate: sampleRate) }
        return (0..<points).map { i in
            let f = 20 * pow(1000, Double(i) / Double(points - 1))
            return quads.reduce(0) { $0 + $1.magnitudeDB(at: f, sampleRate: sampleRate) }
        }
    }
}
