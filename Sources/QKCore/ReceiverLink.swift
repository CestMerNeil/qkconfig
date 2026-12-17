import CryptoKit
import Darwin
import Foundation
@preconcurrency import IOKit.hid

extension Interface {
    var isKnownReceiverLinkInterface: Bool {
        number == 2 && transport == "USB" && primaryUsage == Usage(page: 0x000c, usage: 1) &&
            usb.product == USBProduct.receiver.rawValue && usb.vendorID == 0x05ac &&
            usb.productID == 0x024f && usb.bcdDevice == 0x0135 &&
            SHA256.hash(data: reportDescriptor).hex == "4df614c85220c5ba9a6302460c32b3d7c8f20e041e79bc10ca7d107f5a95167d"
    }
}

struct ReceiverLinkCandidates: Encodable, Equatable, Sendable {
    enum Event: String, Encodable, Sendable { case online, offline }

    private(set) var online = 0
    private(set) var offline = 0
    private(set) var otherVendorValues = 0
    private(set) var unexpectedElementValues = 0
    private(set) var lastEvent: Event?

    @discardableResult
    mutating func record(payload: [UInt8]) -> Event? {
        switch payload {
        case [0xa6, 0xff, 1]:
            online += 1
            lastEvent = .online
            return .online
        case [0xa6, 0xfe, 2]:
            offline += 1
            lastEvent = .offline
            return .offline
        default:
            otherVendorValues += 1
            return nil
        }
    }

    @discardableResult
    mutating func record(_ value: IOHIDValue, element: IOHIDElement) -> Event? {
        guard IOHIDElementGetCookie(IOHIDValueGetElement(value)) == IOHIDElementGetCookie(element),
              IOHIDValueGetLength(value) == 3 else {
            unexpectedElementValues += 1
            return nil
        }
        return record(payload: Array(UnsafeBufferPointer(start: IOHIDValueGetBytePtr(value), count: 3)))
    }
}

struct ReceiverLinkArrival: Equatable, Sendable {
    let kind: ReceiverLinkCandidates.Event
    let microsecondsBeforeRead: UInt64?

    init(kind: ReceiverLinkCandidates.Event, reportTicks: UInt64, readTicks: UInt64, timebase: mach_timebase_info_data_t) {
        self.kind = kind
        guard reportTicks > 0, reportTicks <= readTicks, timebase.numer > 0, timebase.denom > 0 else {
            microsecondsBeforeRead = nil
            return
        }
        let microseconds = Double(readTicks - reportTicks) * Double(timebase.numer) / (1_000 * Double(timebase.denom))
        microsecondsBeforeRead = UInt64(exactly: microseconds.rounded(.down))
    }
}

