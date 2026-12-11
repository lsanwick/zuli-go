// Dependency-free verification runner for ZuliKit.
//
// SwiftPM is unusable on machines whose Command Line Tools ship a broken
// ManifestAPI (observed 2026-12: CLT Swift 6.3.3 fails to link any manifest
// with an undefined Package.__allocating_init symbol). The Swift Testing
// suite in Tests/ is the real test target — run it with `swift test` once
// Xcode (or a healthy CLT) is installed.
//
// This script exists so the codec can still be verified tonight:
//
//     ./scripts/verify.sh
//
// It compiles the library sources plus this file with plain swiftc and runs
// byte-exact checks ported from the Go tests (zuli/protocol_test.go,
// zuli/state_test.go). Exit code 0 = all checks passed.
import Foundation

var failures = 0
var checks = 0

func check(_ condition: Bool, _ what: String) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL: \(what)")
    }
}

func checkEqual<T: Equatable>(_ got: T, _ want: T, _ what: String) {
    checks += 1
    if got != want {
        failures += 1
        print("FAIL: \(what): got \(got), want \(want)")
    }
}

func checkThrows(_ what: String, _ body: () throws -> Void) {
    checks += 1
    do {
        try body()
        failures += 1
        print("FAIL: \(what): expected a throw")
    } catch {
        // expected
    }
}

// MARK: - Packets (zuli/protocol_test.go: TestOnPacket, TestOffPacket)

checkEqual(onPacket(brightness: 50), Data([0x17, 0, 0, 0, 0, 50, 0, 0, 0]), "OnPacket(50)")
checkEqual(onPacket(brightness: 200)[5], UInt8(100), "OnPacket clamp high")
checkEqual(onPacket(brightness: -5)[5], UInt8(0), "OnPacket clamp low")
checkEqual(offPacket(), Data([0x18, 0, 0, 0]), "OffPacket")
checkEqual(offPacket().count, 4, "OffPacket length")

// MARK: - Power (TestParsePower)

do {
    // Observed on-device: 2000 002b 0012e6 03af 00 xx (43 mA, 4838 mW, pf .943)
    let resp = Data([0x20, 0x00, 0x00, 0x2B, 0x00, 0x12, 0xE6, 0x03, 0xAF, 0x00, 0x11])
    let p = try parsePower(resp)
    checkEqual(p.currentMA, UInt16(43), "power currentMA")
    checkEqual(p.powerMW, UInt32(4838), "power powerMW")
    checkEqual(p.pfMilli, UInt16(943), "power pfMilli")
} catch {
    check(false, "parsePower threw \(error)")
}
checkThrows("parsePower BAD_LENGTH") {
    _ = try parsePower(Data([0x20, 0x0f]))
}

// MARK: - Read response

do {
    // 14 00 [cur=64] [set=80] 80 00 fa 80 00 fa
    let r = try parseReadResponse(
        Data([0x14, 0x00, 64, 80, 0x80, 0x00, 0xfa, 0x80, 0x00, 0xfa]))
    check(r.on, "read on")
    checkEqual(r.currentBrightness, UInt8(64), "read current")
    checkEqual(r.configuredBrightness, UInt8(80), "read configured")
} catch {
    check(false, "parseReadResponse threw \(error)")
}

// MARK: - Attribute payload

do {
    checkEqual(try attributePayload(brightness: 42),
               Data([42, 0x80, 0x00, 0xfa, 0x80, 0x00, 0xfa]), "attribute payload")
} catch {
    check(false, "attributePayload threw \(error)")
}
checkThrows("attributePayload out of range") {
    _ = try attributePayload(brightness: 101)
}

// MARK: - Advertisement decoding

do {
    let adv = Data([0x95, 0x01, 0x8c, 0xee, 73, 0x00, 0x00, 0x02])
    let d = decodeAdvertisement(manufacturerData: adv, rssi: -57)
    check(d.available, "adv available")
    checkEqual(d.brightness, 73, "adv brightness")
    let other = decodeAdvertisement(manufacturerData: Data([0x95, 0x01, 0x00]), rssi: -57)
    check(!other.available, "adv non-zuli payload")
}

// MARK: - Schedules (zuli/state_test.go: TestScheduleRecordRoundTrip)

do {
    // Mon + Thu off at 22:30; zcs.py Monday-first: Mon=i0 → bit 1,
    // Thu=i3 → bit 4 → 0x12.
    let rec = ScheduleRecord(action: .off, hour: 22, minute: 30, second: 0,
                             days: [.monday, .thursday], enabled: true)
    checkEqual(rec.weekdays, UInt8(0x12), "schedule weekdays mask")
    checkEqual(rec.days, Set<Weekday>([.monday, .thursday]), "schedule days round trip")
    let parsed = try ScheduleRecord(record: rec.marshal())
    checkEqual(parsed.action, ScheduleAction.off, "schedule action")
    checkEqual(parsed.hour, UInt8(22), "schedule hour")
    checkEqual(parsed.minute, UInt8(30), "schedule minute")
    checkEqual(parsed.weekdays, UInt8(0x12), "schedule mask round trip")
    check(parsed.enabled, "schedule enabled")
    checkEqual(parsed.key, rec.key, "schedule key")
    checkEqual(weekdayBits(Set(Weekday.allCases)), UInt8(0x7f), "every-day mask")
    checkEqual(weekdayBits([.sunday]), UInt8(0x01), "sunday-only mask")
} catch {
    check(false, "schedule round trip threw \(error)")
}
checkThrows("schedule record too short") {
    _ = try ScheduleRecord(record: Data([0, 1, 2]))
}

do {
    let rec = ScheduleRecord(action: .on, hour: 6, minute: 45,
                             days: [.monday], enabled: true, scheduleID: 3)
    checkEqual(scheduleAddPacket(rec).count, 11, "schedule add length")
    checkEqual(scheduleAddPacket(rec)[0], UInt8(0x33), "schedule add opcode")
    checkEqual(scheduleRemoveAllPacket(), Data([0x35, 0xb4, 0x3c]), "remove-all magic")
    let info = try parseScheduleInfo(Data([0x30, 0x00, 3, 10, 7, 0xab, 0xcd]))
    checkEqual(info.count, UInt8(3), "schedule info count")
    checkEqual(info.max, UInt8(10), "schedule info max")
} catch {
    check(false, "schedule packets threw \(error)")
}

// MARK: - Clock (zuli/clock.go wire format)

do {
    let c = ClockTime(year: 2026, month: 12, day: 11, weekday: 6,
                      hour: 9, minute: 8, second: 7)
    checkEqual(c.marshal(), [0x07, 0xEA, 12, 11, 6, 9, 8, 7], "clock marshal")
    checkEqual(try ClockTime(payload: Data(c.marshal())), c, "clock round trip")
    checkEqual(clockSetPacket(c), Data([0x08] + c.marshal()), "clock set packet")
    checkThrows("clock payload too short") {
        _ = try ClockTime(payload: Data([0x07, 0xD8, 12]))
    }
} catch {
    check(false, "clock threw \(error)")
}

// MARK: - Result

if failures == 0 {
    print("OK: \(checks) checks passed")
    exit(0)
} else {
    print("\(failures)/\(checks) checks FAILED")
    exit(1)
}
