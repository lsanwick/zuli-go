import Foundation
import Observation
import ZuliKit
import ZuliKitBLE

/// One plug the app knows about, with its own long-lived BLE session.
///
/// The hub connects every plug it finds and keeps the link up, so opening a
/// plug, toggling it or changing its settings never waits on a connect
/// cycle. Controls update optimistically and roll back if the plug rejects
/// the command.
@MainActor
@Observable
final class PlugModel: Identifiable {
    enum Link: Equatable {
        case idle
        case connecting(String)
        case connected
        case lost(String)
    }

    /// Read-mostly device facts, loaded after connect (best-effort).
    struct DeviceInfo: Equatable {
        var firmware: String?
        var mode: ZuliMode?
        var clock: Date?
    }

    /// CoreBluetooth peripheral identifier.
    let id: UUID
    /// Latest advertisement (only arrives while the plug is disconnected).
    var advertisement: AdvertData
    var lastSeen: Date

    private(set) var link: Link = .idle
    private(set) var serial: String?
    private(set) var reading: PlugReading?
    private(set) var power: PowerReading?
    /// Live link signal (dBm) while connected; nil falls back to the
    /// advertisement's RSSI.
    private(set) var liveRSSI: Int?
    private(set) var deviceInfo = DeviceInfo()
    /// Last command/sync error; links that drop show in `link` instead.
    var lastError: String?

    private(set) var desired = DesiredState.defaultState
    private var savedDesired = DesiredState.defaultState
    private(set) var isSyncing = false
    /// A sync was asked for while one was running; run again after it.
    @ObservationIgnored private var resyncRequested = false
    /// Set while the plug is in a group that has schedules: those go to the
    /// plug instead of its own (which stay saved for when it leaves).
    private(set) var groupSchedules: GroupSchedules?
    private(set) var lastSync: SyncReport?
    /// Increments on every user command the plug accepted — drives haptics.
    private(set) var commandTick = 0

    /// True while the plug's detail screen is open: poll faster.
    var isFocused = false {
        didSet { if isFocused && !oldValue { Task { await refresh() } } }
    }

    /// A made-up plug from demo mode: commands change it locally and it
    /// never touches Bluetooth.
    @ObservationIgnored private(set) var isDemo = false
    @ObservationIgnored private var demoWatts = 0.0

    /// Not connected and no advertisement for a while: the plug is out of
    /// range, unplugged, or connected to another client. Kept up to date by
    /// the hub (`updateReachability`).
    private(set) var isOutOfRange = false

    /// How long without an advertisement before a plug counts as out of
    /// range (a disconnected plug advertises several times a second).
    static let outOfRangeAfter: TimeInterval = 20

    func updateReachability(now: Date = .now) {
        let out: Bool
        switch link {
        case .connected, .connecting: out = false
        case .idle, .lost: out = now.timeIntervalSince(lastSeen) > Self.outOfRangeAfter
        }
        if out != isOutOfRange { isOutOfRange = out }
    }

    /// For a plug restored from an earlier session: don't dial it until it
    /// advertises again, and show it as out of range until then.
    func markRestored() {
        lostAt = .now
        isOutOfRange = true
    }

    /// "seen 3 hours ago"
    var lastSeenText: String {
        lastSeen == .distantPast ? "never seen" : "seen " + lastSeen.formatted(.relative(presentation: .named))
    }

    /// Reconnect backoff, reset by a successful connect.
    private(set) var failures = 0
    private(set) var retryAfter: Date = .distantPast
    /// When the link last dropped or a dial failed. A disconnected plug in
    /// range advertises, so we only redial once it has been seen since —
    /// out-of-range plugs then don't hold up the dial queue.
    private(set) var lostAt: Date = .distantPast

    @ObservationIgnored private var session: ZuliPlugSession?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private let store: DesiredStore
    @ObservationIgnored private let names: PlugLabelStore
    /// Called when the link drops, so the hub can schedule a reconnect.
    @ObservationIgnored var onLinkLost: (() -> Void)?

    /// User-chosen name and SF Symbol, keyed by serial. Stored (observed)
    /// copies of the label store so the list redraws when they change.
    private(set) var customName: String = ""
    private(set) var icon: String = PlugIcon.defaultSymbol

    init(plug: DiscoveredPlug, store: DesiredStore, names: PlugLabelStore) {
        id = plug.id
        advertisement = plug.advertisement
        lastSeen = plug.lastSeen
        self.store = store
        self.names = names
        serial = names.serial(for: plug.id)
        loadLabels()
    }

    // MARK: Presentation

