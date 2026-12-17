import Foundation
import IOBluetooth

struct BluetoothHostLinkEvent: Encodable, Equatable, Sendable {
    enum Kind: String, Encodable, Sendable { case connected, disconnected }

    let kind: Kind
    let nameSlotSuffix: Int?
    let observedAt: String
}

package struct BluetoothLinkTimelineSample: Encodable, Sendable {
    struct Subscription: Encodable, Equatable, Sendable {
        var matchingPairedPeers: Int?
        var addressMatchedPeers = 0
        var connectObserverRegistered = false
        var disconnectObserversRegistered = 0
    }

    let subscription: Subscription
    let events: [BluetoothHostLinkEvent]
    let droppedEvents: Int

    package func hasUpdate(since previous: Self?) -> Bool {
        subscription != previous?.subscription || !events.isEmpty || droppedEvents != 0
    }
}

// Objective-C callbacks can arrive while the host snapshot is being collected.
// Keep addresses local to the allowlist and retain only the filtered event payloads.
final class BluetoothHostLinkInbox {
    private let lock = NSLock()
    private var paired: [BluetoothPeerAddress: BluetoothModelName] = [:]
    private var events: [BluetoothHostLinkEvent] = []
    private var droppedEvents = 0

    func replacePeers(_ peers: [BluetoothPeerAddress: BluetoothModelName]) {
        lock.withLock { paired = peers }
    }

    func record(_ kind: BluetoothHostLinkEvent.Kind, address: BluetoothPeerAddress?, at time: Date) {
        guard let address else { return }
        lock.withLock {
            guard let peer = paired[address] else { return }
            guard events.count < 128 else {
                droppedEvents += 1
                return
            }
            events.append(.init(kind: kind, nameSlotSuffix: peer.slotSuffix,
                observedAt: time.ISO8601Format(.init(includingFractionalSeconds: true))))
        }
    }

    func drain(subscription: BluetoothLinkTimelineSample.Subscription) -> BluetoothLinkTimelineSample {
        lock.withLock {
            let result = BluetoothLinkTimelineSample(subscription: subscription, events: events, droppedEvents: droppedEvents)
            events.removeAll(keepingCapacity: true)
            droppedEvents = 0
            return result
        }
    }
}

private final class BluetoothHostLinkObserver: NSObject {
    let inbox = BluetoothHostLinkInbox()

    @objc func didConnect(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        inbox.record(.connected, address: BluetoothPeerAddress(device.addressString), at: Date())
    }

    @objc func didDisconnect(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        inbox.record(.disconnected, address: BluetoothPeerAddress(device.addressString), at: Date())
    }
}

/// Passive baseband notifications for already paired QK65V2 peers on this Mac.
@MainActor
package final class BluetoothLinkTimeline {
    private let observer = BluetoothHostLinkObserver()
    private var connect: IOBluetoothUserNotification?
    private var disconnects: [BluetoothPeerAddress: IOBluetoothUserNotification] = [:]
    private var subscription = BluetoothLinkTimelineSample.Subscription()
    private var stopped = false

    package init() { refreshSubscriptions() }

    package func sample() -> BluetoothLinkTimelineSample {
        if !stopped { refreshSubscriptions() }
        return observer.inbox.drain(subscription: subscription)
    }

    package func finish() -> BluetoothLinkTimelineSample {
        if !stopped {
            stopped = true
            connect?.unregister()
            connect = nil
            for registration in disconnects.values { registration.unregister() }
            disconnects.removeAll()
            observer.inbox.replacePeers([:])
        }
        return observer.inbox.drain(subscription: subscription)
    }

    private func refreshSubscriptions() {
        let peers = HostBluetooth.matchingPairedDevices()
        var withAddress: [BluetoothPeerAddress: (device: IOBluetoothDevice, model: BluetoothModelName)] = [:]
        for peer in peers ?? [] {
            if let address = BluetoothPeerAddress(peer.device.addressString) { withAddress[address] = peer }
        }
        observer.inbox.replacePeers(withAddress.mapValues(\.model))
        if connect == nil {
            connect = IOBluetoothDevice.register(forConnectNotifications: observer,
                selector: #selector(BluetoothHostLinkObserver.didConnect(_:device:)))
        }
        for address in Set(disconnects.keys).subtracting(withAddress.keys) {
            disconnects.removeValue(forKey: address)?.unregister()
        }
        for (address, peer) in withAddress where disconnects[address] == nil {
            disconnects[address] = peer.device.register(forDisconnectNotification: observer,
                selector: #selector(BluetoothHostLinkObserver.didDisconnect(_:device:)))
        }
        subscription = .init(matchingPairedPeers: peers?.count, addressMatchedPeers: withAddress.count,
            connectObserverRegistered: connect != nil, disconnectObserversRegistered: disconnects.count)
    }
}
