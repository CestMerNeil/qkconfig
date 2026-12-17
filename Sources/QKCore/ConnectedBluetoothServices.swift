import CoreBluetooth
import Foundation

enum BluetoothGATT {
    static let hidService = "1812"
    static let batteryService = "180F"
    static let batteryLevel = "2A19"
}

package struct ConnectedBluetoothServices: Encodable, Equatable, Sendable {
    enum Authorization: String, Encodable, Sendable {
        case allowed, notDetermined, restricted, denied, unknown

        init(_ authorization: CBManagerAuthorization) {
            switch authorization {
            case .allowedAlways: self = .allowed
            case .notDetermined: self = .notDetermined
            case .restricted: self = .restricted
            case .denied: self = .denied
            @unknown default: self = .unknown
            }
        }
    }

    enum State: String, Encodable, Sendable {
        case observed, unauthorized, poweredOff, unsupported, unknownManagerState, timedOut, cancelled
    }

    struct ServiceMatches: Encodable, Equatable, Sendable {
        let serviceUUID: String
        let matchingNamedPeripherals: Int
        let nameSlotSuffixes: [Int]

        init(serviceUUID: String, names: [String]) {
            let matches = names.compactMap(BluetoothModelName.init)
            self.serviceUUID = serviceUUID
            matchingNamedPeripherals = matches.count
            nameSlotSuffixes = matches.compactMap(\.slotSuffix).sorted()
        }
    }

    let authorization: Authorization
    let state: State
    let connectedServiceMatches: [ServiceMatches]?

    @MainActor
    package static func observe(timeout: Duration = .seconds(3)) async -> ConnectedBluetoothServices {
        let authorization = Authorization(CBManager.authorization)
        guard authorization == .allowed else {
            return ConnectedBluetoothServices(authorization: authorization, state: .unauthorized,
                                              connectedServiceMatches: nil)
        }
        return await ConnectedServiceQuery().run(wait: timeout)
    }
}

// The delegate always receives its callbacks on the main queue.
@MainActor
private final class ConnectedServiceQuery: NSObject, @preconcurrency CBCentralManagerDelegate {
    private var central: CBCentralManager?
    private var continuation: CheckedContinuation<ConnectedBluetoothServices, Never>?
    private var timeout: Task<Void, Never>?

    func run(wait: Duration) async -> ConnectedBluetoothServices {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: ConnectedBluetoothServices(authorization: .init(CBManager.authorization),
                        state: .cancelled, connectedServiceMatches: nil))
                    return
                }
                self.continuation = continuation
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: wait) }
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
        switch manager.state {
        case .poweredOn:
            // These two lists reflect existing system connections. Reading the
            // lists does not connect to a peripheral or perform GATT discovery.
            let matches = [BluetoothGATT.hidService, BluetoothGATT.batteryService].map { uuid in
                let peripherals = manager.retrieveConnectedPeripherals(withServices: [CBUUID(string: uuid)])
                return ConnectedBluetoothServices.ServiceMatches(serviceUUID: uuid, names: peripherals.compactMap(\.name))
            }
            finish(.observed, matches: matches)
        case .poweredOff:
            finish(.poweredOff)
        case .unsupported:
            finish(.unsupported)
        case .unauthorized:
            finish(.unauthorized)
        case .unknown, .resetting:
            break
        @unknown default:
            finish(.unknownManagerState)
        }
    }

    private func finish(_ state: ConnectedBluetoothServices.State,
                        matches: [ConnectedBluetoothServices.ServiceMatches]? = nil) {
        guard let pending = continuation else { return }
        continuation = nil
        timeout?.cancel()
        timeout = nil
        central?.delegate = nil
        central = nil
        pending.resume(returning: ConnectedBluetoothServices(authorization: .init(CBManager.authorization),
                                                               state: state, connectedServiceMatches: matches))
    }
}
