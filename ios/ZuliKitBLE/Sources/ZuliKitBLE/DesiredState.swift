import Foundation
import ZuliKit

/// Desired-state storage: the app-side source of truth for schedules, clock
/// policy and configured brightness (port of `zuli/state.go`). The plug
/// forgets everything on power loss, so this is what gets re-synced
/// (see `ZuliSyncer`).

/// No state is stored for the requested serial.
public struct ZuliStateNotFoundError: Error, Equatable {
    public let serial: String
    public init(serial: String) { self.serial = serial }
}

/// What a scheduled command does (mirrors `zuli.Action`).
public enum DesiredAction: String, Codable, Equatable, Sendable {
    case on
    case off

    var wireAction: ScheduleAction {
        self == .off ? .off : .on
    }
}

/// A desired timer in human-friendly form. `weekdays` is Monday-first
/// (index 0 = Monday), matching the Go store's JSON.
public struct DesiredSchedule: Codable, Equatable, Sendable {
    public var action: DesiredAction
    public var hour: Int
    public var minute: Int
    public var second: Int
    /// Monday-first weekday flags, 7 entries.
    public var weekdays: [Bool]
    public var enabled: Bool

    public init(action: DesiredAction, hour: Int, minute: Int, second: Int,
                weekdays: [Bool], enabled: Bool) {
        self.action = action
        self.hour = hour
        self.minute = minute
        self.second = second
        self.weekdays = weekdays
        self.enabled = enabled
    }

    /// Every-day convenience initializer.
    public init(action: DesiredAction, hour: Int, minute: Int, second: Int = 0,
                enabled: Bool = true) {
        self.init(action: action, hour: hour, minute: minute, second: second,
                  weekdays: Array(repeating: true, count: 7), enabled: enabled)
    }

    /// Every weekday selected.
    public var allWeekdays: Bool { weekdays.allSatisfy { $0 } }

    /// Validates field ranges (mirrors Go `Schedule.Validate`).
    public func validate() throws {
        guard weekdays.count == 7 else {
            throw ZuliStateValidationError.weekdayCount(weekdays.count)
        }
        guard (0...23).contains(hour), (0...59).contains(minute),
              (0...59).contains(second) else {
            throw ZuliStateValidationError.timeOutOfRange(hour, minute, second)
        }
    }

    /// Converts to the device wire record (mirrors Go `Schedule.Record`).
    public func record() throws -> ScheduleRecord {
        try validate()
        var mask: UInt8 = 0
        // Wire bitmask is Sunday-first (bit 0 = Sunday); DesiredSchedule is
        // Monday-first.
        for (index, day) in weekdays.enumerated() where day {
            mask |= 1 << ((index + 1) % 7)
        }
        return ScheduleRecord(action: action.wireAction,
                              hour: UInt8(hour), minute: UInt8(minute),
                              second: UInt8(second),
                              weekdays: mask, enabled: enabled)
    }
}

/// Validation failure in a DesiredState (mirrors Go `Validate` errors).
public enum ZuliStateValidationError: Error, Equatable {
    case tooManySchedules(Int)
    case brightnessOutOfRange(Int)
    case weekdayCount(Int)
    case timeOutOfRange(Int, Int, Int)

    public var errorDescription: String? {
        switch self {
        case .tooManySchedules(let n):
            return "\(n) schedules exceeds device maximum \(zuliMaxSchedules)"
        case .brightnessOutOfRange(let b):
            return "brightness \(b) out of range"
        case .weekdayCount(let n):
            return "weekday list has \(n) entries (want 7)"
        case .timeOutOfRange(let h, let m, let s):
            return String(format: "schedule time %02d:%02d:%02d out of range", h, m, s)
        }
    }
}

/// Everything an app wants a plug to remember (mirrors Go `DesiredState`).
public struct DesiredState: Codable, Equatable, Sendable {
    public var schedules: [DesiredSchedule]
    /// Configured brightness for plain ON, 0–100.
    public var brightness: Int
    /// When true, sync pushes the current local time to the plug.
    public var clockSync: Bool
    public var updatedAt: Date

    public init(schedules: [DesiredSchedule], brightness: Int,
                clockSync: Bool, updatedAt: Date = .now) {
        self.schedules = schedules
        self.brightness = brightness
        self.clockSync = clockSync
        self.updatedAt = updatedAt
    }

