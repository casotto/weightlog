import Foundation

enum WeightUnit: String, CaseIterable {
    case metric, imperial

    static let lbPerKg = 2.2046226218

    var label: String { self == .metric ? "kg" : "lb" }

    func fromKg(_ kg: Double) -> Double { self == .metric ? kg : kg * Self.lbPerKg }
    func toKg(_ value: Double) -> Double { self == .metric ? value : value / Self.lbPerKg }

    /// Ruler range in tenths of the display unit (20–300 kg).
    var tenthsRange: ClosedRange<Int> {
        self == .metric ? 200...3000 : 440...6610
    }

    func tenths(fromKg kg: Double) -> Int {
        let t = Int((fromKg(kg) * 10).rounded())
        return min(max(t, tenthsRange.lowerBound), tenthsRange.upperBound)
    }

    func kg(fromTenths tenths: Int) -> Double { toKg(Double(tenths) / 10) }

    func format(kg: Double, signed: Bool = false) -> String {
        let v = fromKg(kg)
        return String(format: signed ? "%+.1f" : "%.1f", v)
    }
}

enum WeightMath {
    /// Body mass index, or nil when height is not set.
    static func bmi(kg: Double, heightCm: Double) -> Double? {
        guard heightCm > 0 else { return nil }
        let m = heightCm / 100
        return kg / (m * m)
    }

    /// Fraction of the way from start to goal, clamped to 0...1. Works for losing or gaining.
    static func progress(startKg: Double, currentKg: Double, goalKg: Double) -> Double? {
        let total = startKg - goalKg
        guard abs(total) > 0.0001 else { return nil }
        return min(max((startKg - currentKg) / total, 0), 1)
    }
}
