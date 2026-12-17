import CryptoKit
import Foundation
@preconcurrency import IOKit.hid

extension Interface {
    var knownReceiverInputLength: Int? {
        let length: Int
        let descriptor: String
        switch number {
        case 3:
            length = 32
            descriptor = "0660ff0961a1010962150026ff009520750881020963150026ff00952075089102c0"
        case 4:
            length = 64
            descriptor = "0660ff0961a1010962150026ff009540750881020963150026ff00954075089102c0"
        default: return nil
        }
        guard usb.product == USBProduct.receiver.rawValue, usb.vendorID == 0x05ac,
              usb.productID == 0x024f, usb.bcdDevice == 0x0135, transport == "USB",
              primaryUsage == Usage(page: 0xff60, usage: 0x61), reportDescriptor.hex == descriptor,
              registryMaxBytes == Sizes(input: length, output: length, feature: 0) else { return nil }
        return length
    }
}

struct ReceiverReadTarget {
    private static let knownDescriptorSHA256 = "10210400c924272c6eaaae8b863a4e80cf61058e127fff2842e4cabaa26e1d56"

    let interfaces: [Interface]
    let descriptorSHA256: String

    static func read(location: UInt32?, log: (String) -> Void) throws -> Self {
        let groups = try DeviceRegistry.groupsByLocation(DeviceRegistry.interfaces(.receiver), location: location)
        guard let group = groups.first else { throw QKError("指定范围内没有 QK65V2 2.4G 接收器") }
        guard groups.count == 1 else { throw QKError("有多个接收器，请用 --location 选择 receiver 列出的端口") }
        guard group.map(\.number) == [0, 1, 2, 3, 4], let first = group.first,
              group.allSatisfy({ $0.sharesUSBDevice(with: first) }) else {
            throw QKError("需要同一支原配接收器的五个已核实接口")
        }
        guard group.suffix(2).allSatisfy({ $0.knownReceiverInputLength != nil }) else {
            throw QKError("接收器厂商接口与已核实的 0135 版本不同")
        }

        try Task.checkCancellation()
        let info = try USBTransport.info(first, includeProductString: true, log: log)
        let reports = try group.map { try USBTransport.reportDescriptor($0, log: log).hex }
        let descriptors = ([info.standardDeviceDescriptor.hex, info.configurationDescriptor.hex] + reports).joined()
        let fingerprint = SHA256.hash(data: Data(descriptors.utf8)).hex
        guard info.productString?.value == USBProduct.receiver.rawValue, fingerprint == knownDescriptorSHA256 else {
            throw QKError("接收器 USB 描述符与已核实的 0135 样本不同")
        }
        return Self(interfaces: group, descriptorSHA256: fingerprint)
    }

    func checkStillPresent() throws {
        let location = interfaces[0].usb.locationID
        let current = try DeviceRegistry.interfaces(.receiver).filter { $0.usb.locationID == location }
        guard current == interfaces else { throw QKError("观察期间接收器已断开或重新枚举") }
    }
}

package struct ReceiverInputObservation: Encodable, Sendable {
    let receiverDescriptorSHA256: String
    let requestedSeconds: UInt32
    let interfaces: [HIDInputCounts]
    let receiverLink = "unknown"

    package static func observe(location: UInt32?, seconds: UInt32, log: (String) -> Void) async throws -> Self {
        guard (1...60).contains(seconds) else { throw QKError("receiver watch 的观察时间须为 1 到 60 秒") }
        let target = try ReceiverReadTarget.read(location: location, log: log)
        let vendor = Array(target.interfaces.suffix(2))

        let window = ReceiverInputWindow(interfaces: vendor)
        var devices: [IOHIDDevice] = []
        defer { devices.forEach { IOHIDDeviceCancel($0) } }
        for endpoint in vendor {
            try Task.checkCancellation()
            devices.append(try open(endpoint, window: window))
        }
        window.begin()
        log("RX receiver IF3/IF4 armed for \(seconds) s")
        try await Task.sleep(for: .seconds(seconds), clock: .suspending)
        let counts = try window.finish()
        try target.checkStillPresent()
        return Self(receiverDescriptorSHA256: target.descriptorSHA256, requestedSeconds: seconds, interfaces: counts)
    }

    private static func open(_ endpoint: Interface, window: ReceiverInputWindow) throws -> IOHIDDevice {
        let device = try DeviceRegistry.receiverInputDevice(endpoint)
        let result = IOHIDDeviceOpen(device, 0)
        guard result == kIOReturnSuccess else { throw ioFailure("打开接收器厂商接口 \(endpoint.number)", result) }
        let length = endpoint.registryMaxBytes.input
        let storage = ReceiverInputBuffer(interface: endpoint.number, length: length, window: window)
        let context = Unmanaged.passUnretained(storage).toOpaque()
        IOHIDDeviceSetDispatchQueue(device, DispatchQueue(label: "qkctl.receiver-input.\(endpoint.number)"))
        // The callback ignores the payload and records only the report metadata.
        IOHIDDeviceRegisterInputReportCallback(device, storage.bytes, length, { context, status, _, type, id, _, count in
            guard let context else { return }
            let storage = Unmanaged<ReceiverInputBuffer>.fromOpaque(context).takeUnretainedValue()
            let isInput = status == kIOReturnSuccess && type == kIOHIDReportTypeInput
            storage.window.record(interface: storage.interface, isSuccessfulInput: isInput, reportID: id, length: count)
        }, context)
        IOHIDDeviceRegisterRemovalCallback(device, { context, _, _ in
            guard let context else { return }
            Unmanaged<ReceiverInputBuffer>.fromOpaque(context).takeUnretainedValue().window.markRemoved()
        }, context)
        IOHIDDeviceSetCancelHandler(device) { [device, storage] in
            withExtendedLifetime(storage) { _ = IOHIDDeviceClose(device, 0) }
        }
        IOHIDDeviceActivate(device)
        return device
    }
}

private final class ReceiverInputBuffer: @unchecked Sendable {
    let interface: Int
    let bytes: UnsafeMutablePointer<UInt8>
    let window: ReceiverInputWindow

    init(interface: Int, length: Int, window: ReceiverInputWindow) {
        self.interface = interface
        self.window = window
        bytes = .allocate(capacity: length)
    }

    deinit { bytes.deallocate() }
}

private final class ReceiverInputWindow: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int: HIDInputCounts]
    private var recording = false
    private var removed = false

    init(interfaces: [Interface]) {
        counts = Dictionary(uniqueKeysWithValues: interfaces.map {
            ($0.number, HIDInputCounts(interface: $0.number, expectedReportBytes: $0.registryMaxBytes.input))
        })
    }

    func begin() { lock.withLock { recording = true } }

    func record(interface: Int, isSuccessfulInput: Bool, reportID: UInt32, length: Int) {
        lock.withLock {
            guard recording else { return }
            counts[interface]?.record(isSuccessfulInput: isSuccessfulInput, reportID: reportID, length: length)
        }
    }

    func markRemoved() { lock.withLock { removed = true } }

    func finish() throws -> [HIDInputCounts] {
        try lock.withLock {
            recording = false
            guard !removed else { throw QKError("观察期间接收器已断开") }
            return counts.values.sorted { $0.interface < $1.interface }
        }
    }
}
