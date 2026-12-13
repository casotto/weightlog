import XCTest
@testable import WeightLog

final class CheckInTests: XCTestCase {
    private func body(_ fields: [String: Double], notRead: [String] = []) -> CheckInBody {
        CheckInBody(fields: fields, notRead: notRead)
    }

    func testDerivedMasses() {
        let b = body(["omron.weightKg": 90, "omron.fatPct": 30, "omron.musclePct": 33])
        XCTAssertEqual(CheckInMath.fatMassKg(b)!, 27, accuracy: 0.001)
        XCTAssertEqual(CheckInMath.muscleMassKg(b)!, 29.7, accuracy: 0.001)
        XCTAssertEqual(CheckInMath.leanMassKg(b)!, 63, accuracy: 0.001)
        XCTAssertNil(CheckInMath.fatMassKg(body(["omron.fatPct": 30])))
    }

    func testTapeRatios() {
        let b = body(["tape.waistCm": 100, "tape.hipsCm": 104, "tape.neckCm": 40,
                      "tape.bicepsRCm": 32, "tape.bicepsLCm": 34])
        XCTAssertEqual(CheckInMath.waistToHeight(b, heightCm: 180)!, 0.5556, accuracy: 0.001)
        XCTAssertNil(CheckInMath.waistToHeight(b, heightCm: 0))
        XCTAssertEqual(CheckInMath.waistToHip(b)!, 0.9615, accuracy: 0.001)
        XCTAssertEqual(CheckInMath.bicepsGap(b)!, 2, accuracy: 0.001)
    }

    /// US Navy men's formula; reference value worked by hand (waist 100, neck 40, height 180).
    func testNavyBodyFat() {
        let b = body(["tape.waistCm": 100, "tape.neckCm": 40])
        XCTAssertEqual(CheckInMath.navyBodyFat(b, heightCm: 180)!, 25.2, accuracy: 0.1)
        XCTAssertNil(CheckInMath.navyBodyFat(body(["tape.waistCm": 30, "tape.neckCm": 40]), heightCm: 180))
    }

    func testVisceralBand() {
        XCTAssertEqual(CheckInMath.visceralBand(9), "normal (1–9)")
        XCTAssertEqual(CheckInMath.visceralBand(10), "high (10–14)")
        XCTAssertEqual(CheckInMath.visceralBand(15), "very high (15+)")
    }

    /// The delta compares with the latest earlier check-in that has the field: a week where
    /// visceral was not read, or the tape skipped, does not blank it.
    func testPreviousSkipsMissingFields() {
        let day: TimeInterval = 86_400
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let a = CheckIn(takenAt: t0, body: body(["omron.visceral": 12, "tape.waistCm": 104]))
        let b = CheckIn(takenAt: t0 + 7 * day, body: body(["omron.weightKg": 92], notRead: ["omron.visceral"]))
        let c = CheckIn(takenAt: t0 + 14 * day, body: body(["omron.visceral": 11]))
        let all = [c, a, b]
        let prev = CheckInMath.previous({ $0.value("omron.visceral") }, before: c.takenAt, in: all, excluding: c.id)
        XCTAssertEqual(prev?.value, 12)
        XCTAssertEqual(prev?.date, t0)
        XCTAssertNil(CheckInMath.previous({ $0.value("omron.visceral") }, before: t0, in: all, excluding: nil))
        b.deletedAt = .now
        XCTAssertNil(CheckInMath.previous({ $0.value("omron.weightKg") }, before: c.takenAt, in: all, excluding: nil))
    }

    func testMetricTicksRoundTrip() {
        for m in Metric.all {
            for v in stride(from: m.range.lowerBound, through: m.range.upperBound, by: m.step * 7) {
                let t = m.ticks(v)
                XCTAssertEqual(m.ticks(m.value(ticks: t)), t, m.key)
            }
            XCTAssertEqual(m.ticks(m.range.upperBound + 50), m.tickRange.upperBound, m.key)
        }
    }

    func testBodyJSONMatchesServerShape() throws {
        let b = CheckInBody(fields: ["tape.waistCm": 101], notRead: ["omron.visceral"], armState: "relaxed", note: nil)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(b)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["fields", "notRead", "armState"])
        XCTAssertEqual(try JSONDecoder().decode(CheckInBody.self, from: JSONEncoder().encode(b)), b)
    }

    func testDraftBodyDropsNotReadWithValue() {
        var d = CheckInDraft()
        d.values["omron.visceral"] = 11
        d.notRead = ["omron.visceral", "omron.restingKcal"]
        d.note = "  "
        XCTAssertEqual(d.body.notRead, ["omron.restingKcal"])
        XCTAssertNil(d.body.note)
    }

    func testSchedule() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let sat = cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 9))!
        let sun = cal.date(byAdding: .day, value: 1, to: sat)!
        let fri = cal.date(byAdding: .day, value: -1, to: sat)!
        let nextSat = cal.startOfDay(for: cal.date(byAdding: .day, value: 7, to: sat)!)
        XCTAssertEqual(CheckInSchedule.state(lastCheckIn: nil, weekday: 7, now: sat, calendar: cal), .dueToday)
        XCTAssertEqual(CheckInSchedule.state(lastCheckIn: nil, weekday: 7, now: sun, calendar: cal), .overdue(days: 1))
        XCTAssertEqual(CheckInSchedule.state(lastCheckIn: sat, weekday: 7, now: sun, calendar: cal), .next(nextSat))
        // Friday counts for Saturday's week.
        XCTAssertEqual(CheckInSchedule.state(lastCheckIn: fri, weekday: 7, now: sat, calendar: cal), .next(nextSat))
    }
}