    /// Starting point: every-day 8:00 off, brightness 100, clock sync on
    /// (mirrors Go `DefaultState`).
    public static var defaultState: DesiredState {
        DesiredState(schedules: [DesiredSchedule(action: .off, hour: 8, minute: 0)],
                     brightness: 100, clockSync: true)
    }

    /// Validates the whole state (mirrors Go `DesiredState.Validate`).
    public func validate() throws {
        guard schedules.count <= zuliMaxSchedules else {
            throw ZuliStateValidationError.tooManySchedules(schedules.count)
        }
        guard (0...100).contains(brightness) else {
            throw ZuliStateValidationError.brightnessOutOfRange(brightness)
        }
        for s in schedules { try s.validate() }
    }
}

/// Persists DesiredState per device serial (mirrors Go `Store`).
public protocol DesiredStore: Sendable {
    /// Returns the state stored for `serial`, or throws
    /// `ZuliStateNotFoundError`.
    func load(serial: String) throws -> DesiredState
    /// Stores the state for `serial`, overwriting any previous value.
    func save(serial: String, state: DesiredState) throws
    /// Removes the state for `serial`. Missing serial is not an error.
    func delete(serial: String) throws
    /// Serials with stored state, sorted.
    func list() throws -> [String]
}

/// UserDefaults-backed DesiredStore (one JSON blob per serial).
public final class UserDefaultsDesiredStore: DesiredStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let prefix: String

    public init(defaults: UserDefaults = .standard, prefix: String = "zuli.desired.") {
        self.defaults = defaults
        self.prefix = prefix
    }

    public func load(serial: String) throws -> DesiredState {
        guard let data = defaults.data(forKey: prefix + serial) else {
            throw ZuliStateNotFoundError(serial: serial)
        }
        do {
            return try JSONDecoder().decode(DesiredState.self, from: data)
        } catch {
            throw ZuliStateStoreError.parse(serial: serial, reason: String(describing: error))
        }
    }

    public func save(serial: String, state: DesiredState) throws {
        try state.validate()
        var copy = state
        copy.updatedAt = .now
        let data = try JSONEncoder().encode(copy)
        defaults.set(data, forKey: prefix + serial)
    }

    public func delete(serial: String) throws {
        defaults.removeObject(forKey: prefix + serial)
    }

    public func list() throws -> [String] {
        defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
            .sorted()
    }
}

/// Store-level failures (parse errors).
public enum ZuliStateStoreError: Error, Equatable {
    case parse(serial: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .parse(let serial, let reason):
            return "could not parse stored state for \(serial): \(reason)"
        }
    }
}
// MARK: - Adopting device state

extension DesiredSchedule {
    /// Converts a device record back to human-friendly form (inverse of
    /// `record()`): Sunday-first wire bit `(i+1) % 7` → Monday-first index i.
    public init(record r: ScheduleRecord) {
        let days = (0..<7).map { i in r.weekdays & (1 << ((i + 1) % 7)) != 0 }
        self.init(action: r.action == .off ? .off : .on,
                  hour: Int(r.hour), minute: Int(r.minute), second: Int(r.second),
                  weekdays: days, enabled: r.enabled)
    }
}

extension DesiredState {
    /// Desired state that matches what the plug already has — used the first
    /// time the app sees a plug, so syncing doesn't wipe schedules that were
    /// set by another client.
    public static func adopting(records: [ScheduleRecord], brightness: Int,
                                clockSync: Bool = true) -> DesiredState {
        DesiredState(schedules: pairedScheduleOrder(records.prefix(zuliMaxSchedules).map(DesiredSchedule.init(record:))),
                     brightness: min(100, max(0, brightness)),
                     clockSync: clockSync)
    }
}

// MARK: - On/off pairs

/// How schedules are shown and edited. The device only stores single
/// on-or-off timers, so a "turn on at X, off at Y" schedule is two records:
/// an `on` immediately followed by an `off` in the list (same convention as
/// the web UI's ScheduleEditor). Anything else stands alone.
public enum ScheduleItem: Equatable, Sendable {
    case pair(on: Int, off: Int)
    case single(Int)

    /// Indices into `DesiredState.schedules`, ascending.
    public var indices: [Int] {
        switch self {
        case .pair(let on, let off): [on, off]
        case .single(let i): [i]
        }
    }
}

