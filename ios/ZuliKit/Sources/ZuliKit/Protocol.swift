// ZuliKit: Foundation-only port of the Go `zuli` package's protocol codec
// for Zuli Smartplug BLE devices. No CoreBluetooth here on purpose: the
// codec must stay unit-testable off-device. See ios/PLAN.md and
// .wiki/BLE-Protocol.md for the protocol background.
import Foundation

// MARK: - GATT identifiers

/// GATT identifiers observed on a Zuli Smartplug (serial prefix ZSP10100A…).
/// Lowercase 8-4-4-4-12 strings; wrap in `CBUUID(string:)` for CoreBluetooth.
public enum ZuliUUID {
    /// GATT service that holds the command pipe, state and serial
    /// characteristics (verified by a full GATT dump:
    /// `probe_results/20261208-233658-gatt`). A second service,
    /// `ffffff80-…`, holds one unrelated characteristic.
    ///
    /// Note: the older `aca2bce0-…` value (still in the Go `ServiceID`
    /// constant, which nothing uses) does not exist on the device — looking
    /// for it is what broke iOS profile discovery. Prefer matching
    /// characteristics across all services, like the Go client does.
    public static let service = "ffffff00-bb13-4e77-8160-18552daf06e1"
    /// 128-bit service UUID the plug lists in its advertisement.
    public static let advertisedService = "8aca2bce-bb13-4e77-8160-18552daf06e1"
    /// Command characteristic: write a request, then read the response from
    /// the same characteristic.
    public static let commandPipe = "ffffff03-bb13-4e77-8160-18552daf06e1"
    /// State characteristic (read-only status).
    public static let state = "ffffff04-bb13-4e77-8160-18552daf06e1"
    /// Serial-number characteristic (plain ASCII read).
    public static let serial = "ffffff09-bb13-4e77-8160-18552daf06e1"
}

/// The BLE advertised name of the device.
public let zuliAdvertisedName = "Zuli Smartplug"

/// BLE company ID in manufacturer advertisements (0x0195).
public let zuliCompanyID: UInt16 = 0x0195

/// Device schedule capacity (reported by opcode 0x30 on the command pipe).
public let zuliMaxSchedules = 10

// MARK: - Opcodes

/// Command-pipe opcodes (values from the official zcs.py app).
public enum ZuliOpcode {
    public static let reset: UInt8 = 0x02
    public static let versionRead: UInt8 = 0x06
    public static let flagsRead: UInt8 = 0x07
    public static let clockSet: UInt8 = 0x08
    public static let clockGet: UInt8 = 0x09
    /// Recognized by firmware (BAD_LENGTH on probes).
    public static let networkSet: UInt8 = 0x0a
    /// Recognized by firmware (BAD_LENGTH on probes).
    public static let networkGet: UInt8 = 0x0b
    public static let modeSet: UInt8 = 0x10
    public static let modeGet: UInt8 = 0x11
    public static let read: UInt8 = 0x14
    public static let attributeSet: UInt8 = 0x15
    public static let attributeGet: UInt8 = 0x16
    public static let on: UInt8 = 0x17
    public static let off: UInt8 = 0x18
    public static let brightnessRead: UInt8 = 0x19
    public static let powerRead: UInt8 = 0x20
    public static let scheduleInfo: UInt8 = 0x30
    public static let scheduleGet: UInt8 = 0x31
    /// Silent on tested firmware; do not rely on it.
    public static let scheduleEnable: UInt8 = 0x32
    public static let scheduleAdd: UInt8 = 0x33
    public static let scheduleRemove: UInt8 = 0x34
    public static let scheduleRemoveAll: UInt8 = 0x35
}

/// Mode values for modeSet/modeGet.
public enum ZuliMode: UInt8, Sendable {
    case appliance = 0
    case dimmable = 1
}

// MARK: - Status & errors

/// Status is the second byte of every command-pipe response.
public enum ZuliStatus: UInt8, CaseIterable, CustomStringConvertible, Sendable {
    case success = 0x00
    /// Attribute byte constraint violation.
    case constraint = 0x02
    case unable = 0x04
    case busy = 0x05
    case invalidParameter = 0x06
    case alreadySet = 0x09
    case unknownOpcode = 0x0c
    case notFound = 0x0e
    case badLength = 0x0f

    public var description: String {
        switch self {
        case .success: return "success"
        case .constraint: return "constraint violation"
        case .unable: return "unable"
        case .busy: return "busy"
        case .invalidParameter: return "invalid parameter"
        case .alreadySet: return "already set"
        case .unknownOpcode: return "unknown opcode"
        case .notFound: return "not found"
        case .badLength: return "bad length"
        }
    }
}

