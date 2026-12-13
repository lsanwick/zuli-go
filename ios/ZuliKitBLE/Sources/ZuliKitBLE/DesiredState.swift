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
        DesiredState(schedules: records.prefix(zuliMaxSchedules).map(DesiredSchedule.init(record:)),
                     brightness: min(100, max(0, brightness)),
                     clockSync: clockSync)
    }
}