    var name: String {
        if !customName.isEmpty { return customName }
        return advertisement.name.isEmpty ? zuliAdvertisedName : advertisement.name
    }

    /// Labels can only be stored once the serial is known (first connect).
    var canEditLabels: Bool { serial != nil }

    func rename(to newName: String) {
        guard let serial else { return }
        names.setName(newName, for: serial)
        customName = names.name(for: serial) ?? ""
    }

    func setIcon(_ symbol: String) {
        guard let serial else { return }
        names.setIcon(symbol, for: serial)
        icon = symbol
    }

    private func loadLabels() {
        guard let serial else { return }
        customName = names.name(for: serial) ?? ""
        icon = names.icon(for: serial) ?? PlugIcon.defaultSymbol
    }

    var isConnected: Bool { link == .connected }

    /// On/off as best known: live reading when connected, else advert.
    var isOn: Bool {
        if let reading { return reading.on }
        return advertisement.available && advertisement.brightness > 0
    }

    /// Best-known signal strength in dBm.
    var rssi: Int? {
        if let liveRSSI { return liveRSSI }
        let r = advertisement.rssi
        // 127 is CoreBluetooth's "unavailable"; 0 means never measured.
        return (r == 0 || r >= 127) ? nil : r
    }

    var brightness: Int {
        if let reading { return Int(reading.currentBrightness) }
        return advertisement.brightness
    }

    /// Power draw for the list, e.g. "42.1 W" (nil until measured).
    var wattsText: String? {
        guard isConnected, let power else { return nil }
        return Self.formatWatts(power.powerMW)
    }

    static func formatWatts(_ milliwatts: UInt32) -> String {
        formatPower(milliwatts: milliwatts)
    }

    var statusText: String {
        switch link {
        case .connected:
            if reading == nil { return "Connected" }
            return isOn ? "On · \(brightness)%" : "Off"

        case .connecting(let phase): return phase
        case .lost:
            return isOutOfRange ? "Out of range · \(lastSeenText)" : "Reconnecting…"
        case .idle:
            if isOutOfRange { return "Out of range · \(lastSeenText)" }
            if advertisement.available { return isOn ? "On · \(brightness)%" : "Off" }
            return "Not connected"
        }
    }

    // MARK: Connection

    /// Connects, learns the serial, loads (or adopts) the desired state and
    /// starts polling. Sync runs afterwards in the background, so controls
    /// are usable as soon as the link is up.
    func connect() async {
        if isDemo { return }
        if case .connecting = link { return }
        guard link != .connected else { return }
        link = .connecting("Connecting…")
        lastError = nil
        let s = ZuliPlugSession()
        session = s
        do {
            try await s.connect(peripheralID: id, onPhase: { [weak self] phase in
                Task { @MainActor in
                    guard let self, case .connecting = self.link else { return }
                    self.link = .connecting(phase)
                }
            }, connectTimeout: 10, retries: 2)
            let serial = try await s.serial()
            self.serial = serial
            names.remember(peripheral: id, serial: serial)
            loadLabels()
            link = .connected
            lastSeen = .now
            isOutOfRange = false
            failures = 0
            startPolling()
            Task { await self.afterConnect(serial: serial) }
        } catch {
            await s.disconnect()
            if session === s { session = nil }
            markLost(PlugHub.describe(error))
        }
    }

    /// Releases the link (app backgrounded or plug forgotten).
    func disconnect() async {
        if isDemo { return }
        pollTask?.cancel()
        pollTask = nil
        if let session { await session.disconnect() }
        session = nil
        reading = nil
        power = nil
        liveRSSI = nil
        isSyncing = false
        lostAt = .now
        link = .idle
    }

    /// Whether the hub should dial this plug now.
    var wantsConnect: Bool {
        if isDemo { return false }
        switch link {
        case .idle, .lost: return Date.now >= retryAfter && lastSeen > lostAt
        default: return false
        }
    }

    /// Asks for an immediate reconnect, skipping the backoff and the
    /// "seen since" rule.
    func clearBackoff() {
        retryAfter = .distantPast
        lostAt = .distantPast
    }

    private func markLost(_ reason: String) {
        liveRSSI = nil
        pollTask?.cancel()
        pollTask = nil
        reading = nil
        power = nil
        isSyncing = false
        failures += 1
        // 1, 2, 4, 8, 16, 30, 30 … seconds.
        let delay = min(30, pow(2, Double(failures - 1)))
        retryAfter = .now + delay
        lostAt = .now
        link = .lost(reason)
        let s = session
        session = nil
        Task { await s?.disconnect() }
        onLinkLost?()
    }

