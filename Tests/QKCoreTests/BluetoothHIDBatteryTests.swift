import Foundation
import Testing
@testable import QKCore

@Test func bluetoothHIDBatteryLinksOnlyToTheLiveAddressEvenWithTheSameName() throws {
    let model = try #require(BluetoothModelName("QK65V2 BT1"))
    let live = PairedBluetoothPeer(model: model, connected: true, address: BluetoothPeerAddress("02-aa-bb-cc-dd-01"))
    let stale = PairedBluetoothPeer(model: model, connected: false, address: BluetoothPeerAddress("02-AA-BB-CC-DD-02"))
    let observations = [
        BluetoothHIDRegistration(service: .init(transport: "Bluetooth", model: model, batteryProperty: 0),
                                 address: BluetoothPeerAddress("02:AA:BB:CC:DD:01")),
        BluetoothHIDRegistration(service: .init(transport: "Bluetooth", model: model), address: live.address),
        BluetoothHIDRegistration(service: .init(transport: "BluetoothLowEnergy", model: model, batteryProperty: 90),
                                 address: stale.address),
        BluetoothHIDRegistration(service: .init(transport: "Bluetooth", model: model, batteryProperty: 40), address: nil)
    ]
    #expect(live.address != nil && stale.address != nil && live.address != stale.address)
    let reading = ConnectedBluetoothHIDBattery.resolve(peers: [live, stale], registrations: observations)
    #expect(reading.state == .observed && reading.percent == 0 && reading.peerNameSlotSuffix == 1)
    #expect(reading.addressMatchedServices == 2)
    let encoded = String(decoding: try JSONEncoder().encode(reading), as: UTF8.self).lowercased()
    #expect(!encoded.contains("02aabbccdd") && !encoded.contains("02:aa") && !encoded.contains("02-aa"))
    let staleOnly = ConnectedBluetoothHIDBattery.resolve(peers: [live, stale], registrations: Array(observations.suffix(2)))
    #expect(staleOnly.state == .noAddressMatchedService && staleOnly.percent == nil)
    let disconnected = ConnectedBluetoothHIDBattery.resolve(peers: [stale], registrations: observations)
    #expect(disconnected.state == .noConnectedPairedPeer && disconnected.peerNameSlotSuffix == nil && disconnected.percent == nil)
}

@Test func bluetoothHIDBatteryRejectsConflictingPropertiesAndAmbiguousPeers() throws {
    let model = try #require(BluetoothModelName("QK65V2 BT2"))
    let address = try #require(BluetoothPeerAddress("02-AA-BB-CC-DD-03"))
    let peer = PairedBluetoothPeer(model: model, connected: true, address: address)
    func service(_ value: Any?) -> BluetoothHIDRegistration {
        .init(service: .init(transport: "Bluetooth", model: model, batteryProperty: value), address: address)
    }
    #expect(BluetoothPeerAddress("00:00:00:00:00:00") == nil)
    #expect(BluetoothPeerAddress("FF-FF-FF-FF-FF-FF") == nil)
    #expect(BluetoothPeerAddress("02:aa:bb-cc:dd:03") == nil)
    #expect(BluetoothPeerAddress("02-aa-bb-cc-dd-zz") == nil)
    #expect(ConnectedBluetoothHIDBattery.resolve(peers: nil, registrations: [service(90)]).state == .pairedInventoryUnavailable)
    #expect(ConnectedBluetoothHIDBattery.resolve(peers: [peer], registrations: [service(nil)]).state == .notPublished)
    let noAddress = PairedBluetoothPeer(model: model, connected: true, address: nil)
    #expect(ConnectedBluetoothHIDBattery.resolve(peers: [noAddress], registrations: [service(90)]).state == .peerAddressUnavailable)
    for values: [Any] in [[90, 91], [90, "90"], [255]] {
        let reading = ConnectedBluetoothHIDBattery.resolve(peers: [peer], registrations: values.map(service))
        #expect(reading.state == .invalidOrConflictingProperties && reading.percent == nil)
    }
    let ambiguous = ConnectedBluetoothHIDBattery.resolve(peers: [peer, noAddress], registrations: [service(90)])
    #expect(ambiguous.state == .multipleConnectedPairedPeers && ambiguous.percent == nil)
}

