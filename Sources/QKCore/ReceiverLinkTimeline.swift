import Foundation

package struct ReceiverLinkTimelineSample: Encodable, Sendable {
    package struct State: Encodable, Equatable, Sendable {
        enum Availability: String, Encodable, Sendable {
            case observing, noReceiver, multipleReceivers, inventoryUnavailable, unavailable
        }

        let availability: Availability
        var session: Int?
        var locationID: UInt32?
        var receiverDescriptorSHA256: String?
        var candidates: ReceiverLinkCandidates?
        var error: String?
        let receiverLink = "unknown"
    }

    package let state: State
    var newCandidates: [ReceiverLinkCandidates.Event] = []
    var newCandidateAgesMicroseconds: [UInt64?]?
    var observedAt = Date().ISO8601Format(.init(includingFractionalSeconds: true))
}

/// Follow one verified receiver during the host monitor's sampling window.
@MainActor
package final class ReceiverLinkTimeline {
    typealias Drain = () throws -> (counts: ReceiverLinkCandidates, observedAt: Date, arrivals: [ReceiverLinkArrival])
    typealias Open = (USBPresence.Device, (String) -> Void) throws -> (fingerprint: String, drain: Drain)

    private struct Session {
        let id: Int
        let device: USBPresence.Device
        let fingerprint: String
        let drain: Drain
    }

    private let open: Open
    private var session: Session?
    private var nextSessionID = 1

    package init() { open = Self.openHardware }

    init(open: @escaping Open) { self.open = open }

    package func sample(_ status: HostTransportStatus, log: (String) -> Void) -> ReceiverLinkTimelineSample {
        guard let devices = status.usbDevices else {
            session = nil
            return .init(state: .init(availability: .inventoryUnavailable, error: status.usbInventoryError))
        }
        let receivers = devices.map(\.device).filter { $0.product == .receiver }
        guard let receiver = receivers.first else {
            session = nil
            return .init(state: .init(availability: .noReceiver))
        }
        guard receivers.count == 1 else {
            session = nil
            return .init(state: .init(availability: .multipleReceivers))
        }
        if let session, session.device == receiver { return read(session) }

        session = nil
        do {
            let opened = try open(receiver, log)
            let newSession = Session(id: nextSessionID, device: receiver, fingerprint: opened.fingerprint, drain: opened.drain)
            nextSessionID += 1
            session = newSession
            return read(newSession)
        } catch {
            return unavailable(receiver, error: error)
        }
    }

    package func finish() -> ReceiverLinkTimelineSample? {
        guard let session else { return nil }
        defer { self.session = nil }
        return read(session)
    }

    private func read(_ current: Session) -> ReceiverLinkTimelineSample {
        do {
            let batch = try current.drain()
            return .init(state: .init(availability: .observing, session: current.id, locationID: current.device.usb.locationID,
                         receiverDescriptorSHA256: current.fingerprint, candidates: batch.counts),
                         newCandidates: batch.arrivals.map(\.kind),
                         newCandidateAgesMicroseconds: batch.arrivals.isEmpty ? nil : batch.arrivals.map(\.microsecondsBeforeRead),
                         observedAt: batch.observedAt.ISO8601Format(.init(includingFractionalSeconds: true)))
        } catch {
            session = nil
            return unavailable(current.device, error: error)
        }
    }

    private func unavailable(_ receiver: USBPresence.Device, error: any Error) -> ReceiverLinkTimelineSample {
        .init(state: .init(availability: .unavailable, locationID: receiver.usb.locationID, error: String(describing: error)))
    }

    private static func openHardware(_ receiver: USBPresence.Device, log: (String) -> Void) throws -> (String, Drain) {
        let target = try ReceiverReadTarget.read(location: receiver.usb.locationID, log: log)
        guard target.interfaces == receiver.interfaces else { throw QKError("接收器已重新枚举，等待复查") }
        let device = try DeviceRegistry.receiverLinkDevice(target.interfaces[2])
        let queue = try ReceiverLinkQueue(device: device)
        log("RX receiver IF2 IN 83 report ID 5 vendor element attached")
        return (target.descriptorSHA256, {
            let batch = queue.drain()
            try target.checkStillPresent()
            return (queue.candidates, batch.observedAt, batch.arrivals)
        })
    }
}
