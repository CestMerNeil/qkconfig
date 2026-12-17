import Foundation

package struct WiredModeObservation: Encodable, Equatable, Sendable {
    enum State: String, Encodable, Sendable {
        case inventoryUnavailable, noBoard, multipleBoards, unverifiedBoard
        case insufficientTime, checking, confirmed, queryFailed, checkCancelled
    }

    let state: State
    let boardInputMode: String
    let locationID: UInt32?
    let usbRelease: Int?
    let startedAt: String?
    let completedAt: String?
    let error: String?

    init(_ state: State, target: USBPresence.Device? = nil, startedAt: Date? = nil,
         completedAt: Date? = nil, error: String? = nil) {
        self.state = state
        boardInputMode = state == .confirmed ? "wired" : "unknown"
        locationID = target?.usb.locationID
        usbRelease = target?.usb.bcdDevice
        self.startedAt = startedAt?.ISO8601Format(.init(includingFractionalSeconds: true))
        self.completedAt = completedAt?.ISO8601Format(.init(includingFractionalSeconds: true))
        self.error = error
    }
}

/// Check the wired-only firmware-header transaction alongside passive host polling.
@MainActor
package final class WiredModeTimeline {
    typealias Check = @Sendable (USBPresence.Device, @escaping @Sendable (String) -> Void) async throws -> Void

    private let check: Check
    private var target: USBPresence.Device?
    private var task: Task<Void, Never>?
    private var observation: WiredModeObservation?
    private var previousCompletion: ContinuousClock.Instant?

    package convenience init() { self.init(check: Self.checkHardware) }

    init(check: @escaping Check) { self.check = check }

    package func sample(_ host: HostTransportStatus, deadline: ContinuousClock.Instant? = nil,
                        log: @escaping @Sendable (String) -> Void) -> WiredModeObservation {
        guard let devices = host.usbDevices else {
            select(nil)
            return .init(.inventoryUnavailable, error: host.usbInventoryError)
        }
        let boards = devices.map(\.device).filter { $0.product == .keyboard }
        guard let board = boards.first else {
            select(nil)
            return .init(.noBoard)
        }
        guard boards.count == 1 else {
            select(nil)
            return .init(.multipleBoards)
        }
        guard board.configurationCandidate else {
            select(nil)
            return .init(.unverifiedBoard, target: board)
        }

        select(board)
        if task == nil {
            let now = ContinuousClock.now
            if let deadline, now.duration(to: deadline) <= HIDTransport.minimumReadIdleTime {
                return observation ?? .init(.insufficientTime, target: board)
            }
            if (previousCompletion?.duration(to: now) ?? .seconds(1)) >= .seconds(1) {
                start(board, log: log)
            }
        }
        return observation ?? .init(.checking, target: board)
    }

    package func cancel() { task?.cancel() }

    package func finish() async -> WiredModeObservation? {
        guard let task else { return observation }
        task.cancel()
        await task.value
        return observation ?? target.map { .init(.checkCancelled, target: $0) }
    }

    private func select(_ device: USBPresence.Device?) {
        guard device != target else { return }
        target = device
        task?.cancel()
        observation = nil
        previousCompletion = nil
    }

    private func start(_ device: USBPresence.Device, log: @escaping @Sendable (String) -> Void) {
        let started = Date()
        task = Task { [check, weak self] in
            let result: WiredModeObservation
            do {
                try Task.checkCancellation()
                try await check(device, log)
                result = .init(.confirmed, target: device, startedAt: started, completedAt: Date())
            } catch {
                result = .init(.queryFailed, target: device, startedAt: started, completedAt: Date(),
                               error: String(describing: error))
            }
            guard let self else { return }
            task = nil
            guard !Task.isCancelled, target == device else { return }
            previousCompletion = .now
            observation = result
        }
    }

    nonisolated private static func checkHardware(_ device: USBPresence.Device, log: @escaping @Sendable (String) -> Void) async throws {
        let header = try await HIDTransport.firmwareHeader(device.interfaces, log: log)
        guard header.releaseMatchesUSB else { throw QKError("固件标头版本和 USB 版本不同") }
        let boards = try USBPresence.observe(location: device.usb.locationID).devices.filter { $0.product == .keyboard }
        guard boards == [device] else { throw QKError("读取固件标头期间板身的 USB 接口发生变化") }
    }
}
