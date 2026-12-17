import Foundation
import IOKit

package struct USBPresence: Encodable, Equatable, Sendable {
    package struct Device: Encodable, Equatable, Sendable {
        package let product: USBProduct
        package let usb: USBInfo
        package let interfaceNumbers: [Int]
        package let configurationCandidate: Bool
        // Equality includes the private registry identity of every interface.
        package let interfaces: [Interface]

        enum CodingKeys: String, CodingKey {
            case product, usb, interfaceNumbers, configurationCandidate
        }

        init?(product: USBProduct, interfaces: [Interface]) {
            guard let first = interfaces.first else { return nil }
            self.product = product
            usb = first.usb
            self.interfaces = interfaces.sorted { ($0.number, $0.registryID) < ($1.number, $1.registryID) }
            interfaceNumbers = self.interfaces.map(\.number)
            configurationCandidate = product == .keyboard && interfaceNumbers == [0, 1, 2, 3]
                && interfaces.allSatisfy { $0.sharesUSBDevice(with: first) }
                && self.interfaces.last?.stockWiredFirmware != nil
        }
    }

    package let devices: [Device]

    init(groups: [(USBProduct, [Interface])], location: UInt32?) {
        devices = groups.flatMap { product, interfaces in
            DeviceRegistry.groupsByLocation(interfaces, location: location).compactMap { Device(product: product, interfaces: $0) }
        }
    }

    static func observe(location: UInt32?, products: [USBProduct] = USBProduct.allCases) throws -> Self {
        let groups = try products.map { ($0, try DeviceRegistry.observedInterfaces($0)) }
        return Self(groups: groups, location: location)
    }
}

package struct USBRecoveryInventory: Encodable {
    struct Candidate: Encodable, Equatable {
        static let recoveryVendorID = 0x0c45
        static let recoveryProductID = 0x7140

        let vendorID: Int
        let productID: Int
        let locationID: UInt32
        let bcdDevice: Int?

        init?(vendorID: Int, productID: Int, locationID: UInt32, bcdDevice: Int?) {
            guard vendorID == Self.recoveryVendorID, productID == Self.recoveryProductID else { return nil }
            self.vendorID = vendorID
            self.productID = productID
            self.locationID = locationID
            self.bcdDevice = bcdDevice
        }
    }

    let runtimeDevices: [USBPresence.Device]
    let sonixBootloaderCandidates: [Candidate]

    init(runtime: USBPresence, candidates: [Candidate], location: UInt32?) {
        runtimeDevices = runtime.devices.filter { location == nil || $0.usb.locationID == location }
        // The Boot ROM identity is shared by SN32F29x devices.
        sonixBootloaderCandidates = candidates.filter { location == nil || $0.locationID == location }
            .sorted { $0.locationID < $1.locationID }
    }

    package static func observe(location: UInt32?) throws -> Self {
        try Self(runtime: USBPresence.observe(location: nil),
                 candidates: DeviceRegistry.sonixRecoveryCandidates(), location: location)
    }
}

/// Retain the monitor while consuming its single stream of current USB device lists.
package final class USBPresenceMonitor: Sendable {
    package let updates: AsyncThrowingStream<USBPresence, any Error>
    private let registration: USBPresenceRegistration

    package init(location: UInt32? = nil, products: [USBProduct] = USBProduct.allCases) {
        let registration = USBPresenceRegistration(location: location, products: products)
        self.registration = registration
        updates = AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuation.onTermination = { [weak registration] _ in registration?.cancel() }
            registration.start(continuation)
        }
    }

    package func cancel() { registration.cancel() }

    deinit { registration.cancel() }
}

private final class USBPresenceRegistration: @unchecked Sendable {
    typealias Continuation = AsyncThrowingStream<USBPresence, any Error>.Continuation

    // Registration, IOKit callbacks and resource release run on this serial queue.
    private let queue = DispatchQueue(label: "qkctl.usb-presence")
    private let location: UInt32?
    private let products: [USBProduct]
    private var continuation: Continuation?
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var previous: USBPresence?

    init(location: UInt32?, products: [USBProduct]) {
        self.location = location
        self.products = products
    }

    func start(_ continuation: Continuation) {
        queue.async {
            self.continuation = continuation
            do {
                try self.installNotifications()
                self.refresh()
            } catch {
                self.finish(throwing: error)
            }
        }
    }

    func cancel() { queue.async { self.finish() } }

    private func installNotifications() throws {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { throw QKError("无法创建 USB 发现通知端口") }
        self.port = port
        let context = Unmanaged.passUnretained(self).toOpaque()
        for product in products {
            for notification in [kIOTerminatedNotification, kIOFirstMatchNotification] {
                var iterator: io_iterator_t = 0
                let result = IOServiceAddMatchingNotification(port, notification, DeviceRegistry.matchingUSBInterfaces(product),
                    { context, delivered in
                        guard let context else { return }
                        let registration = Unmanaged<USBPresenceRegistration>.fromOpaque(context).takeUnretainedValue()
                        USBPresenceRegistration.drain(delivered)
                        registration.refresh()
                    }, context, &iterator)
                guard result == KERN_SUCCESS else { throw ioFailure("订阅 USB 接口增减", result) }
                iterators.append(iterator)
                // The registration isn't armed until its initial iterator has been emptied.
                Self.drain(iterator)
            }
        }
        IONotificationPortSetDispatchQueue(port, queue)
    }

    private static func drain(_ iterator: io_iterator_t) {
        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != 0 else { return }
            IOObjectRelease(entry)
        }
    }

    private func refresh() {
        guard let continuation else { return }
        do {
            // Inspect current services, so a delayed removal cannot erase a replacement at the same port.
            let current = try USBPresence.observe(location: location, products: products)
            guard current != previous else { return }
            previous = current
            continuation.yield(current)
        } catch {
            // Let the current IOKit callback batch return before releasing its iterators.
            queue.async { self.finish(throwing: error) }
        }
    }

    private func finish(throwing error: (any Error)? = nil) {
        if let port {
            IONotificationPortDestroy(port)
            self.port = nil
        }
        for iterator in iterators { IOObjectRelease(iterator) }
        iterators.removeAll()
        previous = nil
        let stream = continuation
        continuation = nil
        stream?.finish(throwing: error)
    }
}
