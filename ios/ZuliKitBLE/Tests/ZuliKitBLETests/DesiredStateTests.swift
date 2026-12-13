import Foundation
import Testing
import ZuliKit
@testable import ZuliKitBLE

// MARK: - DesiredState / DesiredSchedule

@Test func scheduleRecordBitmaskMondayFirst() {
    // Go state_test.go vector: Mon+Thu → wire 0x12 (Sunday-first mask).
    var weekdays = [Bool](repeating: false, count: 7)
    weekdays[0] = true // Monday
    weekdays[3] = true // Thursday
    let rec = try! DesiredSchedule(action: .off, hour: 8, minute: 0, second: 0,
                                   weekdays: weekdays, enabled: true).record()
    #expect(rec.weekdays == 0x12)
    #expect(rec.action == .off)
}

@Test func scheduleRecordAllWeekdays() {
    let rec = try! DesiredSchedule(action: .on, hour: 7, minute: 30, second: 0,
                                   enabled: true).record()
    #expect(rec.weekdays == 0x7f)
    #expect(rec.action == .on)
}

@Test func scheduleValidationRejectsBadFields() {
    #expect(throws: ZuliStateValidationError.timeOutOfRange(24, 0, 0)) {
        try DesiredSchedule(action: .on, hour: 24, minute: 0, second: 0).validate()
    }
    #expect(throws: ZuliStateValidationError.weekdayCount(6)) {
        try DesiredSchedule(action: .on, hour: 1, minute: 0, second: 0,
                            weekdays: [true, true, true, true, true, true],
                            enabled: true).validate()
    }
}

@Test func desiredStateValidateRanges() throws {
    var st = DesiredState.defaultState
    #expect(st.brightness == 100)
    #expect(st.clockSync)
    try st.validate() // default state is valid

    st.brightness = 101
    #expect(throws: ZuliStateValidationError.brightnessOutOfRange(101)) {
        try st.validate()
    }

    st.brightness = 50
    st.schedules = Array(repeating: DesiredSchedule(action: .on, hour: 8, minute: 0),
                         count: zuliMaxSchedules + 1)
    #expect(throws: ZuliStateValidationError.tooManySchedules(zuliMaxSchedules + 1)) {
        try st.validate()
    }
}

// MARK: - UserDefaultsDesiredStore

@Test func storeRoundTripAndList() throws {
    let suite = UserDefaults(suiteName: "ZuliKitBLETests.\(UUID().uuidString)")!
    let store = UserDefaultsDesiredStore(defaults: suite)

    #expect(throws: ZuliStateNotFoundError.self) { try store.load(serial: "ZSP1") }

    var st = DesiredState.defaultState
    st.brightness = 42
    try store.save(serial: "ZSP1", state: st)
    try store.save(serial: "ZSP0", state: st)

    let loaded = try store.load(serial: "ZSP1")
    #expect(loaded.brightness == 42)
    #expect(loaded.schedules == st.schedules)
    #expect(loaded.clockSync == st.clockSync)
    #expect(try store.list() == ["ZSP0", "ZSP1"])

    try store.delete(serial: "ZSP1")
    #expect(throws: ZuliStateNotFoundError.self) { try store.load(serial: "ZSP1") }
    #expect(try store.list() == ["ZSP0"])

    // Deleting a missing serial is not an error.
    try store.delete(serial: "nope")
}

@Test func storeSaveRejectsInvalidState() {
    let suite = UserDefaults(suiteName: "ZuliKitBLETests.\(UUID().uuidString)")!
    let store = UserDefaultsDesiredStore(defaults: suite)
    var st = DesiredState.defaultState
    st.brightness = 500
    #expect(throws: ZuliStateValidationError.brightnessOutOfRange(500)) {
        try store.save(serial: "ZSP1", state: st)
    }
}

// MARK: - SyncReport

@Test func syncReportEmptySemantics() {
    #expect(SyncReport().isEmpty)
    #expect(!SyncReport(clockSet: true).isEmpty)
    #expect(!SyncReport(brightnessSet: 0).isEmpty)
    #expect(!SyncReport(schedulesAdded: ["k"]).isEmpty)
}

// MARK: - Scanner snapshot bookkeeping

@Test func scannerSnapshotStartsUnknown() {
    let scanner = ZuliScanner()
    let snap = scanner.currentSnapshot
    #expect(snap.state == .unknown)
    #expect(snap.plugs.isEmpty)
    #expect(!snap.isEmptyScanning)
}
@Test func desiredScheduleRoundTripsThroughRecord() throws {
    // Mon + Thu, the Go test vector (wire mask 0x12).
    var days = Array(repeating: false, count: 7)
    days[0] = true
    days[3] = true
    let s = DesiredSchedule(action: .on, hour: 7, minute: 30, second: 0, weekdays: days, enabled: false)
    let rec = try s.record()
    #expect(rec.weekdays == 0x12)
    #expect(DesiredSchedule(record: rec) == s)
}

@Test func adoptingClampsAndKeepsSchedules() throws {
    let rec = try DesiredSchedule(action: .off, hour: 22, minute: 0).record()
    let st = DesiredState.adopting(records: [rec], brightness: 140)
    #expect(st.brightness == 100)
    #expect(st.schedules.count == 1)
    #expect(st.schedules[0].allWeekdays)
    try st.validate()
}
