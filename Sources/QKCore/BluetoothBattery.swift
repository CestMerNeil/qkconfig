import CoreBluetooth
import Foundation

package struct BluetoothBatteryReading: Encodable, Sendable {
    enum State: String, Encodable, Sendable {
        case observed, unauthorized, poweredOff, unsupported, unknownManagerState
        case noMatchingConnectedPeripheral, ambiguousConnectedPeripherals, requiresLocalConnection, connectionInTransition
        case pairedTargetNotConfirmed
        case connectFailed, disconnected, discoveryFailed, batteryServiceMissing, ambiguousBatteryServices
        case batteryLevelMissing, ambiguousBatteryLevels, readFailed, invalidBatteryLevel, timedOut, cancelled
    }

    enum ServiceSource: String, Encodable, Sendable {
        case primary, includedByHID
    }

    let authorization: ConnectedBluetoothServices.Authorization
    let state: State
    let matchingConnectedPeripherals: Int?
    let peerNameSlotSuffix: Int?
    let localConnectionRequested: Bool
    let serviceSource: ServiceSource?
    let serviceUUID = BluetoothGATT.batteryService
    let characteristicUUID = BluetoothGATT.batteryLevel
    package let percent: Int?

    @MainActor
    package static func observe(attachLocally: Bool = false) async -> Self {
        let authorization = ConnectedBluetoothServices.Authorization(CBManager.authorization)
        guard authorization == .allowed else {
            return Self(authorization: authorization, state: .unauthorized, matchingConnectedPeripherals: nil,
                        peerNameSlotSuffix: nil, localConnectionRequested: false, serviceSource: nil, percent: nil)
        }
        return await BluetoothBatteryQuery(attachLocally: attachLocally).run()
    }
}

// CoreBluetooth owns the handles. The transaction selects the allowed next read.
struct BluetoothBatteryTransaction {
    enum Stage { case initial, attaching, services, includedService, characteristic, value, finished }
    enum LocalConnection { case connected, disconnected, inTransition }

    enum Action: Equatable {
        case attach, discoverServices, discoverIncludedBattery, discoverBatteryLevel, readBatteryLevel
        case finish(BluetoothBatteryReading.State, percent: Int? = nil)
    }

    let attachLocally: Bool
    private(set) var stage = Stage.initial
    private(set) var serviceSource: BluetoothBatteryReading.ServiceSource?

    mutating func start(connectedMatches: Int, connection: LocalConnection?, pairedOnThisMac: Bool = false) -> Action? {
        guard stage == .initial else { return nil }
        guard connectedMatches > 0 else { return complete(.noMatchingConnectedPeripheral) }
        guard connectedMatches == 1 else { return complete(.ambiguousConnectedPeripherals) }
        switch connection {
        case .connected:
            stage = .services
            return .discoverServices
        case .disconnected:
            guard attachLocally else { return complete(.requiresLocalConnection) }
            guard pairedOnThisMac else { return complete(.pairedTargetNotConfirmed) }
            stage = .attaching
            return .attach
        case .inTransition, nil:
            return complete(.connectionInTransition)
        }
    }

    mutating func localConnectionReady() -> Action? {
        guard stage == .attaching else { return nil }
        stage = .services
        return .discoverServices
    }

    mutating func foundServices(batteries: Int, hidServices: Int) -> Action? {
        guard stage == .services else { return nil }
        if batteries == 0 && hidServices == 1 {
            stage = .includedService
            return .discoverIncludedBattery
        }
        guard batteries != 0 || hidServices <= 1 else { return complete(.ambiguousBatteryServices) }
        return selectBatteryService(count: batteries, source: .primary)
    }

    mutating func foundIncludedBatteries(_ count: Int) -> Action? {
        guard stage == .includedService else { return nil }
        return selectBatteryService(count: count, source: .includedByHID)
    }

    private mutating func selectBatteryService(count: Int, source: BluetoothBatteryReading.ServiceSource) -> Action {
        guard count > 0 else { return complete(.batteryServiceMissing) }
        guard count == 1 else { return complete(.ambiguousBatteryServices) }
        serviceSource = source
        stage = .characteristic
        return .discoverBatteryLevel
    }

