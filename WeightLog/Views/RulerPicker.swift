import SwiftUI

/// Horizontal ruler. `tenths` is the value in tenths of the display unit; each tick is 0.1.
/// Drawn and dragged by hand rather than with a ScrollView, so the tick under the
/// marker is always exactly the bound value.
struct RulerPicker: View {
    @Binding var tenths: Int
    let range: ClosedRange<Int>
    let unitLabel: String
    var tint: Color = .pink

    /// Continuous position in tenths; `tenths` is this rounded.
    @State private var position: Double
    @State private var dragStart: Double?
    @State private var settleTask: Task<Void, Never>?

    private let tickWidth: CGFloat = 9

    init(tenths: Binding<Int>, range: ClosedRange<Int>, unitLabel: String, tint: Color = .pink) {
        _tenths = tenths
        self.range = range
        self.unitLabel = unitLabel
        self.tint = tint
        _position = State(initialValue: Double(tenths.wrappedValue))
    }

    var body: some View {
        Canvas { context, size in
            let center = size.width / 2
            let half = Int(center / tickWidth) + 2
            let middle = Int(position.rounded())
            for t in (middle - half)...(middle + half) where range.contains(t) {
                let x = center + (Double(t) - position) * tickWidth
                let whole = t % 10 == 0
                let height: CGFloat = whole ? 34 : (t % 5 == 0 ? 26 : 18)
                let width: CGFloat = whole ? 1.5 : 1
                context.fill(
                    Path(CGRect(x: x - width / 2, y: 0, width: width, height: height)),
                    with: .color(.primary.opacity(whole ? 0.45 : 0.2))
                )
                if whole {
                    context.draw(
                        Text("\(t / 10)").font(.caption2).foregroundStyle(.secondary),
                        at: CGPoint(x: x, y: 50)
                    )
                }
            }
        }
        .frame(height: 78)
        .overlay(alignment: .top) { indicator }
        .contentShape(Rectangle())
        .gesture(drag)
        .onChange(of: tenths) { _, new in
            if Int(position.rounded()) != new {
                settleTask?.cancel()
                position = Double(new)
            }
        }
        .sensoryFeedback(.selection, trigger: tenths)
        .accessibilityElement()
        .accessibilityIdentifier("ruler")
        .accessibilityLabel("Weight")
        .accessibilityValue(String(format: "%.1f %@", Double(tenths) / 10, unitLabel))
        .accessibilityAdjustableAction { direction in
            let next = tenths + (direction == .increment ? 1 : -1)
            if range.contains(next) { tenths = next }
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
        if rounded != tenths { tenths = rounded }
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
            Text(String(format: "%.1f %@", Double(tenths) / 10, unitLabel))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(tint, in: RoundedRectangle(cornerRadius: 4))
        }
        .allowsHitTesting(false)
    }
}