    private func afterConnect(serial: String) async {
        await loadDesiredOrAdopt(serial: serial)
        await sync()
        await loadDeviceInfo()
    }

    private func loadDesiredOrAdopt(serial: String) async {
        do {
            savedDesired = try store.load(serial: serial)
            desired = savedDesired
            return
        } catch is ZuliStateNotFoundError {
            // First time: adopt whatever the plug has instead of overwriting
            // it with defaults.
        } catch {
            lastError = PlugHub.describe(error)
        }
        guard let session else { return }
        do {
            let records = try await session.schedules()
            let bright = try await session.configuredBrightness()
            let adopted = DesiredState.adopting(records: records, brightness: bright)
            try store.save(serial: serial, state: adopted)
            savedDesired = adopted
            desired = adopted
        } catch {
            handle(error)
        }
    }

    // MARK: Sync

    /// Reconciles the plug with the saved desired state (repairs schedules
    /// and clock after a power loss).
    func sync() async {
        guard session != nil, link == .connected else { return }
        guard !isSyncing else {
            resyncRequested = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }
        repeat {
            resyncRequested = false
            guard let session, link == .connected else { return }
            do {
                // The plug clock counts whole seconds; anything more than
                // that is real drift, so fix it.
                lastSync = try await ZuliSyncer(clockTolerance: 1.5).sync(session, desired: syncTarget)
            } catch {
                handle(error)
                return
            }
        } while resyncRequested
    }

    /// What sync puts on the plug: the saved state, with the group's
    /// schedules in place of the plug's own when it has any.
    var syncTarget: DesiredState {
        var state = savedDesired
        // Always keep the plug clock on the phone's time (no setting).
        state.clockSync = true
        if let groupSchedules { state.schedules = groupSchedules.schedules }
        return state
    }

    /// Schedules in effect on the plug (the group's, or its own).
    var effectiveScheduleCount: Int {
        groupSchedules.map { DesiredState(schedules: $0.schedules, brightness: 100, clockSync: true).scheduleItems.count }
            ?? savedDesired.scheduleItems.count
    }

    /// The plug's own saved schedules, for showing while a group's apply.
    var ownScheduleCount: Int { savedDesired.scheduleItems.count }

    /// Set by the group store. Syncs when the schedules to put on the plug
    /// change.
    func setGroupSchedules(_ value: GroupSchedules?) {
        guard value != groupSchedules else { return }
        let changed = value?.schedules != groupSchedules?.schedules
        groupSchedules = value
        if changed { Task { await sync() } }
    }

    // MARK: Commands (optimistic)

    func setOn(_ on: Bool) async {
        if isDemo, link == .connected { demoSetOn(on); return }
        guard let session, link == .connected else { return }
        let before = reading
        let target = savedDesired.brightness
        let level = UInt8(max(1, target))
        if var r = reading {
            r.on = on
            r.currentBrightness = on ? level : 0
            reading = r
        } else {
            reading = PlugReading(on: on, currentBrightness: on ? level : 0,
                                  configuredBrightness: UInt8(target))
        }
        do {
            if on {
                try await session.on(brightness: target)
            } else {
                try await session.off()
            }
            commandTick += 1
        } catch {
            reading = before
            handle(error)
        }
    }

    /// Commits a brightness from the slider: saves it as the configured
    /// brightness (used by ON and schedules), pushes it, and dims a plug that
    /// is on right away.
    func applyBrightness(_ value: Int) async {
        let value = min(100, max(1, value))
        desired.brightness = value
        savedDesired.brightness = value
        persist(savedDesired)
        if isDemo {
            if var r = reading {
                r.configuredBrightness = UInt8(value)
                if r.on { r.currentBrightness = UInt8(value) }
                reading = r
            }
            commandTick += 1
            return
        }
        guard let session, link == .connected else { return }
        let wasOn = reading?.on == true
        if wasOn, var r = reading {
            r.currentBrightness = UInt8(value)
            reading = r
        }
        do {
            if wasOn { try await session.on(brightness: value) }
            try await session.setConfiguredBrightness(value)
            commandTick += 1
        } catch {
            handle(error)
        }
    }

    func setMode(_ mode: ZuliMode) async {
        if isDemo {
            deviceInfo.mode = mode
            commandTick += 1
            return
        }
        guard let session, link == .connected else { return }
        let before = deviceInfo.mode
        deviceInfo.mode = mode
        do {
            try await session.setMode(mode)
            commandTick += 1
        } catch {
            deviceInfo.mode = before
            handle(error)
        }
    }

    // MARK: Desired-state editing (settings screen)

