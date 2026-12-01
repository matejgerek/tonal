import AppKit
import SwiftUI

private func snap(_ value: Double, range: ClosedRange<Double>, step: Double) -> Double {
    let v = (value / step).rounded() * step
    return min(max(v, range.lowerBound), range.upperBound)
}

private func haptic() {
    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
}

/// A slider whose fill grows out of the centre (0 dB). Horizontal or vertical.
struct CenteredSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = EQState.range
    var step: Double = 0.5
    var vertical = false
    var tint: Color = .accentColor
    var label: String = ""
    var onEditingChanged: (Bool) -> Void = { _ in }

    @State private var dragging = false
    @State private var hovering = false

    private let knob: CGFloat = 16
    private let track: CGFloat = 4

    /// All geometry in CGFloat, computed outside the view builder (keeps the type checker fast).
    private struct Layout {
        let size: CGSize
        let vertical: Bool
        let pos: CGFloat
        let zeroPos: CGFloat
        let usable: CGFloat

        init(size: CGSize, vertical: Bool, value: Double, range: ClosedRange<Double>, knob: CGFloat) {
            self.size = size
            self.vertical = vertical
            let length: CGFloat = vertical ? size.height : size.width
            let usable: CGFloat = max(length - knob, 1)
            let span: Double = range.upperBound - range.lowerBound
            let fraction = CGFloat((value - range.lowerBound) / span)
            let zeroFraction = CGFloat((0 - range.lowerBound) / span)
            let half: CGFloat = knob / 2
            self.usable = usable
            self.pos = half + usable * (vertical ? 1 - fraction : fraction)
            self.zeroPos = half + usable * (vertical ? 1 - zeroFraction : zeroFraction)
        }

        func point(along p: CGFloat) -> CGPoint {
            vertical ? CGPoint(x: size.width / 2, y: p) : CGPoint(x: p, y: size.height / 2)
        }

        var fillLength: CGFloat { abs(pos - zeroPos) }
        var fillCenter: CGPoint { point(along: (pos + zeroPos) / 2) }
    }

    private func valueFor(location: CGPoint, layout: Layout) -> Double {
        let p: CGFloat = vertical ? location.y : location.x
        var f: CGFloat = (p - knob / 2) / layout.usable
        if vertical { f = 1 - f }
        let span = range.upperBound - range.lowerBound
        return snap(range.lowerBound + Double(f) * span, range: range, step: step)
    }

    private func update(to new: Double) {
        guard new != value else { return }
        let crossed = (value < 0 && new > 0) || (value > 0 && new < 0)
        if new == 0 || crossed { haptic() }
        value = new
    }

    var body: some View {
        GeometryReader { geo in
            let layout = Layout(size: geo.size, vertical: vertical, value: value, range: range, knob: knob)
            ZStack {
                Capsule()
                    .fill(Color.primary.opacity(0.12))
                    .frame(width: vertical ? track : geo.size.width, height: vertical ? geo.size.height : track)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                Capsule()
                    .fill(Color.primary.opacity(0.28))
                    .frame(width: vertical ? 10 : 1.5, height: vertical ? 1.5 : 10)
                    .position(layout.point(along: layout.zeroPos))
                Capsule()
                    .fill(tint)
                    .frame(width: vertical ? track : layout.fillLength, height: vertical ? layout.fillLength : track)
                    .position(layout.fillCenter)
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5))
                    .shadow(color: Color.black.opacity(dragging ? 0.3 : 0.2), radius: dragging ? 3 : 1.5, y: 0.5)
                    .frame(width: knob, height: knob)
                    .scaleEffect(dragging ? 1.12 : (hovering ? 1.05 : 1))
                    .position(layout.point(along: layout.pos))
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if !dragging { dragging = true; onEditingChanged(true) }
                        update(to: valueFor(location: g.location, layout: layout))
                    }
                    .onEnded { _ in dragging = false; onEditingChanged(false) }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                withAnimation(.smooth(duration: 0.25)) { value = 0 }
            })
            .onHover { hovering = $0 }
            .animation(.smooth(duration: 0.15), value: dragging)
        }
        .frame(width: vertical ? 22 : nil, height: vertical ? nil : 20)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(Format.dB(value))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = snap(value + step, range: range, step: step)
            case .decrement: value = snap(value - step, range: range, step: step)
            @unknown default: break
            }
        }
        .help("Double-click to reset")
    }
}

/// Selectable preset pill.
struct PresetChip: View {
    let title: String
    let selected: Bool
    let edited: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if selected && edited {
                    Circle().fill(Color.white.opacity(0.9)).frame(width: 4, height: 4)
                }
            }
            .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
            .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.85))
            .frame(maxWidth: .infinity)
            .frame(height: 26)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? AnyShapeStyle(Color.accentColor.opacity(edited ? 0.7 : 1))
                                   : AnyShapeStyle(Color.primary.opacity(hovering ? 0.11 : 0.06)))
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.15), value: hovering)
        .animation(.smooth(duration: 0.2), value: selected)
        .help(selected && edited ? "\(title) (edited)" : title)
    }
}

/// Small text button used in section headers.
struct LinkButton: View {
    let title: String
    var prominent = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(prominent ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(hovering ? 0.08 : 0)))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct SectionLabel: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}
