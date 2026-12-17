import Foundation
import Testing
@testable import QKCore

@Test func bluetoothAdvertisementsRecordRealLocalNamesAndDeduplicatePeripherals() throws {
    var observations = BluetoothAdvertisementSamples()
    #expect(observations.matches == .init(receivedAdvertisement: false, matchingPeripheralCount: 0, names: []))

    let first = UUID()
    let second = UUID()
    observations.record(identifier: first, localName: nil, serviceUUIDs: ["1812"])
    for otherName in ["QK65V2 Classic", "QK65V2 2.4G", "QK65V2 BT4"] {
        observations.record(identifier: UUID(), localName: otherName, serviceUUIDs: ["180F"])
    }
    #expect(observations.matches == .init(receivedAdvertisement: true, matchingPeripheralCount: 0, names: []))

    observations.record(identifier: first, localName: "qk65v2 bt1", serviceUUIDs: [])
    observations.record(identifier: first, localName: "QK65V2 BT1", serviceUUIDs: ["00001812-0000-1000-8000-00805f9b34fb"])
    observations.record(identifier: second, localName: "QK65V2 BT1", serviceUUIDs: ["180f", "180A"])
    observations.record(identifier: first, localName: "QK65V2 BT3", serviceUUIDs: [])
    observations.record(identifier: second, localName: "QK65V2", serviceUUIDs: [])
    let result = observations.matches
    #expect(result.matchingPeripheralCount == 2)
    #expect(result.names == [
        .init(advertisedName: "QK65V2", nameSlotSuffix: nil, matchingPeripheralCount: 1, advertisedStandardServices: []),
        .init(advertisedName: "QK65V2 BT1", nameSlotSuffix: 1, matchingPeripheralCount: 2,
              advertisedStandardServices: ["180F", "1812"]),
        .init(advertisedName: "QK65V2 BT3", nameSlotSuffix: 3, matchingPeripheralCount: 1, advertisedStandardServices: [])
    ])
    let encoded = try JSONEncoder().encode(result)
    let text = String(decoding: encoded, as: UTF8.self).lowercased()
    #expect(!text.contains(first.uuidString.lowercased()))
    #expect(!text.contains(second.uuidString.lowercased()))
    #expect(!text.contains("classic") && !text.contains("180a"))
}

@Test(arguments: [UInt32(0), 61])
func bluetoothAdvertisementObservationRejectsInvalidDurations(seconds: UInt32) async throws {
    await #expect(throws: QKError.self) {
        try await BluetoothAdvertisementObservation.observe(seconds: seconds)
    }
}
