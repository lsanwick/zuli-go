import Foundation
import Observation
import ZuliKit
import ZuliKitBLE

/// Owns the scanner, the connected session, live readings and the
/// desired-state store; the views are a thin projection of this object.
@MainActor
@Observable
final class PlugController {
    enum ConnectionState: Equatable {
        case idle
        case connecting
        case syncing
        case connected
        case lost(String)
    }

    // Scanning -------------------------------------------------------------
    let scanner = ZuliScanner()
    private(set) var snapshot = ZuliScanner.Snapshot(plugs: [], state: .unknown)
    private(set) var isScanning = false
    private var scanTask: Task<Void, Never>?

    // Connection -----------------------------------------------------------
    private var session: ZuliPlugSession?
    private(set) var connectionState: ConnectionState = .idle
    private(set) var lastError: String?
    /// Human-readable connect stage ("Scanning for the plug…",
    /// "Connecting…", "Syncing…", …) for progress display and diagnosis.
    private(set) var connectPhase: String?
    private(set) var serial: String?

    // Live data ------------------------------------------------------------
    private(set) var reading: PlugReading?
    private(set) var power: PowerReading?
    private var pollTask: Task<Void, Never>?

    // Desired state ---------------------------------------------------------
    private let store: DesiredStore = UserDefaultsDesiredStore()
    private(set) var desired = DesiredState.defaultState
    private(set) var lastSync: SyncReport?

    // MARK: Scanning

    func startScanning() {
        guard connectionState == .idle else { return }
        scanTask?.cancel()
        isScanning = true
        scanner.start()
        scanTask = Task { [weak self] in
            guard let self else { return }
            for await snap in self.scanner.snapshots() {
                if Task.isCancelled { break }
                self.snapshot = snap
            }
        }
    }

    func stopScanning() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        scanner.stop()
    }

    // MARK: Connect / sync

    /// Stops scanning (one BLE client at a time), connects, reads the
    /// serial, loads the desired state for it and syncs.
    func connect(_ plug: DiscoveredPlug) async {
        guard connectionState == .idle else { return }
        stopScanning()
        lastError = nil
        connectionState = .connecting

        let newSession = ZuliPlugSession()
        session = newSession
        do {
            try await newSession.connect(peripheralID: plug.id) { [weak self] phase in
                Task { @MainActor in self?.connectPhase = phase }
            }
            connectPhase = "Reading serial…"
            let s = try await newSession.serial()
            serial = s
            desired = loadDesired(for: s)

            connectPhase = "Syncing…"
            connectionState = .syncing
            lastSync = try await ZuliSyncer().sync(newSession, desired: desired)

            connectPhase = nil
            connectionState = .connected
            startPolling(newSession)
        } catch {
            lastError = Self.describe(error)
            connectPhase = nil
            await newSession.disconnect()
            session = nil
            connectionState = .idle
        }
    }

    /// Clears the last error (e.g. when the user dismisses the alert).
    func clearError() {
        lastError = nil
    }

    func disconnect() async {
        pollTask?.cancel()
        pollTask = nil
        reading = nil
        power = nil
        if let session {
            await session.disconnect()
        }
        session = nil
        serial = nil
        reading = nil
        power = nil
        connectionState = .idle
        startScanning() // resume scanning automatically
    }

    /// Re-runs Sync against the stored desired state.
    func syncNow() async {
        guard let session else { return }
        lastError = nil
        connectionState = .syncing
        do {
            lastSync = try await ZuliSyncer().sync(session, desired: desired)
            connectionState = .connected
        } catch {
            lastError = Self.describe(error)
            connectionState = .connected
        }
    }

    // MARK: Commands

    func setOn(_ on: Bool) async {
        guard let session else { return }
        lastError = nil
        do {
            if on {
                try await session.on(brightness: desired.brightness)
            } else {
                try await session.off()
            }
            await refreshOnce()
        } catch {
            lastError = Self.describe(error)
        }
    }

    /// Writes configured brightness into the desired state and pushes it.
    func setConfiguredBrightness(_ value: Int) {
        desired.brightness = value
    }

    func setClockSync(_ value: Bool) {
        desired.clockSync = value
    }

    var canAddSchedule: Bool { desired.schedules.count < zuliMaxSchedules }

    func addSchedule(_ schedule: DesiredSchedule) {
        desired.schedules.append(schedule)
    }

    func removeSchedule(_ schedule: DesiredSchedule) {
        if let idx = desired.schedules.firstIndex(of: schedule) {
            desired.schedules.remove(at: idx)
        }
    }

    func updateSchedule(_ original: DesiredSchedule, with updated: DesiredSchedule) {
        if let idx = desired.schedules.firstIndex(of: original) {
            desired.schedules[idx] = updated
        }
    }

    func refreshOnce() async {
        guard let session else { return }
        do {
            reading = try await session.read()
            power = try await session.power()
        } catch {
            handlePollFailure(error)
        }
    }

    // MARK: Desired state persistence

    private func loadDesired(for serial: String) -> DesiredState {
        do {
            return try store.load(serial: serial)
        } catch is ZuliStateNotFoundError {
            return .defaultState
        } catch {
            lastError = Self.describe(error)
            return .defaultState
        }
    }

    /// Validates + stores the desired state, then syncs it to the plug.
    func saveDesired() async throws {
        guard let serial else { throw ZuliStateNotFoundError(serial: "?") }
        try store.save(serial: serial, state: desired)
        await syncNow()
    }

    // MARK: Private

    private func startPolling(_ session: ZuliPlugSession) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refreshOnce()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func handlePollFailure(_ error: Error) {
        pollTask?.cancel()
        pollTask = nil
        connectionState = .lost(Self.describe(error))
    }

    static func describe(_ error: Error) -> String {
        if let e = error as? any LocalizedError, let d = e.errorDescription { return d }
        return String(describing: error)
    }
}