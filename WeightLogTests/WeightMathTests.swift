import XCTest
@testable import WeightLog

final class WeightMathTests: XCTestCase {
    func testBMI() {
        XCTAssertEqual(WeightMath.bmi(kg: 90.1, heightCm: 183)!, 26.9, accuracy: 0.05)
        XCTAssertNil(WeightMath.bmi(kg: 90, heightCm: 0))
    }

    func testProgressLosing() {
        XCTAssertEqual(WeightMath.progress(startKg: 99.3, currentKg: 90.1, goalKg: 82)!, 0.53, accuracy: 0.01)
    }

    func testProgressClampsAndHandlesGaining() {
        XCTAssertEqual(WeightMath.progress(startKg: 100, currentKg: 105, goalKg: 90), 0)
        XCTAssertEqual(WeightMath.progress(startKg: 100, currentKg: 85, goalKg: 90), 1)
        XCTAssertEqual(WeightMath.progress(startKg: 60, currentKg: 65, goalKg: 70)!, 0.5, accuracy: 0.0001)
        XCTAssertNil(WeightMath.progress(startKg: 80, currentKg: 80, goalKg: 80))
    }

    func testTenthsRoundTripIsStableInBothUnits() {
        for unit in WeightUnit.allCases {
            for t in stride(from: unit.tenthsRange.lowerBound, through: unit.tenthsRange.upperBound, by: 7) {
                XCTAssertEqual(unit.tenths(fromKg: unit.kg(fromTenths: t)), t)
            }
        }
    }

    func testTenthsClampsToRange() {
        XCTAssertEqual(WeightUnit.metric.tenths(fromKg: 5), 200)
        XCTAssertEqual(WeightUnit.metric.tenths(fromKg: 500), 3000)
    }
}
