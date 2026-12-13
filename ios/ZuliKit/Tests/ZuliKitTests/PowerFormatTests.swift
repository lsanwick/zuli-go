import XCTest
@testable import ZuliKit

final class PowerFormatTests: XCTestCase {
    private func f(_ mw: UInt64, _ locale: String = "en_US") -> String {
        formatPower(milliwatts: mw, locale: Locale(identifier: locale))
    }

    func testLowValuesKeepTenths() {
        XCTAssertEqual(f(0), "0 W")
        XCTAssertEqual(f(20), "<0.1 W")
        XCTAssertEqual(f(50), "0.1 W")
        XCTAssertEqual(f(400), "0.4 W")
        XCTAssertEqual(f(6_400), "6.4 W")
        XCTAssertEqual(f(42_300), "42.3 W")
        XCTAssertEqual(f(99_940), "99.9 W")
    }

    func testHundredsAreWholeWatts() {
        XCTAssertEqual(f(99_960), "100 W")
        XCTAssertEqual(f(250_400), "250 W")
        XCTAssertEqual(f(999_400), "999 W")
    }

    func testKilowatts() {
        XCTAssertEqual(f(999_600), "1.00 kW")
        XCTAssertEqual(f(1_000_000), "1.00 kW")
        XCTAssertEqual(f(1_254_000), "1.25 kW")
        XCTAssertEqual(f(1_800_000), "1.80 kW")
        XCTAssertEqual(f(9_996_000), "10.0 kW")
        XCTAssertEqual(f(12_340_000), "12.3 kW")
    }

    func testLocaleDecimalSeparator() {
        XCTAssertEqual(f(42_300, "de_DE"), "42,3 W")
        XCTAssertEqual(f(1_254_000, "de_DE"), "1,25 kW")
    }
}
