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