/// Errors from the Zuli protocol codec.
public enum ZuliError: Error, Equatable, Sendable {
    /// A response was shorter than the format allows.
    case shortResponse(Data)
    /// The device replied with a non-success status for an operation.
    case status(String, ZuliStatus)
    /// A schedule record could not be decoded.
    case invalidScheduleRecord(Data)
    /// Brightness outside 0…100.
    case brightnessOutOfRange(Int)
    /// A response payload did not match the expected format.
    case invalidResponse(String)
    /// The command pipe characteristic was not found on the device.
    case commandPipeMissing
    /// The serial characteristic was not found on the device.
    case serialMissing
}

/// Extracts the status byte from a response (`[opcode, status, payload…]`).
public func parseStatus(_ resp: Data) throws -> ZuliStatus {
    guard resp.count >= 2 else { throw ZuliError.shortResponse(resp) }
    return ZuliStatus(rawValue: resp[resp.startIndex + 1]) ?? ZuliStatus.badLength
}

/// Throws `.status(op, st)` unless the response status is success.
public func checkStatus(_ resp: Data, _ op: String) throws {
    let st = try parseStatus(resp)
    guard st == .success else { throw ZuliError.status(op, st) }
}

// MARK: - Request builders

/// Builds the ON request. Brightness is clamped to 0…100 and ignored by the
/// plug in appliance mode.
public func onPacket(brightness: Int) -> Data {
    let b = UInt8(min(max(brightness, 0), 100))
    return Data([ZuliOpcode.on, 0, 0, 0, 0, b, 0, 0, 0])
}

/// Builds the OFF request. Must be exactly 4 bytes or the plug replies
/// BAD_LENGTH.
public func offPacket() -> Data {
    Data([ZuliOpcode.off, 0, 0, 0])
}

/// Builds the READ request (current + configured brightness).
public func readPacket() -> Data {
    Data([ZuliOpcode.read])
}

/// Builds the 0x19 brightness-read request.
public func brightnessPacket() -> Data {
    Data([ZuliOpcode.brightnessRead])
}

/// Builds the VERSION READ request (two bytes: opcode + 0).
public func versionPacket() -> Data {
    Data([ZuliOpcode.versionRead, 0])
}

/// Builds the GET MODE request (opcode + padding zero).
public func modeGetPacket() -> Data {
    Data([ZuliOpcode.modeGet, 0])
}

/// Builds a SET MODE request.
public func modeSetPacket(_ mode: ZuliMode) -> Data {
    Data([ZuliOpcode.modeSet, mode.rawValue])
}

// MARK: - Response parsers

/// A decoded 0x14 READ response: `14 00 [cur] [set] 80 00 fa 80 00 fa` —
/// cur = current brightness (0 = off), set = configured brightness.
public struct PlugReading: Equatable, Sendable {
    public var on: Bool
    /// Current brightness, 0 = off.
    public var currentBrightness: UInt8
    /// Configured brightness (the value a plain ON uses).
    public var configuredBrightness: UInt8

    public init(on: Bool, currentBrightness: UInt8, configuredBrightness: UInt8) {
        self.on = on
        self.currentBrightness = currentBrightness
        self.configuredBrightness = configuredBrightness
    }
}

/// Decodes a READ (0x14) response.
public func parseReadResponse(_ resp: Data) throws -> PlugReading {
    try checkStatus(resp, "read")
    guard resp.count >= 4 else { throw ZuliError.shortResponse(resp) }
    let current = resp[resp.startIndex + 2]
    let configured = resp[resp.startIndex + 3]
    return PlugReading(on: current != 0, currentBrightness: current,
                       configuredBrightness: configured)
}

/// A decoded power-meter reading. Verified against a 5.3 W lamp: power
/// scales with dim level; the plug's last payload byte is ADC noise.
public struct PowerReading: Equatable, Sendable {
    /// RMS current, mA (big-endian u16, payload[0:2]).
    public var currentMA: UInt16
    /// Active power, mW (big-endian 24-bit, payload[2:5]).
    public var powerMW: UInt32
    /// Power factor ×1000 (big-endian u16, payload[5:7]).
    public var pfMilli: UInt16
    /// Full 10-byte payload.
    public var rawPayload: Data
}

/// Decodes a power-read (0x20) response.
public func parsePower(_ resp: Data) throws -> PowerReading {
    guard resp.count >= 2 else { throw ZuliError.shortResponse(resp) }
    let st = ZuliStatus(rawValue: resp[resp.startIndex + 1]) ?? .badLength
    guard st == .success else { throw ZuliError.status("power read", st) }
    let payload = resp.subdata(in: (resp.startIndex + 2)..<(resp.endIndex))
    guard payload.count >= 7 else { throw ZuliError.shortResponse(resp) }
    let currentMA = UInt16(payload[payload.startIndex]) << 8
        | UInt16(payload[payload.startIndex + 1])
    let powerMW = UInt32(payload[payload.startIndex + 2]) << 16
        | UInt32(payload[payload.startIndex + 3]) << 8
        | UInt32(payload[payload.startIndex + 4])
    let pfMilli = UInt16(payload[payload.startIndex + 5]) << 8
        | UInt16(payload[payload.startIndex + 6])
    return PowerReading(currentMA: currentMA, powerMW: powerMW,
                        pfMilli: pfMilli, rawPayload: payload)
}

