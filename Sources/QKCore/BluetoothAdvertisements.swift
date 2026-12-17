import CoreBluetooth
import Foundation

struct BluetoothAdvertisementMatches: Encodable, Equatable, Sendable {
    struct Name: Encodable, Equatable, Sendable {
        let advertisedName: String
        let nameSlotSuffix: Int?
        let matchingPeripheralCount: Int
        let advertisedStandardServices: [String]
    }

    let receivedAdvertisement: Bool
    let matchingPeripheralCount: Int
    let names: [Name]
}

struct BluetoothAdvertisementSamples {
    private var receivedAdvertisement = false
    private var servicesByNameAndPeripheral: [String: [UUID: Set<String>]] = [:]

    mutating func record(identifier: UUID, localName: String?, serviceUUIDs: [String]) {
        receivedAdvertisement = true
        guard let localName, BluetoothModelName(localName) != nil else { return }
        let knownServices = [BluetoothGATT.hidService, BluetoothGATT.batteryService]
        let ids = Set(serviceUUIDs.map { $0.uppercased() })
        let advertised = knownServices.filter { ids.contains($0) || ids.contains("0000\($0)-0000-1000-8000-00805F9B34FB") }
        servicesByNameAndPeripheral[localName.uppercased(), default: [:]][identifier, default: []].formUnion(advertised)
    }

    var matches: BluetoothAdvertisementMatches {
        let identifiers = Set(servicesByNameAndPeripheral.values.flatMap(\.keys))
        let names = servicesByNameAndPeripheral.sorted { $0.key < $1.key }.map { name, peers in
            BluetoothAdvertisementMatches.Name(advertisedName: name, nameSlotSuffix: BluetoothModelName(name)?.slotSuffix,
                matchingPeripheralCount: peers.count, advertisedStandardServices: Set(peers.values.flatMap { $0 }).sorted())
        }
        return .init(receivedAdvertisement: receivedAdvertisement, matchingPeripheralCount: identifiers.count, names: names)
    }
}

package struct BluetoothAdvertisementObservation: Encodable, Sendable {
    let authorization: ConnectedBluetoothServices.Authorization
    let state: ConnectedBluetoothServices.State
    let requestedSeconds: UInt32
    let matches: BluetoothAdvertisementMatches?

    @MainActor
    package static func observe(seconds: UInt32 = 8) async throws -> Self {
        guard (1...60).contains(seconds) else { throw QKError("蓝牙广播观察时间须为 1 到 60 秒") }
        let authorization = ConnectedBluetoothServices.Authorization(CBManager.authorization)
        guard authorization == .allowed else {
            return Self(authorization: authorization, state: .unauthorized, requestedSeconds: seconds, matches: nil)
        }
        return await BluetoothAdvertisementQuery(seconds: seconds).run()
    }
}

@MainActor
private final class BluetoothAdvertisementQuery: NSObject, @preconcurrency CBCentralManagerDelegate {
    private let seconds: UInt32
    private var central: CBCentralManager?
    private var pending: CheckedContinuation<BluetoothAdvertisementObservation, Never>?
    private var timeout: Task<Void, Never>?
    private var startedScan = false
    private var samples = BluetoothAdvertisementSamples()

    init(seconds: UInt32) { self.seconds = seconds }

    func run() async -> BluetoothAdvertisementObservation {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending = continuation
                guard !Task.isCancelled else {
                    finish(.cancelled)
                    return
                }
                scheduleEnd(after: .seconds(3))
                let manager = CBCentralManager(delegate: self, queue: .main,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false])
                if pending == nil { manager.delegate = nil }
                else { central = manager }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.cancelled) }
        }
    }

    func centralManagerDidUpdateState(_ manager: CBCentralManager) {
        guard pending != nil else { return }
        switch manager.state {
        case .poweredOn:
            guard !startedScan else { return }
            startedScan = true
            central = manager
            // The keyboard may omit its service list from an advertisement.
            manager.scanForPeripherals(withServices: nil, options: nil)
            scheduleEnd(after: .seconds(seconds))
        case .poweredOff:
            finish(.poweredOff)
        case .unsupported:
            finish(.unsupported)
        case .unauthorized:
            finish(.unauthorized)
        case .unknown, .resetting:
            if startedScan { finish(.unknownManagerState) }
        @unknown default:
            finish(.unknownManagerState)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi _: NSNumber) {
        guard pending != nil, startedScan else { return }
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        samples.record(identifier: peripheral.identifier, localName: name, serviceUUIDs: services.map(\.uuidString))
    }

    private func scheduleEnd(after duration: Duration) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: duration) }
            catch { return }
            guard let self else { return }
            self.finish(self.central?.isScanning == true ? .observed : .timedOut)
        }
    }

    private func finish(_ state: ConnectedBluetoothServices.State) {
        guard let continuation = pending else { return }
        pending = nil
        timeout?.cancel()
        timeout = nil
        if central?.isScanning == true { central?.stopScan() }
        central?.delegate = nil
        central = nil
        continuation.resume(returning: .init(authorization: .init(CBManager.authorization), state: state,
                                             requestedSeconds: seconds, matches: startedScan ? samples.matches : nil))
    }
}
