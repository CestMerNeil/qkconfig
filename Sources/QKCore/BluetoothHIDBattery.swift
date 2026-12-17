import Foundation

// Local correlation only. Addresses never appear in the observation.
struct BluetoothPeerAddress: Hashable {
    private let normalized: String

    init?(_ address: String?) {
        guard let address else { return nil }
        let separator: Character = address.contains(":") ? ":" : "-"
        let parts = address.split(separator: separator, omittingEmptySubsequences: false)
        guard parts.count == 6, parts.allSatisfy({ part in
            part.utf8.count == 2 && part.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
        }) else { return nil }
        let normalized = parts.joined().lowercased()
        guard normalized != "000000000000", normalized != "ffffffffffff" else { return nil }
        self.normalized = normalized
    }
}

struct PairedBluetoothPeer {
    let model: BluetoothModelName
    let connected: Bool
    let address: BluetoothPeerAddress?
}

struct BluetoothHIDRegistration {
    let service: BluetoothHIDService
    let address: BluetoothPeerAddress?
}

struct ConnectedBluetoothHIDBattery: Encodable, Equatable, Sendable {
    enum State: String, Encodable, Sendable {
        case observed, pairedInventoryUnavailable, noConnectedPairedPeer, multipleConnectedPairedPeers
        case peerAddressUnavailable, noAddressMatchedService, notPublished, invalidOrConflictingProperties
    }

    let state: State
    let peerNameSlotSuffix: Int?
    let addressMatchedServices: Int?
    let percent: Int?

    private init(_ state: State, peerNameSlotSuffix: Int? = nil, addressMatchedServices: Int? = nil, percent: Int? = nil) {
        self.state = state
        self.peerNameSlotSuffix = peerNameSlotSuffix
        self.addressMatchedServices = addressMatchedServices
        self.percent = percent
    }

    static func resolve(peers: [PairedBluetoothPeer]?, registrations: [BluetoothHIDRegistration]) -> Self {
        guard let peers else { return Self(.pairedInventoryUnavailable) }
        let connected = peers.filter(\.connected)
        guard let peer = connected.first else { return Self(.noConnectedPairedPeer) }
        guard connected.count == 1 else { return Self(.multipleConnectedPairedPeers) }
        let suffix = peer.model.slotSuffix
        guard let address = peer.address else { return Self(.peerAddressUnavailable, peerNameSlotSuffix: suffix) }
        let matching = registrations.filter { $0.address == address }.map(\.service)
        guard !matching.isEmpty else { return Self(.noAddressMatchedService, peerNameSlotSuffix: suffix, addressMatchedServices: 0) }
        let values = Set(matching.compactMap(\.batteryPercent))
        let state: State
        if matching.contains(where: { $0.batteryPercentProperty == .invalid }) || values.count > 1 {
            state = .invalidOrConflictingProperties
        } else {
            state = values.isEmpty ? .notPublished : .observed
        }
        return Self(state, peerNameSlotSuffix: suffix, addressMatchedServices: matching.count,
                    percent: state == .observed ? values.first : nil)
    }
}

package struct HostBluetoothBattery: Encodable, Sendable {
    enum Source: String, Encodable, Sendable { case bluetoothHIDProperty, bluetoothGATTBatteryLevel }

    let observation: String
    let source: Source?
    let peerNameSlotSuffix: Int?
    let connectedHIDBattery: ConnectedBluetoothHIDBattery?
    let bluetoothGATT: BluetoothBatteryReading?
    let bluetoothInventoryError: String?
    package let percent: Int?

    @MainActor
    package static func observe() async -> Self {
        await resolve(inventory: Result { try HostBluetooth.observe() }) {
            await BluetoothBatteryReading.observe()
        }
    }

    @MainActor
    static func resolve(inventory: Result<HostBluetooth, any Error>,
                        readGATT: () async -> BluetoothBatteryReading) async -> Self {
        let host = try? inventory.get()
        let inventoryError: String?
        if case .failure(let error) = inventory { inventoryError = String(describing: error) }
        else { inventoryError = nil }
        let hid = host?.connectedHIDBattery
        if (host?.matchingConnectedPeers ?? 0) > 1 {
            return Self(observation: "multipleConnectedPairedPeers", source: nil, peerNameSlotSuffix: nil,
                        connectedHIDBattery: hid, bluetoothGATT: nil, bluetoothInventoryError: inventoryError, percent: nil)
        }
        if let hid, let percent = hid.percent {
            return Self(observation: "observed", source: .bluetoothHIDProperty, peerNameSlotSuffix: hid.peerNameSlotSuffix,
                        connectedHIDBattery: hid, bluetoothGATT: nil, bluetoothInventoryError: inventoryError, percent: percent)
        }
        let gatt = await readGATT()
        if let pairedSuffix = hid?.peerNameSlotSuffix, let gattSuffix = gatt.peerNameSlotSuffix, pairedSuffix != gattSuffix {
            return Self(observation: "conflictingBluetoothPeerNames", source: nil, peerNameSlotSuffix: nil,
                        connectedHIDBattery: hid, bluetoothGATT: gatt, bluetoothInventoryError: inventoryError, percent: nil)
        }
        return Self(observation: gatt.state.rawValue, source: gatt.percent == nil ? nil : .bluetoothGATTBatteryLevel,
                    peerNameSlotSuffix: gatt.peerNameSlotSuffix,
                    connectedHIDBattery: hid, bluetoothGATT: gatt, bluetoothInventoryError: inventoryError, percent: gatt.percent)
    }
}
