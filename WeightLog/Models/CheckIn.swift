import Foundation
import SwiftData

/// One weekly check-in: Omron readings and tape measurements, taken together.
/// Synced like `WeightEntry` (stable UUID, `updatedAt` last-write-wins, tombstone),
/// but the whole check-in is one unit. Values live in `body`, keyed by `Metric.key`,
/// so a new field needs no migration.
@Model
final class CheckIn {
    @Attribute(.unique) var id: UUID
    var takenAt: Date
    var updatedAt: Date
    var deletedAt: Date?
    var syncedAt: Date?
    /// The `Wire.version(updatedAt)` last written to Apple Health; nil = not written.
    var healthVersion: Int?
    var bodyData: Data

    init(id: UUID = UUID(), takenAt: Date, body: CheckInBody) {
        self.id = id
        self.takenAt = takenAt
        self.updatedAt = .now
        self.deletedAt = nil
        self.syncedAt = nil
        self.healthVersion = nil
        self.bodyData = (try? JSONEncoder().encode(body)) ?? Data()
    }

    var body: CheckInBody {
        get { (try? JSONDecoder().decode(CheckInBody.self, from: bodyData)) ?? CheckInBody() }
        set { bodyData = (try? JSONEncoder().encode(newValue)) ?? bodyData }
    }

    var needsPush: Bool { syncedAt.map { updatedAt > $0 } ?? true }
}

/// The JSON the server stores. A field is either a value, "not read" (the device showed
/// dashes), or absent (skipped).
struct CheckInBody: Codable, Equatable {
    var fields: [String: Double] = [:]
    var notRead: [String] = []
    var armState: String?
    var note: String?

    func value(_ key: String) -> Double? { fields[key] }
    func isNotRead(_ key: String) -> Bool { notRead.contains(key) }
    var isEmpty: Bool { fields.isEmpty && notRead.isEmpty }

    func setting(_ key: String, _ value: Double) -> CheckInBody {
        var copy = self
        copy.fields[key] = value
        copy.notRead.removeAll { $0 == key }
        return copy
    }
}

/// Everything the app knows about one measurement: how it is entered, which way is good,
/// and where it goes in Apple Health.
struct Metric: Identifiable, Hashable {
    enum Group: String { case omron = "Omron", tape = "Tape" }
    enum Good { case down, up, neutral }

    let key: String
    let title: String
    let unit: String
    let group: Group
    let range: ClosedRange<Double>
    let step: Double
    /// Ticks between labelled ticks, and between mid ticks.
    let labelEvery: Int
    let midEvery: Int
    let tickWidth: Double
    let decimals: Int
    let good: Good
    /// Where the ruler starts when there is no earlier value.
    let fallback: Double

    var id: String { key }

    func format(_ value: Double) -> String {
        decimals == 0 ? value.formatted(.number.precision(.fractionLength(0)))
                      : String(format: "%.\(decimals)f", value)
    }

    func formatWithUnit(_ value: Double) -> String {
        unit == "%" ? "\(format(value)) %" : "\(format(value)) \(unit)"
    }

    var tickRange: ClosedRange<Int> { ticks(range.lowerBound)...ticks(range.upperBound) }
    func ticks(_ value: Double) -> Int {
        let t = Int((value / step).rounded())
        return min(max(t, Int((range.lowerBound / step).rounded())), Int((range.upperBound / step).rounded()))
    }
    func value(ticks: Int) -> Double { (Double(ticks) * step * 100).rounded() / 100 }

    static let weight = Metric(key: "omron.weightKg", title: "Omron weight", unit: "kg", group: .omron,
                               range: 20...300, step: 0.1, labelEvery: 10, midEvery: 5, tickWidth: 9,
                               decimals: 1, good: .down, fallback: 85)
    static let fat = Metric(key: "omron.fatPct", title: "Body fat", unit: "%", group: .omron,
                            range: 3...70, step: 0.1, labelEvery: 10, midEvery: 5, tickWidth: 9,
                            decimals: 1, good: .down, fallback: 25)
    static let muscle = Metric(key: "omron.musclePct", title: "Skeletal muscle", unit: "%", group: .omron,
                               range: 10...60, step: 0.1, labelEvery: 10, midEvery: 5, tickWidth: 9,
                               decimals: 1, good: .neutral, fallback: 33)
    static let visceral = Metric(key: "omron.visceral", title: "Visceral fat", unit: "level", group: .omron,
                                 range: 1...30, step: 1, labelEvery: 5, midEvery: 1, tickWidth: 22,
                                 decimals: 0, good: .down, fallback: 9)
    static let resting = Metric(key: "omron.restingKcal", title: "Resting metabolism", unit: "kcal", group: .omron,
                                range: 800...4000, step: 1, labelEvery: 50, midEvery: 10, tickWidth: 4,
                                decimals: 0, good: .neutral, fallback: 1800)
    static func tape(_ key: String, _ title: String, fallback: Double, good: Good = .down) -> Metric {
        Metric(key: key, title: title, unit: "cm", group: .tape, range: 20...200, step: 0.1,
               labelEvery: 10, midEvery: 5, tickWidth: 9, decimals: 1, good: good, fallback: fallback)
    }
    static let neck = tape("tape.neckCm", "Neck", fallback: 38)
    static let waist = tape("tape.waistCm", "Waist (navel)", fallback: 95)
    static let hips = tape("tape.hipsCm", "Hips", fallback: 100)
    static let bicepsR = tape("tape.bicepsRCm", "Biceps right", fallback: 32, good: .neutral)
    static let bicepsL = tape("tape.bicepsLCm", "Biceps left", fallback: 32, good: .neutral)

