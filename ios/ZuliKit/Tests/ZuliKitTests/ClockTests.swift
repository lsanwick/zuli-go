// Clock encoding tests; vectors are round-trips of the Go implementation's
// wire format (zuli/clock.go).
import Testing
import Foundation
@testable import ZuliKit

@Test func clockMarshalParseRoundTrip() throws {
    let c = ClockTime(year: 2026, month: 12, day: 11, weekday: 6,
                      hour: 9, minute: 8, second: 7)
    #expect(c.marshal() == [0x07, 0xEA, 12, 11, 6, 9, 8, 7])
    let back = try ClockTime(payload: Data(c.marshal()))
    #expect(back == c)
}

@Test func clockPayloadTooShort() {
    #expect(throws: ZuliError.self) {
        _ = try ClockTime(payload: Data([0x07, 0xD8, 12]))
    }
}

@Test func clockFromDateRoundTrip() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    // 2026-12-11 09:08:07 UTC is a Friday; wire weekday Friday = 6.
    let date = cal.date(from: DateComponents(year: 2026, month: 12, day: 11,
                                             hour: 9, minute: 8, second: 7))!
    let c = ClockTime(date: date, calendar: cal)
    #expect(c.year == 2026)
    #expect(c.month == 12)
    #expect(c.day == 11)
    #expect(c.weekday == 6)
    #expect((c.hour, c.minute, c.second) == (9, 8, 7))
    #expect(c.date(calendar: cal) == date)
}

@Test func clockSetPacketShape() {
    let c = ClockTime(year: 2026, month: 12, day: 11, weekday: 6,
                      hour: 9, minute: 8, second: 7)
    let p = clockSetPacket(c)
    #expect(p == Data([0x08] + c.marshal()))
    #expect(clockGetPacket() == Data([0x09]))
}
