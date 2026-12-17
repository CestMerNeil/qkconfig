import CryptoKit
import Foundation
import IOBluetooth

struct BluetoothModelName {
    let slotSuffix: Int?

    init?(_ name: String) {
        let value = name.lowercased()
        if value == "qk65v2" || value == "qk65v2 bt" {
            slotSuffix = nil
        } else if ["qk65v2 bt1", "qk65v2 bt2", "qk65v2 bt3"].contains(value), let last = value.last {
            slotSuffix = last.wholeNumberValue
        } else { return nil }
    }
}

struct BluetoothHIDIdentity: Encodable, Equatable, Sendable {
    let vendorIDSource: UInt8?
    let vendorID: UInt16?
    let productID: UInt16?
    let versionNumber: UInt16?
    let reportDescriptorBytes: Int?
    let reportDescriptorSHA256: String?

    init?(vendorIDSource: Any?, vendorID: Any?, productID: Any?, versionNumber: Any?, reportDescriptor: Data?) {
        self.vendorIDSource = Self.number(vendorIDSource)
        self.vendorID = Self.number(vendorID)
        self.productID = Self.number(productID)
        self.versionNumber = Self.number(versionNumber)
        let descriptor = reportDescriptor.flatMap { $0.isEmpty ? nil : $0 }
        reportDescriptorBytes = descriptor?.count
        reportDescriptorSHA256 = descriptor.map { SHA256.hash(data: $0).hex }
        if self.vendorIDSource == nil && self.vendorID == nil && self.productID == nil && self.versionNumber == nil &&
            descriptor == nil {
            return nil
        }
    }

    private static func number<T: FixedWidthInteger>(_ value: Any?) -> T? {
        value.flatMap { BatteryObservation.integerValue($0) }.flatMap { T(exactly: $0) }
    }
}

struct BluetoothHIDService: Encodable, Equatable, Sendable {
    enum BatteryPropertyState: String, Encodable, Sendable {
        case published, notPublished, invalid
    }

    let transport: String
    let nameSlotSuffix: Int?
    let primaryUsage: Usage?
    let registeredIdentity: BluetoothHIDIdentity?
    let batteryPercent: Int?
    let batteryPercentProperty: BatteryPropertyState
    let batteryStrengthReportKinds: [ReportKind]?

    init(transport: String, model: BluetoothModelName, primaryUsage: Usage? = nil,
         batteryProperty: Any? = nil, reportDescriptor: Data? = nil, registeredIdentity: BluetoothHIDIdentity? = nil) {
        self.transport = transport
        nameSlotSuffix = model.slotSuffix
        self.primaryUsage = primaryUsage
        self.registeredIdentity = registeredIdentity
        if let batteryProperty {
            batteryPercent = BatteryObservation.integerValue(batteryProperty).flatMap { (0...100).contains($0) ? $0 : nil }
            batteryPercentProperty = batteryPercent == nil ? .invalid : .published
        } else {
            batteryPercent = nil
            batteryPercentProperty = .notPublished
        }
        // Describe the schema without requesting a report. Its range may differ from BatteryPercent.
        let batteryUsage = Usage(page: 0x06, usage: 0x20)
        let descriptor = reportDescriptor.flatMap { try? Descriptor($0) }
        batteryStrengthReportKinds = descriptor.map { parsed in
            [ReportKind.input, .feature].filter { kind in
                parsed.reports.contains { report in
                    report.kind == kind && report.fields.contains { field in
                        guard field.flags & 0x03 == 0x02 else { return false } // Data, Variable.
                        if field.usages.prefix(field.count).contains(batteryUsage) { return true }
                        guard let min = field.usageMinimum, let max = field.usageMaximum,
                              min.page == batteryUsage.page, max.page == batteryUsage.page,
                              min.usage <= batteryUsage.usage, batteryUsage.usage <= max.usage else { return false }
                        return Int(batteryUsage.usage - min.usage) < field.count - field.usages.count
                    }
                }
            }
        }
    }
}

