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

@Test func scheduleItemsGroupAdjacentOnOff() {
    let st = DesiredState(schedules: [
        DesiredSchedule(action: .on, hour: 18, minute: 0),
        DesiredSchedule(action: .off, hour: 22, minute: 0),
        DesiredSchedule(action: .off, hour: 23, minute: 0),
        DesiredSchedule(action: .on, hour: 6, minute: 0),
    ], brightness: 100, clockSync: true)
    #expect(st.scheduleItems == [.pair(on: 0, off: 1), .single(2), .single(3)])
}

@Test func replaceKeepsPairAdjacentAndAppends() {
    var st = DesiredState(schedules: [
        DesiredSchedule(action: .off, hour: 23, minute: 0),
        DesiredSchedule(action: .on, hour: 18, minute: 0),
        DesiredSchedule(action: .off, hour: 22, minute: 0),
    ], brightness: 100, clockSync: true)
    // Turn the single into a pair.
    st.replace(.single(0), with: [DesiredSchedule(action: .on, hour: 7, minute: 0),
                                  DesiredSchedule(action: .off, hour: 8, minute: 0)])
    #expect(st.scheduleItems == [.pair(on: 0, off: 1), .pair(on: 2, off: 3)])
    // Turn a pair into a single.
    st.replace(.pair(on: 2, off: 3), with: [DesiredSchedule(action: .off, hour: 1, minute: 0)])
    #expect(st.schedules.count == 3)
    st.replace(nil, with: [DesiredSchedule(action: .on, hour: 5, minute: 0)])
    #expect(st.schedules.last?.hour == 5)
    st.replace(.single(2), with: [])
    #expect(st.schedules.count == 3)
}

@Test func pairedOrderMatchesDeviceRecords() {
    var weekend = Array(repeating: false, count: 7)
    weekend[5] = true
    weekend[6] = true
    let input = [
        DesiredSchedule(action: .off, hour: 6, minute: 0),                    // overnight end
        DesiredSchedule(action: .off, hour: 23, minute: 0, second: 0, weekdays: weekend, enabled: true),
        DesiredSchedule(action: .on, hour: 22, minute: 0),                     // overnight start
        DesiredSchedule(action: .on, hour: 9, minute: 0, second: 0, weekdays: weekend, enabled: true),
        DesiredSchedule(action: .on, hour: 12, minute: 0),                     // no matching off left
    ]
    let out = pairedScheduleOrder(input)
    let st = DesiredState(schedules: out, brightness: 100, clockSync: true)
    #expect(st.scheduleItems == [.pair(on: 0, off: 1), .pair(on: 2, off: 3), .single(4)])
    #expect(out[0].hour == 9 && out[1].hour == 23)   // weekend pair (earliest on first)
    #expect(out[2].hour == 22 && out[3].hour == 6)   // every-day overnight pair
    #expect(out[4].hour == 12)                       // unmatched on
    #expect(out.count == input.count)
}

@Test func overnightPairShiftsOffDays() throws {
    var fri = Array(repeating: false, count: 7)
    fri[4] = true
    let recs = DesiredSchedule.pair(startHour: 22, startMinute: 0, endHour: 6, endMinute: 0,
                                    days: fri, enabled: true)
    #expect(recs[0].weekdays == fri)
    #expect(recs[1].weekdays[5])          // Saturday morning
    #expect(!recs[1].weekdays[4])
    #expect(recs[0].endsNextDay(recs[1]))
    // Same-day window keeps the days.
    let day = DesiredSchedule.pair(startHour: 8, startMinute: 0, endHour: 9, endMinute: 0,
                                   days: fri, enabled: true)
    #expect(day[1].weekdays == fri)
    // Sunday wraps to Monday.
    var sun = Array(repeating: false, count: 7)
    sun[6] = true
    #expect(shiftedWeekdays(sun)[0])
    // Adopting device records (any order) re-pairs the overnight window.
    let out = pairedScheduleOrder([recs[1], recs[0]])
    #expect(out == recs)
}