extension DesiredState {
    /// Groups the flat schedule list into pairs and singles, in order.
    public var scheduleItems: [ScheduleItem] {
        var items: [ScheduleItem] = []
        var i = 0
        while i < schedules.count {
            if schedules[i].action == .on, i + 1 < schedules.count, schedules[i + 1].action == .off {
                items.append(.pair(on: i, off: i + 1))
                i += 2
            } else {
                items.append(.single(i))
                i += 1
            }
        }
        return items
    }

    /// Replaces the records of `item` (or appends, when nil) with `records`,
    /// keeping them adjacent so a pair stays a pair.
    public mutating func replace(_ item: ScheduleItem?, with records: [DesiredSchedule]) {
        guard let item else {
            schedules.append(contentsOf: records)
            return
        }
        let idx = item.indices.filter { schedules.indices.contains($0) }
        guard let first = idx.first else { return }
        for i in idx.reversed() { schedules.remove(at: i) }
        schedules.insert(contentsOf: records, at: first)
    }

    /// Free record slots on the device (a pair uses two).
    public var freeScheduleSlots: Int { max(0, zuliMaxSchedules - schedules.count) }
}

/// Monday-first day flags moved forward by `days` (Monday → Tuesday for 1).
public func shiftedWeekdays(_ days: [Bool], by shift: Int = 1) -> [Bool] {
    guard days.count == 7 else { return days }
    var out = Array(repeating: false, count: 7)
    for (i, on) in days.enumerated() where on {
        out[((i + shift) % 7 + 7) % 7] = true
    }
    return out
}

extension DesiredSchedule {
    var secondOfDay: Int { hour * 3600 + minute * 60 + second }

    /// The two records for "on at `start`, off at `end`" on `days`. When the
    /// end is not after the start the window runs overnight, so the off
    /// timer fires on the following days.
    public static func pair(startHour: Int, startMinute: Int, endHour: Int, endMinute: Int,
                            days: [Bool], enabled: Bool) -> [DesiredSchedule] {
        let on = DesiredSchedule(action: .on, hour: startHour, minute: startMinute, second: 0,
                                 weekdays: days, enabled: enabled)
        var off = DesiredSchedule(action: .off, hour: endHour, minute: endMinute, second: 0,
                                  weekdays: days, enabled: enabled)
        if off.secondOfDay <= on.secondOfDay { off.weekdays = shiftedWeekdays(days) }
        return [on, off]
    }

    /// Whether `off` (after this `on`) ends the window on the next day.
    public func endsNextDay(_ off: DesiredSchedule) -> Bool {
        off.secondOfDay <= secondOfDay
    }
}

/// Reorders schedules so matching on/off timers sit next to each other and
/// read as pairs. An `on` and an `off` can pair when they share the enabled
/// flag and days (the off's days shifted by one for overnight windows); the closest such pairs (shortest on-to-off gap, wrapping
/// past midnight) are matched first. Pairs come first, ordered by on time,
/// then unmatched timers. Used when adopting a plug's records, whose stored
/// order is arbitrary.
public func pairedScheduleOrder(_ schedules: [DesiredSchedule]) -> [DesiredSchedule] {
    func seconds(_ s: DesiredSchedule) -> Int { s.hour * 3600 + s.minute * 60 + s.second }
    let ons = schedules.indices.filter { schedules[$0].action == .on }
    let offs = schedules.indices.filter { schedules[$0].action == .off }
    var candidates: [(on: Int, off: Int, gap: Int)] = []
    for on in ons {
        for off in offs where schedules[off].enabled == schedules[on].enabled {
            // Same days, or (overnight) the following days.
            let a = schedules[on], b = schedules[off]
            let days = a.endsNextDay(b) ? shiftedWeekdays(a.weekdays) : a.weekdays
            guard b.weekdays == days || b.weekdays == a.weekdays else { continue }
            let gap = (seconds(schedules[off]) - seconds(schedules[on]) + 86_400) % 86_400
            candidates.append((on, off, gap))
        }
    }
    candidates.sort { ($0.gap, $0.on, $0.off) < ($1.gap, $1.on, $1.off) }
    var used = Set<Int>()
    var pairs: [(on: Int, off: Int)] = []
    for c in candidates where !used.contains(c.on) && !used.contains(c.off) {
        used.insert(c.on)
        used.insert(c.off)
        pairs.append((c.on, c.off))
    }
    pairs.sort { seconds(schedules[$0.on]) < seconds(schedules[$1.on]) }
    var out = pairs.flatMap { [schedules[$0.on], schedules[$0.off]] }
    out += schedules.indices.filter { !used.contains($0) }.map { schedules[$0] }
    return out
}
