import Foundation
import ZuliKit

/// A Zuli Smartplug seen while scanning.
///
/// The plug only advertises while disconnected, so a plug disappearing from
/// the scan results usually means it is connected by some client.
public struct DiscoveredPlug: Identifiable, Equatable, Hashable, Sendable {
    /// CoreBluetooth peripheral identifier — stable across scans on a device.
    public let id: UUID
    /// Decoded manufacturer advertisement (name, brightness, RSSI, raw data).
    public let advertisement: AdvertData
    /// When we last saw an advertisement packet.
    public var lastSeen: Date

    public init(peripheralID: UUID, advertisement: AdvertData, lastSeen: Date = .now) {
        self.id = peripheralID
        self.advertisement = advertisement
        self.lastSeen = lastSeen
    }

    /// Current brightness from the advertisement; 0 means off. Only valid
    /// when `advertisement.available` is true.
    public var brightness: Int { advertisement.brightness }

    /// Whether the advertisement says the plug is on (brightness > 0).
    public var isOn: Bool { advertisement.available && advertisement.brightness > 0 }
}