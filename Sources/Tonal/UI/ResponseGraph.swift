import SwiftUI

/// Animatable list of numbers so the EQ curve morphs between presets.
struct CurveData: VectorArithmetic {
    var values: [Double]

    static var zero: CurveData { CurveData(values: []) }

    private static func combine(_ a: CurveData, _ b: CurveData, _ op: (Double, Double) -> Double) -> CurveData {
        let n = max(a.values.count, b.values.count)
        return CurveData(values: (0..<n).map { i in
            op(i < a.values.count ? a.values[i] : 0, i < b.values.count ? b.values[i] : 0)
        })
    }

    static func + (a: CurveData, b: CurveData) -> CurveData { combine(a, b, +) }
    static func - (a: CurveData, b: CurveData) -> CurveData { combine(a, b, -) }
    mutating func scale(by rhs: Double) { values = values.map { $0 * rhs } }
    var magnitudeSquared: Double { values.reduce(0) { $0 + $1 * $1 } }
}

/// Maps frequency / dB to the graph rectangle.
struct GraphGeometry {
    let size: CGSize
    let dBRange: Double = 13

    func x(forFrequency f: Double) -> CGFloat {
        CGFloat(log10(f / 20) / 3) * size.width
    }

    func y(forDB db: Double) -> CGFloat {
        let clamped = min(max(db, -dBRange), dBRange)
        return size.height / 2 - CGFloat(clamped / dBRange) * (size.height / 2 - 6)
    }
}

struct CurveShape: Shape {
    var data: CurveData
    var closed = false

    var animatableData: CurveData {
        get { data }
        set { data = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let g = GraphGeometry(size: rect.size)
        let values = data.values
        guard values.count > 1 else { return Path() }
        var path = Path()
        for (i, db) in values.enumerated() {
            let p = CGPoint(x: rect.width * CGFloat(i) / CGFloat(values.count - 1), y: g.y(forDB: db))
            i == 0 ? path.move(to: p) : path.addLine(to: p)
        }
        if closed {
            path.addLine(to: CGPoint(x: rect.width, y: g.y(forDB: 0)))
            path.addLine(to: CGPoint(x: 0, y: g.y(forDB: 0)))
            path.closeSubpath()
        }
        return path
    }
}

struct ResponseGraph: View {
    let eq: EQState
    let active: Bool
    let showSpectrum: Bool
    let analyzer: SpectrumAnalyzer
    let sampleRate: Double

    var body: some View {
        let curve = CurveData(values: DSPConfiguration.displayCurve(for: eq))
        let tint = active ? Color.accentColor : Color.secondary

        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.045))

            grid

            if showSpectrum {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !active)) { _ in
                    Canvas { ctx, size in
                        drawSpectrum(ctx: ctx, size: size, bands: analyzer.update(sampleRate: sampleRate, active: active))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .transition(.opacity)
            }

            CurveShape(data: curve, closed: true)
                .fill(LinearGradient(colors: [tint.opacity(0.22), tint.opacity(0.04)],
                                     startPoint: .top, endPoint: .bottom))
            CurveShape(data: curve)
                .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                .shadow(color: tint.opacity(active ? 0.35 : 0), radius: 4)
        }
        .animation(.smooth(duration: 0.35), value: eq)
        .animation(.smooth(duration: 0.3), value: active)
        .accessibilityElement()
        .accessibilityLabel("EQ curve")
    }

    private var grid: some View {
        Canvas { ctx, size in
            let g = GraphGeometry(size: size)
            for db in [-12.0, -6, 6, 12] {
                var p = Path()
                p.move(to: CGPoint(x: 0, y: g.y(forDB: db)))
                p.addLine(to: CGPoint(x: size.width, y: g.y(forDB: db)))
                ctx.stroke(p, with: .color(.primary.opacity(0.05)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
            }
            var zero = Path()
            zero.move(to: CGPoint(x: 0, y: g.y(forDB: 0)))
            zero.addLine(to: CGPoint(x: size.width, y: g.y(forDB: 0)))
            ctx.stroke(zero, with: .color(.primary.opacity(0.12)), lineWidth: 1)

            for (f, label) in [(100.0, "100"), (1000, "1k"), (10000, "10k")] {
                let x = g.x(forFrequency: f)
                var p = Path()
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(p, with: .color(.primary.opacity(0.05)), lineWidth: 1)
                ctx.draw(Text(label).font(.system(size: 9, weight: .medium)).foregroundStyle(.tertiary),
                         at: CGPoint(x: x + 3, y: size.height - 8), anchor: .leading)
            }
            ctx.draw(Text("Bass").font(.system(size: 9, weight: .medium)).foregroundStyle(.tertiary),
                     at: CGPoint(x: 8, y: 10), anchor: .leading)
            ctx.draw(Text("Treble").font(.system(size: 9, weight: .medium)).foregroundStyle(.tertiary),
                     at: CGPoint(x: size.width - 8, y: 10), anchor: .trailing)
        }
    }

    private func drawSpectrum(ctx: GraphicsContext, size: CGSize, bands: [Float]) {
        guard bands.contains(where: { $0 > 0.01 }) else { return }
        let g = GraphGeometry(size: size)
        var path = Path()
        path.move(to: CGPoint(x: 0, y: size.height))
        let n = bands.count
        var previous = CGPoint(x: 0, y: size.height)
        for (i, level) in bands.enumerated() {
            let f = 25 * pow(800, (Double(i) + 0.5) / Double(n))
            let p = CGPoint(x: g.x(forFrequency: f), y: size.height - CGFloat(level) * size.height * 0.92)
            if i == 0 {
                path.addLine(to: CGPoint(x: 0, y: p.y))
                path.addLine(to: p)
            } else {
                let mid = CGPoint(x: (previous.x + p.x) / 2, y: (previous.y + p.y) / 2)
                path.addQuadCurve(to: mid, control: previous)
            }
            previous = p
        }
        path.addLine(to: CGPoint(x: size.width, y: previous.y))
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()
        ctx.fill(path, with: .linearGradient(
            Gradient(colors: [Color.accentColor.opacity(0.30), Color.accentColor.opacity(0.06)]),
            startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: 0, y: size.height)))
    }
}