    mutating func foundLevels(_ count: Int, readable: Bool) -> Action? {
        guard stage == .characteristic else { return nil }
        guard count <= 1 else { return complete(.ambiguousBatteryLevels) }
        guard count == 1, readable else { return complete(.batteryLevelMissing) }
        stage = .value
        return .readBatteryLevel
    }

    mutating func receivedValue(_ value: Data?) -> Action? {
        guard stage == .value else { return nil }
        guard let value, value.count == 1, let byte = value.first, byte <= 100 else {
            return complete(.invalidBatteryLevel)
        }
        return complete(.observed, percent: Int(byte))
    }

    mutating func complete(_ state: BluetoothBatteryReading.State, percent: Int? = nil) -> Action {
        stage = .finished
        return .finish(state, percent: percent)
    }
}

@MainActor
private final class BluetoothBatteryQuery: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private let hidService = CBUUID(string: BluetoothGATT.hidService)
    private let batteryService = CBUUID(string: BluetoothGATT.batteryService)
    private let batteryLevel = CBUUID(string: BluetoothGATT.batteryLevel)
    private var transaction: BluetoothBatteryTransaction
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var hidParent: CBService?
    private var selectedService: CBService?
    private var selectedLevel: CBCharacteristic?
    private var continuation: CheckedContinuation<BluetoothBatteryReading, Never>?
    private var timeout: Task<Void, Never>?
    private var matchingConnectedPeripherals: Int?
    private var peerNameSlotSuffix: Int?
    private var localConnectionRequested = false

    init(attachLocally: Bool) {
        transaction = BluetoothBatteryTransaction(attachLocally: attachLocally)
    }

    func run() async -> BluetoothBatteryReading {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                guard !Task.isCancelled else {
                    finish(.cancelled)
                    return
                }
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(8)) }
                    catch { return }
                    self?.finish(.timedOut)
                }
                let manager = CBCentralManager(delegate: self, queue: .main,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false])
                if self.continuation == nil { manager.delegate = nil }
                else { central = manager }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.cancelled) }
        }
    }

    func centralManagerDidUpdateState(_ manager: CBCentralManager) {
        guard continuation != nil else { return }
        switch manager.state {
        case .poweredOn:
            guard transaction.stage == .initial else { return }
            central = manager
            selectPeripheral(manager)
        case .poweredOff: finish(.poweredOff)
        case .unsupported: finish(.unsupported)
        case .unauthorized: finish(.unauthorized)
        case .unknown, .resetting:
            if transaction.stage != .initial { finish(.disconnected) }
        @unknown default: finish(.unknownManagerState)
        }
    }

    private func selectPeripheral(_ manager: CBCentralManager) {
        let systemLinks = manager.retrieveConnectedPeripherals(withServices: [hidService])
            + manager.retrieveConnectedPeripherals(withServices: [batteryService])
        let matches = matchingBluetoothPeers(systemLinks.map { ($0.identifier, $0.name) })
        matchingConnectedPeripherals = matches.count
        guard matches.count == 1, let match = matches.first,
              let target = systemLinks.first(where: {
                  $0.identifier == match.key && $0.name.flatMap(BluetoothModelName.init) != nil
              }) else {
            perform(transaction.start(connectedMatches: matches.count, connection: nil))
            return
        }
        peerNameSlotSuffix = target.name.flatMap(BluetoothModelName.init)?.slotSuffix
        peripheral = target
        let connection: BluetoothBatteryTransaction.LocalConnection = switch target.state {
        case .connected: .connected
        case .disconnected: .disconnected
        default: .inTransition
        }
        let paired = transaction.attachLocally && connection == .disconnected &&
            (target.name.map { HostBluetooth.hasUniquePairedPeer(named: $0) } ?? false)
        perform(transaction.start(connectedMatches: matches.count, connection: connection, pairedOnThisMac: paired))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard continuation != nil, peripheral === self.peripheral else { return }
        perform(transaction.localConnectionReady())
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral, transaction.stage == .attaching else { return }
        finish(.connectFailed)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral else { return }
        finish(.disconnected)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard continuation != nil, peripheral === self.peripheral, transaction.stage == .services else { return }
        guard error == nil else {
            finish(.discoveryFailed)
            return
        }
        let services = peripheral.services ?? []
        let batteries = services.filter { $0.uuid == batteryService && $0.isPrimary }
        let hid = services.filter { $0.uuid == hidService && $0.isPrimary }
        selectedService = batteries.first
        hidParent = hid.first
        perform(transaction.foundServices(batteries: batteries.count, hidServices: hid.count))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverIncludedServicesFor service: CBService, error: Error?) {
        guard continuation != nil, peripheral === self.peripheral, service === hidParent,
              transaction.stage == .includedService else { return }
        guard error == nil else {
            finish(.discoveryFailed)
            return
        }
        let batteries = service.includedServices?.filter { $0.uuid == batteryService } ?? []
        selectedService = batteries.first
        perform(transaction.foundIncludedBatteries(batteries.count))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard continuation != nil, peripheral === self.peripheral, service === selectedService,
              transaction.stage == .characteristic else { return }
        guard error == nil else {
            finish(.discoveryFailed)
            return
        }
        let levels = service.characteristics?.filter { $0.uuid == batteryLevel } ?? []
        selectedLevel = levels.first
        perform(transaction.foundLevels(levels.count, readable: selectedLevel?.properties.contains(.read) == true))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard continuation != nil, peripheral === self.peripheral, characteristic === selectedLevel,
              transaction.stage == .value else { return }
        guard peripheral.state == .connected else {
            finish(.disconnected)
            return
        }
        guard error == nil else {
            finish(.readFailed)
            return
        }
        perform(transaction.receivedValue(characteristic.value))
    }

    private func perform(_ action: BluetoothBatteryTransaction.Action?) {
        guard let action else { return }
        if case .finish(let state, let percent) = action {
            finish(state, percent: percent)
            return
        }
        guard let peripheral else {
            finish(.discoveryFailed)
            return
        }
        if action != .attach && peripheral.state != .connected {
            finish(.disconnected)
            return
        }
        switch action {
        case .attach:
            guard peripheral.state == .disconnected else {
                finish(.connectionInTransition)
                return
            }
            guard let central else {
                finish(.connectFailed)
                return
            }
            localConnectionRequested = true
            central.connect(peripheral, options: nil)
        case .discoverServices:
            peripheral.delegate = self
            peripheral.discoverServices([hidService, batteryService])
        case .discoverIncludedBattery:
            guard let hidParent else {
                finish(.discoveryFailed)
                return
            }
            peripheral.discoverIncludedServices([batteryService], for: hidParent)
        case .discoverBatteryLevel:
            guard let selectedService else {
                finish(.discoveryFailed)
                return
            }
            peripheral.discoverCharacteristics([batteryLevel], for: selectedService)
        case .readBatteryLevel:
            guard let selectedLevel else {
                finish(.readFailed)
                return
            }
            peripheral.readValue(for: selectedLevel)
        case .finish:
            break
        }
    }

    private func finish(_ state: BluetoothBatteryReading.State, percent: Int? = nil) {
        guard let pending = continuation else { return }
        continuation = nil
        _ = transaction.complete(state, percent: percent)
        timeout?.cancel()
        timeout = nil
        peripheral?.delegate = nil
        central?.delegate = nil
        if localConnectionRequested, let peripheral { central?.cancelPeripheralConnection(peripheral) }
        central = nil
        peripheral = nil
        pending.resume(returning: BluetoothBatteryReading(authorization: .init(CBManager.authorization),
            state: state, matchingConnectedPeripherals: matchingConnectedPeripherals, peerNameSlotSuffix: peerNameSlotSuffix,
            localConnectionRequested: localConnectionRequested, serviceSource: transaction.serviceSource, percent: percent))
    }
}

func matchingBluetoothPeers(_ peers: [(id: UUID, name: String?)]) -> [UUID: BluetoothModelName] {
    var matches: [UUID: BluetoothModelName] = [:]
    for (id, name) in peers {
        if let name, let model = BluetoothModelName(name) { matches[id] = model }
    }
    return matches
}
