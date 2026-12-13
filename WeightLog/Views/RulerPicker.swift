import SwiftUI

/// How a ruler is drawn: what one tick is worth and where the labels go.
struct RulerScale: Equatable {
    var step: Double = 0.1
    var labelEvery = 10
    var midEvery = 5
    var tickWidth: CGFloat = 9
    var decimals = 1
    var unitLabel: String

    static func tenths(_ unitLabel: String) -> RulerScale { RulerScale(unitLabel: unitLabel) }

    init(step: Double = 0.1, labelEvery: Int = 10, midEvery: Int = 5, tickWidth: CGFloat = 9,
         decimals: Int = 1, unitLabel: String) {
        self.step = step
        self.labelEvery = labelEvery
        self.midEvery = midEvery
        self.tickWidth = tickWidth
        self.decimals = decimals
        self.unitLabel = unitLabel
    }

    init(_ metric: Metric) {
        self.init(step: metric.step, labelEvery: metric.labelEvery, midEvery: metric.midEvery,
                  tickWidth: metric.tickWidth, decimals: metric.decimals, unitLabel: metric.unit)
    }

    func text(_ ticks: Int) -> String {
        String(format: "%.\(decimals)f %@", Double(ticks) * step, unitLabel)
    }
}

/// Horizontal ruler. `ticks` is the bound value in steps of `scale.step`.
/// Drawn and dragged by hand rather than with a ScrollView, so the tick under the
/// marker is always exactly the bound value. `ghost` marks a reference value (the last
/// one logged) so you can see at a glance whether you went up or down.
struct RulerPicker: View {
    @Binding var ticks: Int
    let range: ClosedRange<Int>
    let scale: RulerScale
    var ghost: Int?
    var tint: Color = .pink
    var identifier = "ruler"

    /// Continuous position in ticks; `ticks` is this rounded.
    @State private var position: Double
    @State private var dragStart: Double?
    @State private var settleTask: Task<Void, Never>?

    init(ticks: Binding<Int>, range: ClosedRange<Int>, scale: RulerScale, ghost: Int? = nil, tint: Color = .pink,
         identifier: String = "ruler") {
        _ticks = ticks
        self.range = range
        self.scale = scale
        self.ghost = ghost
        self.tint = tint
        self.identifier = identifier
        _position = State(initialValue: Double(ticks.wrappedValue))
    }

    private var tickWidth: CGFloat { scale.tickWidth }

    var body: some View {
        Canvas { context, size in
            let center = size.width / 2
            let half = Int(center / tickWidth) + 2
            let middle = Int(position.rounded())
            for t in (middle - half)...(middle + half) where range.contains(t) {
                let x = center + (Double(t) - position) * tickWidth
                let whole = t % scale.labelEvery == 0
                let mid = t % scale.midEvery == 0
                let height: CGFloat = whole ? 34 : (mid ? 26 : 18)
                let width: CGFloat = whole ? 1.5 : 1
                context.fill(
                    Path(CGRect(x: x - width / 2, y: 0, width: width, height: height)),
                    with: .color(.primary.opacity(whole ? 0.45 : 0.2))
                )
                if whole {
                    let label = (Double(t) * scale.step).formatted(.number.precision(.fractionLength(0)).grouping(.never))
                    context.draw(Text(label).font(.caption2).foregroundStyle(.secondary), at: CGPoint(x: x, y: 50))
                }
            }
            if let ghost, range.contains(ghost) {
                let x = center + (Double(ghost) - position) * tickWidth
                var line = Path()
                line.move(to: CGPoint(x: x, y: 0))
                line.addLine(to: CGPoint(x: x, y: 40))
                context.stroke(line, with: .color(.primary.opacity(0.55)),
                               style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                context.fill(Path(ellipseIn: CGRect(x: x - 3, y: -3, width: 6, height: 6)),
                             with: .color(.primary.opacity(0.55)))
            }
        }
        .frame(height: 78)
        .overlay(alignment: .top) { indicator }
        .contentShape(Rectangle())
        .gesture(drag)
        .onChange(of: ticks) { _, new in
            if Int(position.rounded()) != new {
                settleTask?.cancel()
                position = Double(new)
            }
        }
        // A settle still running when the ruler goes away (Next tapped mid-fling) must not
        // keep writing into the binding, which the next page reuses.
        .onDisappear { settleTask?.cancel() }
        .sensoryFeedback(.selection, trigger: ticks)
        .accessibilityElement()
        .accessibilityIdentifier(identifier)
        .accessibilityLabel("Value")
        .accessibilityValue(scale.text(ticks))
        .accessibilityAdjustableAction { direction in
            let next = ticks + (direction == .increment ? 1 : -1)
            if range.contains(next) { ticks = next }
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                if dragStart == nil {
                    settleTask?.cancel()
                    dragStart = position
                }
                move(to: (dragStart ?? position) - value.translation.width / tickWidth)
            }
            .onEnded { value in
                let start = dragStart ?? position
                dragStart = nil
                // Carry the fling's momentum, then land exactly on a tick.
                settle(to: clamp((start - value.predictedEndTranslation.width / tickWidth).rounded()))
            }
    }

    private func clamp(_ value: Double) -> Double {
        min(max(value, Double(range.lowerBound)), Double(range.upperBound))
    }

    private func move(to value: Double) {
        position = clamp(value)
        let rounded = Int(position.rounded())
        if rounded != ticks { ticks = rounded }
    }

    private func settle(to target: Double) {
        settleTask?.cancel()
        settleTask = Task { @MainActor in
            while !Task.isCancelled {
                let delta = target - position
                if abs(delta) < 0.03 {
                    move(to: target)
                    return
                }
                move(to: position + delta * 0.16)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private var indicator: some View {
        VStack(spacing: 4) {
            Rectangle().fill(tint).frame(width: 2, height: 42)
            Text(scale.text(ticks))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(tint, in: RoundedRectangle(cornerRadius: 4))
        }
        .allowsHitTesting(false)
    }
}

/// "▼ 0.3 vs last": green when the change goes the good way, red when not, grey when
/// neutral or zero. `neutralBand` keeps small moves grey (muscle mass within ±0.3 kg).
struct DeltaChip: View {
    let delta: Double?
    var decimals = 1
    var unit = ""
    var good: Metric.Good = .down
    var neutralBand = 0.0
    var reference = "vs last"

    var body: some View {
        Group {
            if let delta {
                Text(text(delta)).foregroundStyle(Self.color(delta, good: good, neutralBand: neutralBand, decimals: decimals))
            } else {
                Text(" ")
            }
        }
        .font(.subheadline.weight(.semibold))
        .monospacedDigit()
        .accessibilityIdentifier("delta")
    }

    private func rounded(_ d: Double) -> Double {
        let f = pow(10, Double(decimals))
        return (d * f).rounded() / f
    }

    private func text(_ d: Double) -> String {
        let r = rounded(d)
        if r == 0 { return "same as last" }
        let mag = String(format: "%.\(decimals)f", abs(r))
        return "\(r < 0 ? "▼" : "▲") \(mag)\(unit.isEmpty ? "" : " \(unit)") \(reference)"
    }

    static func color(_ d: Double, good: Metric.Good, neutralBand: Double, decimals: Int) -> Color {
        let f = pow(10, Double(decimals))
        let r = (d * f).rounded() / f
        if r == 0 || abs(r) <= neutralBand { return .secondary }
        switch good {
        case .neutral: return .secondary
        case .down: return r < 0 ? .green : .red
        case .up: return r > 0 ? .green : .red
        }
    }
}