/// Formats a raw version payload (resp[2:]) like zcs.py: for 3–4 bytes
/// `major.minor.…`; for 7 bytes `a.b.c.d (HW: e.f, Other: g)`.
public func versionString(_ parts: [UInt8]) -> String {
    let strs = parts.map(String.init)
    switch parts.count {
    case 3, 4:
        return strs.joined(separator: ".")
    case 7:
        return "\(strs[0...3].joined(separator: ".")) (HW: \(strs[4]).\(strs[5]), Other: \(strs[6]))"
    default:
        return strs.joined(separator: ".")
    }
}

/// Hex rendering for error messages (matches Go's `%x`).
extension Data {
    public var hex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

/// Decodes a get-mode response.
public func parseMode(_ resp: Data) throws -> ZuliMode {
    try checkStatus(resp, "mode get")
    guard resp.count >= 3 else { throw ZuliError.shortResponse(resp) }
    let raw = resp[resp.startIndex + 2]
    return ZuliMode(rawValue: raw) ?? .appliance
}

// MARK: - Clock & attribute packets

/// Builds the clock-set request from the 8 wire bytes of a ClockTime.
public func clockSetPacket(_ c: ClockTime) -> Data {
    var p = Data([ZuliOpcode.clockSet])
    p.append(contentsOf: c.marshal())
    return p
}

/// Builds the clock-get request.
public func clockGetPacket() -> Data {
    Data([ZuliOpcode.clockGet])
}

/// Builds the attribute-get request.
public func attrGetPacket() -> Data {
    Data([ZuliOpcode.attributeGet])
}

/// The constant tail the firmware requires in the 7-byte attribute payload
/// (bytes 1–6). Other values are rejected with a constraint violation,
/// other lengths with BAD_LENGTH.
public let attributeConstantTail: [UInt8] = [0x80, 0x00, 0xfa, 0x80, 0x00, 0xfa]

/// Builds the attribute-set (0x15) request from a 7-byte payload.
/// Byte 0 = configured brightness; bytes 1–6 must be `attributeConstantTail`.
public func attrSetPacket(payload: Data) -> Data {
    var p = Data([ZuliOpcode.attributeSet])
    p.append(payload)
    return p
}

/// Builds the standard attribute payload for a configured brightness.
public func attributePayload(brightness: Int) throws -> Data {
    guard (0...100).contains(brightness) else {
        throw ZuliError.brightnessOutOfRange(brightness)
    }
    return Data([UInt8(brightness)] + attributeConstantTail)
}

// MARK: - Advertisement decoding

/// Data decoded from the manufacturer advertisement.
public struct AdvertData: Equatable, Hashable, Sendable {
    public var name: String
    /// 0…100; 0 means off. Only valid when `available` is true.
    public var brightness: Int
    public var available: Bool
    public var rssi: Int
    /// Full manufacturer data as reported (company-ID bytes included).
    public var raw: Data

    public init(name: String = "", brightness: Int = 0, available: Bool = false,
                rssi: Int = 0, raw: Data = Data()) {
        self.name = name
        self.brightness = brightness
        self.available = available
        self.rssi = rssi
        self.raw = raw
    }
}

/// Decodes manufacturer data from an advertisement. Payload layout (after
/// the 2-byte company ID): `8c ee [brightness] 00 00 02`.
///
/// CoreBluetooth reports the company ID as the first two bytes, little
/// endian; accept both byte orders plus bare payloads.
public func decodeAdvertisement(manufacturerData: Data, rssi: Int) -> AdvertData {
    var d = AdvertData(rssi: rssi, raw: manufacturerData)
    let m = manufacturerData
    var payload = m
    if m.count >= 2,
       UInt16(m[m.startIndex]) | UInt16(m[m.startIndex + 1]) << 8 == zuliCompanyID {
        payload = m.subdata(in: (m.startIndex + 2)..<(m.endIndex))
    } else if m.count >= 4,
              UInt16(m[m.startIndex]) << 8 | UInt16(m[m.startIndex + 1]) == zuliCompanyID {
        payload = m.subdata(in: (m.startIndex + 2)..<(m.endIndex))
    }
    if payload.count >= 6,
       payload[payload.startIndex] == 0x8c,
       payload[payload.startIndex + 1] == 0xee {
        d.available = true
        d.brightness = Int(payload[payload.startIndex + 2])
    }
    return d
}
