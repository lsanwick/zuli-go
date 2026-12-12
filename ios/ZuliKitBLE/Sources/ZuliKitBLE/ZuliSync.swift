import Foundation
import ZuliKit

/// What a Sync run changed on the device (mirrors Go `SyncReport`).
public struct SyncReport: Equatable, Sendable {
    /// Schedule keys added.
    public var schedulesAdded: [String]
    /// Schedule keys removed.
    public var schedulesRemoved: [String]
    /// Whether the device clock was overwritten.
    public var clockSet: Bool
    /// -1 if brightness was unchanged, else the value written.
    public var brightnessSet: Int

    public init(schedulesAdded: [String] = [], schedulesRemoved: [String] = [],
                clockSet: Bool = false, brightnessSet: Int = -1) {
        self.schedulesAdded = schedulesAdded
        self.schedulesRemoved = schedulesRemoved
        self.clockSet = clockSet
        self.brightnessSet = brightnessSet
    }

    public var isEmpty: Bool {
        schedulesAdded.isEmpty && schedulesRemoved.isEmpty &&
            !clockSet && brightnessSet < 0
    }
}

/// Sync failure context (which repair step failed).
public enum ZuliSyncError: Error, Equatable {
    case readSchedules
    case remove(key: String, reason: String)
    case add(key: String, reason: String)
    case readClock
    case setClock(reason: String)
    case readBrightness
    case setBrightness(reason: String)

    public var errorDescription: String? {
        switch self {
        case .readSchedules: return "sync: read schedules"
        case .remove(let k, let r): return "sync: remove \(k): \(r)"
        case .add(let k, let r): return "sync: add \(k): \(r)"
        case .readClock: return "sync: read clock"
        case .setClock(let r): return "sync: set clock: \(r)"
        case .readBrightness: return "sync: read brightness"
        case .setBrightness(let r): return "sync: set brightness: \(r)"
        }
    }
}

extension ZuliSyncError: LocalizedError {}

/// Applies a DesiredState to a connected `ZuliPlugSession` (port of Go
/// `Syncer`). Idempotent: a second Sync with unchanged state is a no-op.
public struct ZuliSyncer: Sendable {
    /// How far the device clock may drift before sync overwrites it.
    /// Defaults to 5 s (mirrors Go `ClockTolerance`).
    public var clockTolerance: TimeInterval

    public init(clockTolerance: TimeInterval = 5) {
        self.clockTolerance = clockTolerance
    }

    /// Compares device state against `desired` and repairs differences.
    public func sync(_ session: ZuliPlugSession, desired: DesiredState) async throws -> SyncReport {
        try desired.validate()
        var report = SyncReport()

        // --- schedules: compare per-record keys, then repair ---
        var wantRecords: [ScheduleRecord] = []
        var wantKeys = Set<String>()
        for sch in desired.schedules {
            let rec = try sch.record()
            wantRecords.append(rec)
            wantKeys.insert(rec.key)
        }
        let haveRecords: [ScheduleRecord]
        do {
            haveRecords = try await session.schedules()
        } catch {
            throw ZuliSyncError.readSchedules
        }
        let haveKeys = Set(haveRecords.map(\.key))

        for rec in haveRecords where !wantKeys.contains(rec.key) {
            do {
                try await session.removeSchedule(rec)
            } catch {
                throw ZuliSyncError.remove(key: rec.key, reason: String(describing: error))
            }
            report.schedulesRemoved.append(rec.key)
        }
        for rec in wantRecords where !haveKeys.contains(rec.key) {
            do {
                try await session.addSchedule(rec)
            } catch {
                throw ZuliSyncError.add(key: rec.key, reason: String(describing: error))
            }
            report.schedulesAdded.append(rec.key)
        }

        // --- clock ---
        if desired.clockSync {
            let devClock: ClockTime
            do {
                devClock = try await session.clock()
            } catch {
                throw ZuliSyncError.readClock
            }
            let tol = clockTolerance == 0 ? 5 : clockTolerance
            let now = Date()
            let diff: TimeInterval
            if let deviceDate = devClock.date() {
                diff = now.timeIntervalSince(deviceDate)
            } else {
                diff = .infinity // undecodable clock: treat as drifted
            }
            if abs(diff) > tol {
                do {
                    try await session.setClock(ClockTime(date: now))
                } catch {
                    throw ZuliSyncError.setClock(reason: String(describing: error))
                }
                report.clockSet = true
            }
        }

        // --- configured brightness ---
        let haveBright: Int
        do {
            haveBright = try await session.configuredBrightness()
        } catch {
            throw ZuliSyncError.readBrightness
        }
        if haveBright != desired.brightness {
            do {
                try await session.setConfiguredBrightness(desired.brightness)
            } catch {
                throw ZuliSyncError.setBrightness(reason: String(describing: error))
            }
            report.brightnessSet = desired.brightness
        }

        return report
    }
}