package struct ReceiverLinkObservation: Encodable, Sendable {
    let receiverDescriptorSHA256: String
    let requestedSeconds: UInt32
    let interface = 2
    let endpointAddress = 0x83
    let reportID = 5
    let payloadBytes = 3
    let candidates: ReceiverLinkCandidates
    let receiverLink = "unknown"

    package static func observe(location: UInt32?, seconds: UInt32, log: (String) -> Void) async throws -> Self {
        guard (1...60).contains(seconds) else { throw QKError("receiver link-watch 的观察时间须为 1 到 60 秒") }
        let target = try ReceiverReadTarget.read(location: location, log: log)
        let device = try DeviceRegistry.receiverLinkDevice(target.interfaces[2])
        log("RX receiver IF2 IN 83 report ID 5 vendor element for \(seconds) s")
        let counts = try await collect(device: device, duration: .seconds(seconds))
        try target.checkStillPresent()
        return Self(receiverDescriptorSHA256: target.descriptorSHA256, requestedSeconds: seconds, candidates: counts)
    }

    static func vendorElement(on device: IOHIDDevice) throws -> IOHIDElement {
        let matching = [kIOHIDElementUsagePageKey: 0xffff, kIOHIDElementUsageKey: 1,
                        kIOHIDElementReportIDKey: 5] as CFDictionary
        let elements = IOHIDDeviceCopyMatchingElements(device, matching, 0) as? [IOHIDElement] ?? []
        guard elements.count == 1, let element = elements.first,
              IOHIDElementGetType(element) == kIOHIDElementTypeInput_Misc, IOHIDElementGetReportID(element) == 5,
              IOHIDElementGetUsagePage(element) == 0xffff, IOHIDElementGetUsage(element) == 1,
              IOHIDElementGetReportSize(element) == 24, IOHIDElementGetReportCount(element) == 3,
              IOHIDElementGetLogicalMin(element) == 0, IOHIDElementGetLogicalMax(element) == 255,
              let parent = IOHIDElementGetParent(element),
              IOHIDElementGetCollectionType(parent) == kIOHIDElementCollectionTypeApplication,
              IOHIDElementGetUsagePage(parent) == 0xffff, IOHIDElementGetUsage(parent) == 1 else {
            throw QKError("macOS 未公布唯一的接收器 ID 5 厂商输入字段")
        }
        return element
    }

    static func collect(device: IOHIDDevice, duration: Duration) async throws -> ReceiverLinkCandidates {
        try Task.checkCancellation()
        let queue = try ReceiverLinkQueue(device: device)
        let clock = SuspendingClock()
        let deadline = clock.now.advanced(by: duration)
        while true {
            try Task.checkCancellation()
            _ = queue.drain()
            let now = clock.now
            if now >= deadline { return queue.candidates }
            try await clock.sleep(until: min(deadline, now.advanced(by: .milliseconds(50))))
        }
    }
}

final class ReceiverLinkQueue {
    private let device: IOHIDDevice
    private let element: IOHIDElement
    private let queue: IOHIDQueue
    private let depth = 64
    private let timebase: mach_timebase_info_data_t
    private(set) var candidates = ReceiverLinkCandidates()

    init(device: IOHIDDevice) throws {
        element = try ReceiverLinkObservation.vendorElement(on: device)
        self.device = device
        var timebase = mach_timebase_info_data_t()
        _ = mach_timebase_info(&timebase)
        self.timebase = timebase
        let opened = IOHIDDeviceOpen(device, 0)
        guard opened == kIOReturnSuccess else { throw ioFailure("打开接收器链路观察接口", opened) }
        do {
            guard let queue = IOHIDQueueCreate(kCFAllocatorDefault, device, depth, IOOptionBits(kIOHIDQueueOptionsTypeEnqueueAll))
                else { throw QKError("创建接收器链路观察队列失败") }
            // Only this vendor element is registered on the mixed HID interface.
            IOHIDQueueAddElement(queue, element)
            guard IOHIDQueueContainsElement(queue, element) else { throw QKError("无法订阅接收器 ID 5 厂商字段") }
            self.queue = queue
            IOHIDQueueStart(queue)
        } catch {
            _ = IOHIDDeviceClose(device, 0)
            throw error
        }
    }

    func drain() -> (observedAt: Date, arrivals: [ReceiverLinkArrival]) {
        var events: [(kind: ReceiverLinkCandidates.Event, ticks: UInt64)] = []
        for _ in 0..<depth {
            guard let value = IOHIDQueueCopyNextValueWithTimeout(queue, 0) else { break }
            if let event = candidates.record(value, element: element) {
                events.append((event, IOHIDValueGetTimeStamp(value)))
            }
        }
        let readTicks = mach_absolute_time()
        let observedAt = Date()
        return (observedAt, events.map { ReceiverLinkArrival(kind: $0.kind, reportTicks: $0.ticks, readTicks: readTicks, timebase: timebase) })
    }

    deinit {
        IOHIDQueueStop(queue)
        _ = IOHIDDeviceClose(device, 0)
    }
}
