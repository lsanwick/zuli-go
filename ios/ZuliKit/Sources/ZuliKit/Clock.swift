// Device clock: 8 wire bytes [yr_hi yr_lo mo day weekday hh mm ss], weekday
// Sunday = 1 … Saturday = 7. Port of zuli/clock.go (encoding only — device
// I/O lives in the BLE layer).
import Foundation

/// The device clock. The plug has no timezone awareness; it keeps whatever
/// it was last set to (or the factory default 2015-06-22 when unset).
public struct ClockTime: Equatable, Sendable {
    /// Big-endian u16 on the wire.
    public var year: UInt16
    public var month: UInt8
    public var day: UInt8
    /// Sunday = 1 … Saturday = 7 (matches Calendar/NSCalendar weekday).
    public var weekday: UInt8
    public var hour: UInt8
    public var minute: UInt8
    public var second: UInt8

    public init(year: UInt16, month: UInt8, day: UInt8, weekday: UInt8,
                hour: UInt8, minute: UInt8, second: UInt8) {
        self.year = year
        self.month = month
        self.day = day
        self.weekday = weekday
        self.hour = hour
        self.minute = minute
        self.second = second
    }

    /// Converts a local Date to the device clock encoding in the given
    /// calendar. Weekday uses Calendar's Sunday = 1 … Saturday = 7
    /// numbering, which matches the wire format directly.
    public init(date: Date, calendar: Calendar = .current) {
        let c = calendar.dateComponents([.year, .month, .day, .weekday,
                                         .hour, .minute, .second], from: date)
        self.init(year: UInt16(c.year ?? 2015),
                  month: UInt8(c.month ?? 1),
                  day: UInt8(c.day ?? 1),
                  weekday: UInt8(c.weekday ?? 1),
                  hour: UInt8(c.hour ?? 0),
                  minute: UInt8(c.minute ?? 0),
                  second: UInt8(c.second ?? 0))
    }

    /// Converts back to a Date in the given calendar (the plug's clock has
    /// no timezone; interpret it as local).
    public func date(calendar: Calendar = .current) -> Date? {
        var c = DateComponents()
        c.year = Int(year)
        c.month = Int(month)
        c.day = Int(day)
        c.hour = Int(hour)
        c.minute = Int(minute)
        c.second = Int(second)
        return calendar.date(from: c)
    }

    /// Renders the 8 wire bytes: [yr_hi yr_lo mo day weekday hh mm ss].
    public func marshal() -> [UInt8] {
        [UInt8(truncatingIfNeeded: year >> 8), UInt8(truncatingIfNeeded: year),
         month, day, weekday, hour, minute, second]
    }

    /// Decodes an 0x09 clock-response payload (8 bytes).
    public init(payload: Data) throws {
        guard payload.count >= 8 else { throw ZuliError.shortResponse(payload) }
        year = UInt16(payload[payload.startIndex]) << 8 | UInt16(payload[payload.startIndex + 1])
        month = payload[payload.startIndex + 2]
        day = payload[payload.startIndex + 3]
        weekday = payload[payload.startIndex + 4]
        hour = payload[payload.startIndex + 5]
        minute = payload[payload.startIndex + 6]
        second = payload[payload.startIndex + 7]
    }
}