    func setConfiguredBrightness(_ value: Int) { desired.brightness = value }
    var hasUnsavedChanges: Bool { desired != savedDesired }

    /// Schedules grouped as on/off pairs and singles.
    var scheduleItems: [ScheduleItem] { desired.scheduleItems }
    var freeScheduleSlots: Int { desired.freeScheduleSlots }

    /// Replaces a schedule item's records (append when `item` is nil,
    /// delete with no records).
    func replaceSchedule(_ item: ScheduleItem?, with records: [DesiredSchedule]) {
        desired.replace(item, with: records)
    }

    func discardDesiredEdits() {
        desired = savedDesired
    }

    /// Validates and saves on the phone immediately, then syncs to the plug
    /// in the background (progress and errors show on the plug screen).
    func saveDesired() throws {
        guard serial != nil else { throw ZuliBLEError.notConnected }
        try desired.validate()
        desired.updatedAt = .now
        persist(desired)
        savedDesired = desired
        Task { await sync() }
    }

    // MARK: Polling

    func refresh() async {
        guard let session, link == .connected else { return }
        do {
            reading = try await session.read()
            power = try await session.power()
            // Signal is cheap and not a plug command; failures are ignored.
            if let r = try? await session.signalStrength() { liveRSSI = r }
            // A connected plug doesn't advertise; the link counts as seen.
            if Date.now.timeIntervalSince(lastSeen) > 10 { lastSeen = .now }
        } catch {
            handle(error)
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                // Fast while the user is looking at the plug; a light
                // heartbeat otherwise, which also notices dropped links.
                let interval: Duration = self.isFocused ? .milliseconds(1500) : .seconds(5)
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func loadDeviceInfo() async {
        guard let session, link == .connected else { return }
        var info = DeviceInfo()
        info.firmware = try? await session.version()
        info.mode = try? await session.mode()
        info.clock = (try? await session.clock())?.date()
        deviceInfo = info
    }

    // MARK: Errors

    private func handle(_ error: Error) {
        if PlugHub.isLinkFailure(error) {
            markLost(PlugHub.describe(error))
        } else {
            lastError = PlugHub.describe(error)
        }
    }

    private func persist(_ state: DesiredState) {
        guard let serial else { return }
        do {
            try store.save(serial: serial, state: state)
        } catch {
            lastError = PlugHub.describe(error)
        }
    }
}

extension PlugModel {
    /// Demo plugs switch instantly, with a made-up draw while on.
    private func demoSetOn(_ on: Bool) {
        let level = reading?.configuredBrightness ?? 100
        reading = PlugReading(on: on, currentBrightness: on ? level : 0, configuredBrightness: level)
        power = try? parsePower(Data([0x20, 0x00] + Self.powerBytes(on ? demoWatts : 0)))
        commandTick += 1
    }

    /// Fills in a made-up connected plug for demo mode (also used for UI
    /// work in the simulator, which has no Bluetooth).
    func populateDemo(serial: String, name: String, icon: String, on: Bool,
                       brightness: Int, watts: Double, rssi: Int, desired: DesiredState) {
        self.serial = serial
        customName = name
        self.icon = icon
        isDemo = true
        demoWatts = watts > 0 ? watts : 9.5
        link = .connected
        reading = PlugReading(on: on, currentBrightness: on ? UInt8(brightness) : 0,
                              configuredBrightness: UInt8(brightness))
        power = (try? parsePower(Data([0x20, 0x00] + Self.powerBytes(watts))))
        liveRSSI = rssi
        self.desired = desired
        savedDesired = desired
        deviceInfo = DeviceInfo(firmware: "0.9.5.0", mode: .dimmable, clock: .now)
        lastSync = SyncReport()
    }

    func populateDemoOffline(serial: String, name: String, icon: String, lastSeen: Date) {
        isDemo = true
        self.serial = serial
        customName = name
        self.icon = icon
        self.lastSeen = lastSeen
        markRestored()
    }

    private static func powerBytes(_ watts: Double) -> [UInt8] {
        // Layout per parsePower: mA (u16 BE), mW (u24 BE), pf×1000 (u16 BE).
        let mw = UInt32(watts * 1000)
        let ma = UInt16(min(65535, watts / 120 * 1000))
        return [UInt8(ma >> 8), UInt8(ma & 0xff),
                UInt8((mw >> 16) & 0xff), UInt8((mw >> 8) & 0xff), UInt8(mw & 0xff),
                0x03, 0xae]
    }
}

/// A group's schedules, as they apply to one of its plugs.
struct GroupSchedules: Equatable {
    var groupName: String
    var schedules: [DesiredSchedule]
}
