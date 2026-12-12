// Schedule wire format: the 10-byte records stored on the plug, plus the
// Monday-first ⇄ Sunday-first bitmask helpers. Port of zuli/schedule.go
// (wire format and models only — device I/O lives in the BLE layer).
import Foundation

// MARK: - Actions

public enum ScheduleAction: UInt8, Equatable, Sendable {
    case on = 0x01
    case off = 0x02
}

/// Monday-first weekday index (0 = Monday … 6 = Sunday), matching zcs.py
/// and the Go representation.
public enum Weekday: Int, CaseIterable, Equatable, Sendable {
    case monday = 0, tuesday, wednesday, thursday, friday, saturday, sunday
}

// MARK: - Weekday bitmask conversion

/// Converts a Monday-first weekday set into the device's Sunday-first
/// bitmask (bit 0 = Sunday, `0x7f` = every day). zcs.py: shift = (i + 1) % 7
/// with i Monday-first.
public func weekdayBits(_ days: Set<Weekday>) -> UInt8 {
    var bits: UInt8 = 0
    for day in days {
        bits |= 1 << UInt8((day.rawValue + 1) % 7)
    }
    return bits
}

/// Converts a Sunday-first bitmask back to a Monday-first weekday set.
public func weekdaysMonday(_ mask: UInt8) -> Set<Weekday> {
    Set(Weekday.allCases.filter { mask & (1 << UInt8(($0.rawValue + 1) % 7)) != 0 })
}

// MARK: - ScheduleRecord

/// The on-wire schedule record (10 bytes):
///
///     [id=00, action, 00, 00, hh, mm, ss, weekdays, enabled, 00]
///
/// `weekdays` is a Sunday-first bitmask (bit 0 = Sunday); 0x7f = every day.
/// The device assigns the trailing schedule-id byte; treat the whole record
/// content (minus id/schedule-id) as the identity.
public struct ScheduleRecord: Equatable, Sendable {
    public var action: ScheduleAction
    public var hour: UInt8
    public var minute: UInt8
    public var second: UInt8
    /// Sunday-first bitmask.
    public var weekdays: UInt8
    public var enabled: Bool
    /// Assigned by the device; informational.
    public var scheduleID: UInt8

    public init(action: ScheduleAction, hour: UInt8, minute: UInt8, second: UInt8,
                weekdays: UInt8, enabled: Bool, scheduleID: UInt8 = 0) {
        self.action = action
        self.hour = hour
        self.minute = minute
        self.second = second
        self.weekdays = weekdays
        self.enabled = enabled
        self.scheduleID = scheduleID
    }

    /// Convenience init from a Monday-first weekday set.
    public init(action: ScheduleAction, hour: UInt8, minute: UInt8, second: UInt8 = 0,
                days: Set<Weekday>, enabled: Bool, scheduleID: UInt8 = 0) {
        self.init(action: action, hour: hour, minute: minute, second: second,
                  weekdays: weekdayBits(days), enabled: enabled, scheduleID: scheduleID)
    }

    /// Monday-first view of the weekday bitmask.
    public var days: Set<Weekday> { weekdaysMonday(weekdays) }

    /// Renders the record in wire order. The leading id byte is always 0 for
    /// adds; the trailing byte carries the device-assigned id.
    public func marshal() -> Data {
        let e: UInt8 = enabled ? 1 : 0
        return Data([0, action.rawValue, 0, 0, hour, minute, second,
                     weekdays, e, scheduleID])
    }

    /// Decodes a 10-byte wire record.
    public init(record raw: Data) throws {
        guard raw.count >= 10 else { throw ZuliError.invalidScheduleRecord(raw) }
        let b = raw[raw.startIndex]
        action = ScheduleAction(rawValue: b) ?? .off
        hour = raw[raw.startIndex + 4]
        minute = raw[raw.startIndex + 5]
        second = raw[raw.startIndex + 6]
        weekdays = raw[raw.startIndex + 7]
        enabled = raw[raw.startIndex + 8] == 1
        scheduleID = raw[raw.startIndex + 9]
    }

    /// Content identity of a record, excluding device-assigned identifiers.
    /// Two records with the same key describe the same schedule.
    public var key: String {
        String(format: "%02x-%02x:%02x:%02x-%02x-%d",
               action.rawValue, hour, minute, second, weekdays, enabled ? 1 : 0)
    }
}

// MARK: - ScheduleInfo & packets

/// Decoded 0x30 response: count of stored schedules, maximum capacity,
/// generation byte and an opaque content hash tail.
public struct ScheduleInfo: Equatable, Sendable {
    public var count: UInt8
    public var max: UInt8
    public var gen: UInt8
    /// Two-byte opaque content hash tail.
    public var tail: Data
}

/// Decodes a schedule-info response.
public func parseScheduleInfo(_ resp: Data) throws -> ScheduleInfo {
    try checkStatus(resp, "schedule info")
    guard resp.count >= 7 else { throw ZuliError.shortResponse(resp) }
    return ScheduleInfo(
        count: resp[resp.startIndex + 2],
        max: resp[resp.startIndex + 3],
        gen: resp[resp.startIndex + 4],
        tail: resp.subdata(in: (resp.startIndex + 5)..<(resp.startIndex + 7)))
}

/// Builds the schedule-add request: opcode + the full 10-byte record (its
/// leading id byte is 0 for adds — an extra byte is rejected with
/// BAD_LENGTH).
public func scheduleAddPacket(_ r: ScheduleRecord) -> Data {
    var p = Data([ZuliOpcode.scheduleAdd])
    p.append(r.marshal())
    return p
}

/// Builds a schedule-get request. Index is 1-based.
public func scheduleGetPacket(index: UInt8) -> Data {
    Data([ZuliOpcode.scheduleGet, index])
}

/// Builds the schedule-remove request: `34 00` + the record's content bytes
/// (action through weekdays). Matches by content, not index; a leading id
/// byte other than 0 is rejected by the device.
public func scheduleRemovePacket(_ r: ScheduleRecord) -> Data {
    Data([ZuliOpcode.scheduleRemove, 0, r.action.rawValue, 0, 0,
          r.hour, r.minute, r.second, r.weekdays])
}

/// Builds the remove-all request with its confirmation magic (0xb43c
/// big-endian).
public func scheduleRemoveAllPacket() -> Data {
    Data([ZuliOpcode.scheduleRemoveAll, 0xb4, 0x3c])
}

/// Builds the schedule-info request.
public func scheduleInfoPacket() -> Data {
    Data([ZuliOpcode.scheduleInfo, 0])
}