@MainActor
@Test func bluetoothBatteryPrefersAddressMatchedPropertiesAndStopsOnMultipleActivePeers() async throws {
    let model = try #require(BluetoothModelName("QK65V2 BT2"))
    let address = try #require(BluetoothPeerAddress("02-aa-bb-cc-dd-01"))
    let peer = PairedBluetoothPeer(model: model, connected: true, address: address)
    let service = BluetoothHIDService(transport: "Bluetooth", model: model, batteryProperty: 53)
    let registration = BluetoothHIDRegistration(service: service, address: address)
    var gattCalls = 0
    func gatt() async -> BluetoothBatteryReading {
        gattCalls += 1
        return BluetoothBatteryReading(authorization: .allowed, state: .observed, matchingConnectedPeripherals: 1,
            peerNameSlotSuffix: 2, localConnectionRequested: false, serviceSource: .primary, percent: 54)
    }

    let hid = ConnectedBluetoothHIDBattery.resolve(peers: [peer], registrations: [registration])
    let inventory = HostBluetooth(services: [service], peers: [(model, true)], connectedHIDBattery: hid)
    let direct = await HostBluetoothBattery.resolve(inventory: .success(inventory), readGATT: gatt)
    #expect(direct.percent == 53 && direct.source == .bluetoothHIDProperty && direct.peerNameSlotSuffix == 2)
    let other = try #require(BluetoothModelName("QK65V2 BT3"))
    let multiple = HostBluetooth(services: [service], peers: [(model, true), (other, true)])
    let ambiguous = await HostBluetoothBattery.resolve(inventory: .success(multiple), readGATT: gatt)
    #expect(gattCalls == 0 && ambiguous.observation == "multipleConnectedPairedPeers" && ambiguous.percent == nil)
}

@MainActor
@Test func bluetoothBatteryPreservesGATTIdentityAndReportsConflictingNameSlots() async throws {
    let model = try #require(BluetoothModelName("QK65V2 BT1"))
    let peer = PairedBluetoothPeer(model: model, connected: true, address: nil)
    let hid = ConnectedBluetoothHIDBattery.resolve(peers: [peer], registrations: [])
    let inventory = HostBluetooth(services: [], peers: [(model, true)], connectedHIDBattery: hid)
    func gatt(_ slot: Int?) -> BluetoothBatteryReading {
        BluetoothBatteryReading(authorization: .allowed, state: .observed, matchingConnectedPeripherals: 1,
            peerNameSlotSuffix: slot, localConnectionRequested: false, serviceSource: .primary, percent: 61)
    }
    let unsuffixed = await HostBluetoothBattery.resolve(inventory: .success(inventory)) { gatt(nil) }
    #expect(unsuffixed.percent == 61 && unsuffixed.source == .bluetoothGATTBatteryLevel && unsuffixed.peerNameSlotSuffix == nil)
    let conflict = await HostBluetoothBattery.resolve(inventory: .success(inventory)) { gatt(2) }
    #expect(conflict.percent == nil && conflict.observation == "conflictingBluetoothPeerNames")
    #expect(conflict.connectedHIDBattery?.peerNameSlotSuffix == 1 && conflict.bluetoothGATT?.peerNameSlotSuffix == 2)
    let partial = await HostBluetoothBattery.resolve(inventory: .failure(QKError("registry unavailable"))) { gatt(3) }
    #expect(partial.source == .bluetoothGATTBatteryLevel && partial.peerNameSlotSuffix == 3 && partial.percent == 61)
    #expect(partial.bluetoothInventoryError == "registry unavailable")
}
