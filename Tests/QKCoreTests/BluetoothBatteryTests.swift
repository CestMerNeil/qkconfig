import Foundation
import Testing
@testable import QKCore

@Test func gattPeerMatchingDeduplicatesTheSystemServiceLists() throws {
    let first = UUID()
    let second = UUID()
    let matches = matchingBluetoothPeers([
        (first, "QK65V2 BT2"), (first, "QK65V2 BT2"), (second, "QK65V2 BT2"),
        (UUID(), nil), (UUID(), "QK65V2 Classic"), (UUID(), "QK65V2 2.4G"), (UUID(), "QK65V2 BT4")
    ])
    #expect(Set(matches.keys) == [first, second])
    #expect(matches[first]?.slotSuffix == 2 && matches[second]?.slotSuffix == 2)
}

@Test func gattBatteryOnlyRequestsLocalAttachmentForOneKnownPairedSystemLink() {
    var noPeers = BluetoothBatteryTransaction(attachLocally: true)
    #expect(noPeers.start(connectedMatches: 0, connection: nil) == .finish(.noMatchingConnectedPeripheral))
    #expect(noPeers.localConnectionReady() == nil)
    var ambiguous = BluetoothBatteryTransaction(attachLocally: true)
    #expect(ambiguous.start(connectedMatches: 2, connection: .connected) == .finish(.ambiguousConnectedPeripherals))

    var defaultPolicy = BluetoothBatteryTransaction(attachLocally: false)
    #expect(defaultPolicy.start(connectedMatches: 1, connection: .disconnected, pairedOnThisMac: true) ==
            .finish(.requiresLocalConnection))
    var noPair = BluetoothBatteryTransaction(attachLocally: true)
    #expect(noPair.start(connectedMatches: 1, connection: .disconnected) == .finish(.pairedTargetNotConfirmed))
    var inProgress = BluetoothBatteryTransaction(attachLocally: true)
    #expect(inProgress.start(connectedMatches: 1, connection: .inTransition, pairedOnThisMac: true) ==
            .finish(.connectionInTransition))

    var allowed = BluetoothBatteryTransaction(attachLocally: true)
    #expect(allowed.start(connectedMatches: 1, connection: .disconnected, pairedOnThisMac: true) == .attach)
    #expect(allowed.foundServices(batteries: 1, hidServices: 1) == nil)
    #expect(allowed.localConnectionReady() == .discoverServices)
    #expect(allowed.localConnectionReady() == nil)
}

@Test func gattBatteryCanReadThePrimaryOrHIDIncludedService() {
    var primary = BluetoothBatteryTransaction(attachLocally: false)
    #expect(primary.start(connectedMatches: 1, connection: .connected) == .discoverServices)
    #expect(primary.foundServices(batteries: 1, hidServices: 1) == .discoverBatteryLevel)
    #expect(primary.serviceSource == .primary)
    #expect(primary.receivedValue(Data([68])) == nil)
    #expect(primary.foundLevels(1, readable: true) == .readBatteryLevel)
    #expect(primary.receivedValue(Data([68])) == .finish(.observed, percent: 68))
    #expect(primary.receivedValue(Data([99])) == nil)

    var included = BluetoothBatteryTransaction(attachLocally: false)
    #expect(included.start(connectedMatches: 1, connection: .connected) == .discoverServices)
    #expect(included.foundServices(batteries: 0, hidServices: 1) == .discoverIncludedBattery)
    #expect(included.foundIncludedBatteries(1) == .discoverBatteryLevel)
    #expect(included.serviceSource == .includedByHID)
    #expect(included.foundLevels(1, readable: true) == .readBatteryLevel)
    #expect(included.receivedValue(Data([100])) == .finish(.observed, percent: 100))
}

@Test func gattBatteryRefusesAmbiguousAndUnreadableAttributes() {
    var twoServices = BluetoothBatteryTransaction(attachLocally: true)
    _ = twoServices.start(connectedMatches: 1, connection: .connected)
    #expect(twoServices.foundServices(batteries: 2, hidServices: 1) == .finish(.ambiguousBatteryServices))
    #expect(twoServices.foundLevels(1, readable: true) == nil)
    var missingIncluded = BluetoothBatteryTransaction(attachLocally: false)
    _ = missingIncluded.start(connectedMatches: 1, connection: .connected)
    _ = missingIncluded.foundServices(batteries: 0, hidServices: 1)
    #expect(missingIncluded.foundIncludedBatteries(0) == .finish(.batteryServiceMissing))
    var candidate = BluetoothBatteryTransaction(attachLocally: false)
    _ = candidate.start(connectedMatches: 1, connection: .connected)
    _ = candidate.foundServices(batteries: 1, hidServices: 1)
    var multipleLevels = candidate
    #expect(multipleLevels.foundLevels(2, readable: true) == .finish(.ambiguousBatteryLevels))
    #expect(candidate.foundLevels(1, readable: false) == .finish(.batteryLevelMissing))
}

@Test func gattBatteryRequiresOneInRangeByteAndDiscardsLateResponses() {
    var reading = BluetoothBatteryTransaction(attachLocally: false)
    _ = reading.start(connectedMatches: 1, connection: .connected)
    _ = reading.foundServices(batteries: 1, hidServices: 0)
    _ = reading.foundLevels(1, readable: true)
    for invalid: Data? in [nil, Data(), Data([42, 0]), Data([101]), Data([0xff])] {
        var response = reading
        #expect(response.receivedValue(invalid) == .finish(.invalidBatteryLevel))
    }
    var valid = reading
    #expect(valid.receivedValue(Data([0])) == .finish(.observed, percent: 0))
    for state: BluetoothBatteryReading.State in [.cancelled, .disconnected, .timedOut] {
        var response = reading
        #expect(response.complete(state) == .finish(state))
        #expect(response.receivedValue(Data([54])) == nil)
    }
}