package struct HostBluetooth: Encodable, Equatable, Sendable {
    let matchingHIDServices: Int
    let registeredHIDServices: [BluetoothHIDService]
    let pairedInventoryReturned: Bool
    let matchingPairedPeers: Int?
    let matchingConnectedPeers: Int?
    let pairedNameSlotSuffixes: [Int]
    let connectedNameSlotSuffixes: [Int]
    let connectedHIDBattery: ConnectedBluetoothHIDBattery?

    init(services: [BluetoothHIDService], peers: [(model: BluetoothModelName, connected: Bool)]?,
         connectedHIDBattery: ConnectedBluetoothHIDBattery? = nil) {
        matchingHIDServices = services.count
        registeredHIDServices = services
        pairedInventoryReturned = peers != nil
        matchingPairedPeers = peers?.count
        let connected = peers?.filter(\.connected)
        matchingConnectedPeers = connected?.count
        pairedNameSlotSuffixes = peers?.compactMap(\.model.slotSuffix).sorted() ?? []
        connectedNameSlotSuffixes = connected?.compactMap(\.model.slotSuffix).sorted() ?? []
        self.connectedHIDBattery = connectedHIDBattery
    }

    package static func observe() throws -> HostBluetooth {
        let registrations = try DeviceRegistry.bluetoothRegistrations()
        let peers = matchingPairedDevices()?.map { device, model in
            PairedBluetoothPeer(model: model, connected: device.isConnected(), address: BluetoothPeerAddress(device.addressString))
        }
        return HostBluetooth(services: registrations.map(\.service), peers: peers?.map { ($0.model, $0.connected) },
            connectedHIDBattery: ConnectedBluetoothHIDBattery.resolve(peers: peers, registrations: registrations))
    }

    static func matchingPairedDevices() -> [(device: IOBluetoothDevice, model: BluetoothModelName)]? {
        // name comes from the local pairing cache.
        (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice])?.compactMap { device in
            guard let name = device.name, let model = BluetoothModelName(name) else { return nil }
            return (device, model)
        }
    }

    static func hasUniquePairedPeer(named name: String) -> Bool {
        guard BluetoothModelName(name) != nil, let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
            return false
        }
        return devices.count { $0.name?.caseInsensitiveCompare(name) == .orderedSame } == 1
    }
}

struct HostBluetoothLink: Encodable, Equatable, Sendable {
    enum State: String, Encodable, Sendable {
        case connected, notObserved, unavailable
    }

    enum Source: String, Encodable, Sendable {
        case pairedPeerConnection, connectedHIDService, connectedBatteryService

        init?(serviceUUID: String) {
            switch serviceUUID {
            case BluetoothGATT.hidService: self = .connectedHIDService
            case BluetoothGATT.batteryService: self = .connectedBatteryService
            default: return nil
            }
        }
    }

    let state: State
    let checkedSources: [Source]
    let connectedSources: [Source]
    let observedNameSlotSuffixes: [Int]

    init(paired: HostBluetooth?, gatt: ConnectedBluetoothServices?) {
        var checked: [Source] = []
        var connected: [Source] = []
        var suffixes = Set<Int>()
        if let paired, let count = paired.matchingConnectedPeers {
            checked.append(.pairedPeerConnection)
            if count > 0 {
                connected.append(.pairedPeerConnection)
                suffixes.formUnion(paired.connectedNameSlotSuffixes)
            }
        }
        if gatt?.state == .observed, let matches = gatt?.connectedServiceMatches {
            for service in matches {
                guard let source = Source(serviceUUID: service.serviceUUID) else { continue }
                checked.append(source)
                if service.matchingNamedPeripherals > 0 {
                    connected.append(source)
                    suffixes.formUnion(service.nameSlotSuffixes)
                }
            }
        }
        checkedSources = checked
        connectedSources = connected
        observedNameSlotSuffixes = suffixes.sorted()
        state = !connected.isEmpty ? .connected : (checked.isEmpty ? .unavailable : .notObserved)
    }
}