    /// Page order: the order the Omron shows them, then the tape top to bottom.
    static let all: [Metric] = [weight, fat, muscle, visceral, resting, neck, waist, hips, bicepsR, bicepsL]
    static func named(_ key: String) -> Metric? { all.first { $0.key == key } }
}

/// Numbers derived from a check-in. All pure, so they are unit-tested.
enum CheckInMath {
    static func fatMassKg(_ b: CheckInBody) -> Double? {
        guard let w = b.value(Metric.weight.key), let f = b.value(Metric.fat.key) else { return nil }
        return w * f / 100
    }

    /// Skeletal muscle in kg: the number to hold, since the percentage rises whenever fat falls.
    static func muscleMassKg(_ b: CheckInBody) -> Double? {
        guard let w = b.value(Metric.weight.key), let m = b.value(Metric.muscle.key) else { return nil }
        return w * m / 100
    }

    static func leanMassKg(_ b: CheckInBody) -> Double? {
        guard let w = b.value(Metric.weight.key), let fat = fatMassKg(b) else { return nil }
        return w - fat
    }

    static func waistToHeight(_ b: CheckInBody, heightCm: Double) -> Double? {
        guard heightCm > 0, let w = b.value(Metric.waist.key) else { return nil }
        return w / heightCm
    }

    static func waistToHip(_ b: CheckInBody) -> Double? {
        guard let w = b.value(Metric.waist.key), let h = b.value(Metric.hips.key), h > 0 else { return nil }
        return w / h
    }

    /// US Navy circumference method, men's formula (cm).
    static func navyBodyFat(_ b: CheckInBody, heightCm: Double) -> Double? {
        guard heightCm > 0, let waist = b.value(Metric.waist.key), let neck = b.value(Metric.neck.key),
              waist > neck else { return nil }
        return 495 / (1.0324 - 0.19077 * log10(waist - neck) + 0.15456 * log10(heightCm)) - 450
    }

    /// Left minus right.
    static func bicepsGap(_ b: CheckInBody) -> Double? {
        guard let l = b.value(Metric.bicepsL.key), let r = b.value(Metric.bicepsR.key) else { return nil }
        return l - r
    }

    static func visceralBand(_ level: Double) -> String {
        switch level {
        case ..<10: "normal (1–9)"
        case ..<15: "high (10–14)"
        default: "very high (15+)"
        }
    }

    /// The latest earlier check-in that has a value for `pick`, and that value. Skipped or
    /// not-read fields are passed over, so one missed week does not blank the delta.
    static func previous(
        _ pick: (CheckInBody) -> Double?, before date: Date, in checkIns: [CheckIn], excluding id: UUID?
    ) -> (value: Double, date: Date)? {
        checkIns
            .filter { $0.deletedAt == nil && $0.id != id && $0.takenAt < date }
            .sorted { $0.takenAt > $1.takenAt }
            .compactMap { c in pick(c.body).map { ($0, c.takenAt) } }
            .first
    }
}

/// When the weekly check-in is due, from the chosen weekday (1 = Sunday … 7 = Saturday).
enum CheckInSchedule {
    enum State: Equatable {
        case dueToday
        case overdue(days: Int)
        case next(Date)
    }

    static func state(lastCheckIn: Date?, weekday: Int, now: Date = .now, calendar: Calendar = .current) -> State {
        let today = calendar.startOfDay(for: now)
        let back = (calendar.component(.weekday, from: today) - weekday + 7) % 7
        let due = calendar.date(byAdding: .day, value: -back, to: today)!
        let next = calendar.date(byAdding: .day, value: 7, to: due)!
        // A check-in from the day before the due day counts for that week too.
        if let last = lastCheckIn, last >= calendar.date(byAdding: .day, value: -1, to: due)! {
            return .next(next)
        }
        return back == 0 ? .dueToday : .overdue(days: back)
    }
}
