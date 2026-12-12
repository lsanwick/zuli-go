import Foundation

/// Errors from the CoreBluetooth session layer.
public enum ZuliBLEError: Error, Equatable {
    /// CoreBluetooth is not powered on (or the adapter is unavailable).
    case bluetoothUnavailable(String)
    /// The user denied Bluetooth authorization.
    case bluetoothUnauthorized
    /// No Zuli Smartplug advertisement arrived before the timeout.
    case scanTimeout
    /// The connection failed or was dropped by the plug.
    case connectionFailed(String)
    /// GATT discovery failed or timed out.
    case discoveryFailed(String)
    /// The scanned peripheral is no longer known to the central.
    case peripheralNotFound
    /// The command pipe characteristic is missing from the device.
    case commandPipeMissing
    /// A characteristic write failed at the BLE layer.
    case writeFailed(String)
    /// A characteristic read failed at the BLE layer.
    case readFailed(String)
    /// An operation exceeded its deadline.
    case operationTimeout
    /// The session is not connected.
    case notConnected
    /// The characteristic is not connected.
    case characteristicNotFound(String)
}

extension ZuliBLEError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable(let reason):
            "Bluetooth unavailable: \(reason)"
        case .bluetoothUnauthorized:
            "Bluetooth access was denied. Enable it in Settings › ZuliiOS."
        case .scanTimeout:
            "No Zuli Smartplug advertisement arrived in time."
        case .connectionFailed(let reason):
            "Connection failed: \(reason)"
        case .discoveryFailed(let reason):
            "Service discovery failed: \(reason)"
        case .peripheralNotFound:
            "The scanned plug is no longer known to Bluetooth."
        case .commandPipeMissing:
            "This device has no Zuli command pipe — not a Smartplug?"
        case .writeFailed(let reason):
            "Write failed: \(reason)"
        case .readFailed(let reason):
            "Read failed: \(reason)"
        case .operationTimeout:
            "The operation timed out."
        case .notConnected:
            "Not connected to a plug."
        case .characteristicNotFound(let key):
            "Characteristic \(key) not found on the device."
        }
    }
}