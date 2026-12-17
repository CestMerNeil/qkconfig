import Foundation
import Testing
@testable import QKCore

@Test func bluetoothTimelineRecordsPairedEdgesEvenWhenTheSnapshotIsUnchanged() throws {
    let slot1 = try #require(BluetoothModelName("QK65V2 BT1"))
    let slot2 = try #require(BluetoothModelName("QK65V2 BT2"))
    let first = try #require(BluetoothPeerAddress("02-aa-00-11-22-01"))
    let second = try #require(BluetoothPeerAddress("02-aa-00-11-22-02"))
    let unpaired = BluetoothPeerAddress("02-aa-00-11-22-03")
    let inbox = BluetoothHostLinkInbox()
    let subscription = BluetoothLinkTimelineSample.Subscription(matchingPairedPeers: 2, addressMatchedPeers: 2,
        connectObserverRegistered: true, disconnectObserversRegistered: 2)
    inbox.replacePeers([first: slot1, second: slot2])
    let baseline = inbox.drain(subscription: subscription)
    #expect(baseline.hasUpdate(since: nil))

    let start = Date(timeIntervalSince1970: 100)
    inbox.record(.connected, address: BluetoothPeerAddress("02:AA:00:11:22:01"), at: start)
    inbox.record(.connected, address: unpaired, at: start.addingTimeInterval(0.125))
    inbox.record(.disconnected, address: first, at: start.addingTimeInterval(0.25))
    inbox.record(.connected, address: second, at: start.addingTimeInterval(0.5))
    let edges = inbox.drain(subscription: subscription)
    #expect(edges.hasUpdate(since: baseline))
    #expect(edges.events.map(\.kind) == [.connected, .disconnected, .connected])
    #expect(edges.events.map(\.nameSlotSuffix) == [1, 1, 2])
    #expect(edges.events.map(\.observedAt) == ["1970-01-01T00:01:40.000Z", "1970-01-01T00:01:40.250Z", "1970-01-01T00:01:40.500Z"])

    let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(edges)) as? [String: Any])
    let firstEvent = try #require((encoded["events"] as? [[String: Any]])?.first)
    #expect(Set(firstEvent.keys) == ["kind", "nameSlotSuffix", "observedAt"])
    #expect(!inbox.drain(subscription: subscription).hasUpdate(since: edges))

    inbox.replacePeers([second: slot2])
    inbox.record(.connected, address: first, at: start)
    let removed = inbox.drain(subscription: .init(matchingPairedPeers: 1, addressMatchedPeers: 1,
        connectObserverRegistered: true, disconnectObserversRegistered: 1))
    #expect(removed.events.isEmpty && removed.hasUpdate(since: edges))
}

@Test func bluetoothTimelineReportsOverflowAndClearsTheBatchAfterDraining() throws {
    let model = try #require(BluetoothModelName("QK65V2"))
    let peer = try #require(BluetoothPeerAddress("02:00:00:00:00:01"))
    let inbox = BluetoothHostLinkInbox()
    inbox.replacePeers([peer: model])
    let subscription = BluetoothLinkTimelineSample.Subscription(matchingPairedPeers: 1, addressMatchedPeers: 1,
        connectObserverRegistered: true, disconnectObserversRegistered: 0)
    for _ in 0..<130 { inbox.record(.connected, address: peer, at: .distantPast) }
    let batch = inbox.drain(subscription: subscription)
    #expect(batch.events.count == 128 && batch.droppedEvents == 2)
    #expect(batch.events.allSatisfy { $0.nameSlotSuffix == nil })
    let empty = inbox.drain(subscription: subscription)
    #expect(empty.events.isEmpty && empty.droppedEvents == 0)
    #expect(!empty.hasUpdate(since: batch))
}
