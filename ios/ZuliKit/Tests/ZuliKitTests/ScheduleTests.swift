// Schedule tests ported from zuli/state_test.go / schedule wire vectors.
import Testing
import Foundation
@testable import ZuliKit

@Test func scheduleRecordWeekdays() throws {
    // Mon + Thu off at 22:30. zcs.py Monday-first: Mon=i0 → bit 1,
    // Thu=i3 → bit 4 → 0x12.
    let rec = ScheduleRecord(action: .off, hour: 22, minute: 30, second: 0,
                             days: [.monday, .thursday], enabled: true)
    #expect(rec.weekdays == 0x12)
    // Round trip back to Monday-first.
    #expect(rec.days == Set<Weekday>([.monday, .thursday]))
    // Wire marshal/unmarshal.
    let parsed = try ScheduleRecord(record: rec.marshal())
    #expect(parsed.action == .off)
    #expect(parsed.hour == 22)
    #expect(parsed.minute == 30)
    #expect(parsed.weekdays == 0x12)
    #expect(parsed.enabled)
    #expect(parsed.key == rec.key)
}

@Test func weekdayBitsEveryDay() {
    #expect(weekdayBits(Set(Weekday.allCases)) == 0x7f)
    // Every-day mask round-trips through Sunday-first bit 0.
    #expect(weekdaysMonday(0x7f) == Set(Weekday.allCases))
    // Sunday-only: Monday-first Sunday is i6 → bit (6+1)%7 = 0.
    #expect(weekdayBits([.sunday]) == 0x01)
}

@Test func scheduleRecordTooShort() {
    #expect(throws: ZuliError.self) {
        _ = try ScheduleRecord(record: Data([0, 1, 2]))
    }
}

@Test func schedulePackets() throws {
    let rec = ScheduleRecord(action: .on, hour: 6, minute: 45,
                             days: [.monday], enabled: true,
                             scheduleID: 3)
    // Add = opcode + full 10-byte record.
    let add = scheduleAddPacket(rec)
    #expect(add.count == 11)
    #expect(add[add.startIndex] == 0x33)
    #expect(add.subdata(in: (add.startIndex + 1)..<(add.endIndex)) == rec.marshal())
    // Remove = content match, no id.
    let rm = scheduleRemovePacket(rec)
    #expect(rm == Data([0x34, 0, 0x01, 0, 0, 6, 45, 0, rec.weekdays]))
    // Remove-all carries the confirmation magic.
    #expect(scheduleRemoveAllPacket() == Data([0x35, 0xb4, 0x3c]))
}

@Test func parseScheduleInfo() throws {
    // 30 00 [count] [max] [gen] [tail…]
    let resp = Data([0x30, 0x00, 3, 10, 7, 0xab, 0xcd])
    let info = try parseScheduleInfo(resp)
    #expect(info.count == 3)
    #expect(info.max == 10)
    #expect(info.gen == 7)
    #expect(info.tail == Data([0xab, 0xcd]))
}
