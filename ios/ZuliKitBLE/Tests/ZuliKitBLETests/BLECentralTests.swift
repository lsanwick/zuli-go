import Foundation
import Testing
@testable import ZuliKitBLE

@Test func centralManagerStartsClean() {
    // Smoke test: BLECentral can be created without a Bluetooth adapter.
    let central = BLECentral()
    central.start() // may be a no-op without permission/adapter
    #expect(central.characteristicKeys(UUID()) == [])
    #expect(central.consumeDisconnect(UUID()) == false)
}

@Test func characteristicKeysEmptyForUnknownPeripheral() {
    let central = BLECentral()
    #expect(central.characteristicKeys(UUID()) == [])
}