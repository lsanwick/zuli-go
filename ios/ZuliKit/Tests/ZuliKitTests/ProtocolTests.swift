// Test vectors ported 1:1 from zuli/protocol_test.go — ground truth captured
// from a real Zuli Smartplug. Keep byte-exact.
import Testing
import Foundation
@testable import ZuliKit

@Test func onPacketVector() throws {
    let got = onPacket(brightness: 50)
    #expect(got == Data([0x17, 0, 0, 0, 0, 50, 0, 0, 0]))
    // Clamping.
    #expect(onPacket(brightness: 200)[5] == 100)
    #expect(onPacket(brightness: -5)[5] == 0)
}

@Test func offPacketVector() {
    // Must be exactly 4 bytes or the plug replies BAD_LENGTH.
    let got = offPacket()
    #expect(got.count == 4)
    #expect(got == Data([0x18, 0, 0, 0]))
}

@Test func parsePower() throws {
    // Observed on-device: 2000 002b 0012e6 03af 00 xx (43 mA, 4838 mW, pf .943)
    let resp = Data([0x20, 0x00, 0x00, 0x2B, 0x00, 0x12, 0xE6, 0x03, 0xAF, 0x00, 0x11])
    let p = try parsePower(resp)
    #expect(p.currentMA == 43)
    #expect(p.powerMW == 4838)
    #expect(p.pfMilli == 943)
}

@Test func parsePowerError() {
    #expect(throws: ZuliError.self) {
        _ = try parsePower(Data([0x20, 0x0f]))
    }
}

@Test func parseReadResponse() throws {
    // 14 00 [cur=64] [set=80] 80 00 fa 80 00 fa
    let resp = Data([0x14, 0x00, 64, 80, 0x80, 0x00, 0xfa, 0x80, 0x00, 0xfa])
    let r = try parseReadResponse(resp)
    #expect(r.on)
    #expect(r.currentBrightness == 64)
    #expect(r.configuredBrightness == 80)
    // Current 0 = off.
    let off = Data([0x14, 0x00, 0, 80, 0x80, 0x00, 0xfa, 0x80, 0x00, 0xfa])
    #expect(try parseReadResponse(off).on == false)
}

@Test func attributePayloadShape() throws {
    let payload = try attributePayload(brightness: 42)
    #expect(payload == Data([42, 0x80, 0x00, 0xfa, 0x80, 0x00, 0xfa]))
    #expect(throws: ZuliError.brightnessOutOfRange(101)) {
        _ = try attributePayload(brightness: 101)
    }
}

@Test func decodeAdvertisementPayload() {
    // Company ID little-endian 0x95 0x01, then 8c ee [brightness] 00 00 02.
    let adv = Data([0x95, 0x01, 0x8c, 0xee, 73, 0x00, 0x00, 0x02])
    let d = decodeAdvertisement(manufacturerData: adv, rssi: -57)
    #expect(d.available)
    #expect(d.brightness == 73)
    #expect(d.rssi == -57)
    // Not a Zuli payload.
    let other = decodeAdvertisement(manufacturerData: Data([0x95, 0x01, 0x00]), rssi: -57)
    #expect(!other.available)
}
