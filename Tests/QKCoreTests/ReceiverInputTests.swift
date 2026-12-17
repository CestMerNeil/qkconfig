import Darwin
import Foundation
import Testing
@testable import QKCore

private func receiverInterface(_ number: Int, length: Int, report: Data,
                               product: String = "QK65V2 2.4G", release: Int = 0x0135,
                               primaryUsage: Usage = Usage(page: 0xff60, usage: 0x61),
                               location: UInt32 = 1, usbRegistryID: UInt64 = 10) -> Interface {
    let usb = USBInfo(product: product, manufacturer: nil, vendorID: 0x05ac, productID: 0x024f,
                      bcdDevice: release, bcdUSB: 0x0110, configuration: 1, maxPacketSize0: 8, locationID: location)
    return Interface(registryID: UInt64(number), usbRegistryID: usbRegistryID, usb: usb, number: number,
                     interfaceSubclass: 0, interfaceProtocol: 0, transport: "USB", versionNumber: nil,
                     firmwareVersion: nil, primaryUsage: primaryUsage,
                     registryMaxBytes: Sizes(input: length, output: length, feature: 0), reportDescriptor: report)
}

@Test func receiverInputAcceptsOnlyTheVerifiedVendorEndpoints() {
    let short = Data([0x06, 0x60, 0xff, 0x09, 0x61, 0xa1, 0x01, 0x09, 0x62, 0x15, 0x00, 0x26, 0xff, 0x00,
                      0x95, 0x20, 0x75, 0x08, 0x81, 0x02, 0x09, 0x63, 0x15, 0x00, 0x26, 0xff, 0x00, 0x95,
                      0x20, 0x75, 0x08, 0x91, 0x02, 0xc0])
    var long = short
    long[15] = 0x40
    long[28] = 0x40
    #expect(receiverInterface(3, length: 32, report: short).knownReceiverInputLength == 32)
    #expect(receiverInterface(4, length: 64, report: long).knownReceiverInputLength == 64)
    #expect(receiverInterface(2, length: 32, report: short).knownReceiverInputLength == nil)
    #expect(receiverInterface(4, length: 32, report: short).knownReceiverInputLength == nil)
    #expect(receiverInterface(3, length: 32, report: long).knownReceiverInputLength == nil)
    #expect(receiverInterface(3, length: 32, report: short, product: "2.4G Dongle").knownReceiverInputLength == nil)
    #expect(receiverInterface(3, length: 32, report: short, release: 0x0136).knownReceiverInputLength == nil)
}

@Test func receiverInputCountsRequireSuccessfulUnnumberedReportsAtTheExactLength() {
    var counts = HIDInputCounts(interface: 3, expectedReportBytes: 32)
    counts.record(isSuccessfulInput: true, reportID: 0, length: 32)
    counts.record(isSuccessfulInput: false, reportID: 0, length: 32)
    counts.record(isSuccessfulInput: true, reportID: 1, length: 32)
    counts.record(isSuccessfulInput: true, reportID: 0, length: 31)
    counts.record(isSuccessfulInput: true, reportID: 0, length: 33)
    #expect(counts.matchingReports == 1)
    #expect(counts.unexpectedCallbacks == 4)
}

@Test func mixedReceiverInterfaceRequiresTheExactStockDescriptorAndCannotUseRawReportObservation() {
    let report = """
    05 0c 09 01 a1 01 85 01 19 00 2a 3c 03 15 00 26 3c 03 95 01 75 10 81 00 c0
    05 01 09 80 a1 01 85 02 05 01 19 81 29 83 15 00 25 01 95 03 75 01 81 02 95 01 75 05 81 01 c0
    05 01 09 06 a1 01 85 03 05 07 15 00 25 01 19 00 29 77 95 78 75 01 81 02 c0
    05 01 09 0e a1 01 85 06 05 0d 09 21 a1 00 05 09 09 01 95 01 75 01 15 00 25 01 81 02 05 01 09 37
    95 01 75 0f 55 0f 65 14 36 f0 f1 46 10 0e 16 f0 f1 26 10 0e 81 06 09 30 75 10 55 0d 65 13 35 00
    46 c0 5d 15 00 26 ff 7f 81 02 09 31 46 b0 36 81 02 05 0d 09 48 36 b8 0b 46 b8 0b 16 b8 0b 26 b8 0b
    81 03 c0 c0 06 ff ff 09 01 a1 01 85 05 09 01 15 00 26 ff 00 75 08 95 03 81 02 c0
    """
    let descriptor = Data(report.split(whereSeparator: \.isWhitespace).compactMap { UInt8($0, radix: 16) })
    let usage = Usage(page: 12, usage: 1)
    let original = receiverInterface(2, length: 16, report: descriptor, primaryUsage: usage)
    #expect(original.isKnownReceiverLinkInterface)
    #expect(original.knownReceiverInputLength == nil)
    #expect(!receiverInterface(2, length: 16, report: descriptor, release: 0x0121, primaryUsage: usage).isKnownReceiverLinkInterface)
    #expect(!receiverInterface(2, length: 16, report: descriptor.dropLast(), primaryUsage: usage).isKnownReceiverLinkInterface)
    #expect(!receiverInterface(3, length: 16, report: descriptor, primaryUsage: usage).isKnownReceiverLinkInterface)
}

@Test func receiverLinkCandidatesRequireTheExactThreeBytePayload() {
    var counts = ReceiverLinkCandidates()
    counts.record(payload: [0x05, 0xa6, 0xff, 1])
    counts.record(payload: [0xa6, 0xff, 2])
    counts.record(payload: [0xa6, 0x27, 0])
    #expect(counts.online == 0 && counts.offline == 0 && counts.lastEvent == nil)
    counts.record(payload: [0xa6, 0xff, 1])
    #expect(counts.online == 1 && counts.lastEvent == .online)
    counts.record(payload: [0xa6, 0xfe, 2])
    counts.record(payload: [0xa6, 0xfe])
    #expect(counts.offline == 1 && counts.lastEvent == .offline)
    #expect(counts.otherVendorValues == 4 && counts.unexpectedElementValues == 0)
}

private func receiverHostSample(
    _ devices: Result<[USBPresence.Device], any Error>
) -> HostTransportStatus {
    HostTransportStatus(usb: devices.map { $0.map { .init(device: $0, reading: .success(BatteryObservation(observed: [], interfaces: []))) } },
                        bluetooth: .success(HostBluetooth(services: [], peers: [])),
                        services: .init(authorization: .allowed, state: .observed, connectedServiceMatches: []))
}

@MainActor
@Test func receiverTimelinePreservesOrderAndStartsFreshWhenTheReceiverIsReplacedAtTheSamePort() throws {
    let first = try #require(USBPresence.Device(product: .receiver, interfaces: [receiverInterface(2, length: 16, report: Data())]))
    let replacement = try #require(USBPresence.Device(product: .receiver, interfaces: [
        receiverInterface(2, length: 16, report: Data(), usbRegistryID: 11)
    ]))
    var openings: [USBPresence.Device] = []
    let frameReadAt = Date(timeIntervalSince1970: 42)
    let timebase = mach_timebase_info_data_t(numer: 125, denom: 3)
    let timeline = ReceiverLinkTimeline { device, _ in
        openings.append(device)
        let initialReceiver = device == first
        var reads = 0
        var counts = ReceiverLinkCandidates()
        return ("fingerprint", {
            reads += 1
            let payloads: [(bytes: [UInt8], ticks: UInt64)]
            if initialReceiver && reads == 1 {
                payloads = [([0xa6, 0xff, 1], 1_000), ([0xa6, 0x27, 0], 2_000), ([0xa6, 0xfe, 2], 5_000)]
            } else if !initialReceiver && reads == 2 {
                payloads = [([0xa6, 0xff, 1], 0)]
            } else {
                payloads = []
            }
            let arrivals = payloads.compactMap { payload in
                counts.record(payload: payload.bytes).map { kind in
                    ReceiverLinkArrival(kind: kind, reportTicks: payload.ticks, readTicks: 10_000, timebase: timebase)
                }
            }
            return (counts, frameReadAt, arrivals)
        })
    }
    let firstHost = receiverHostSample(.success([first]))
    let initial = timeline.sample(firstHost, log: { _ in })
    #expect(initial.newCandidates == [.online, .offline])
    #expect(initial.newCandidateAgesMicroseconds == [375, 208])
    #expect(initial.observedAt == "1970-01-01T00:00:42.000Z")
    #expect(initial.state.session == 1 && initial.state.candidates?.otherVendorValues == 1)

    let idle = timeline.sample(firstHost, log: { _ in })
    #expect(idle.state == initial.state && idle.newCandidates.isEmpty)
    #expect(idle.newCandidateAgesMicroseconds == nil)
    let reopened = timeline.sample(receiverHostSample(.success([replacement])), log: { _ in })
    #expect(reopened.state.session == 2 && reopened.state.candidates?.online == 0 && reopened.newCandidates.isEmpty)
    #expect(openings == [first, replacement])

    let final = try #require(timeline.finish())
    #expect(final.state.session == 2 && final.newCandidates == [.online])
    #expect(final.newCandidateAgesMicroseconds == [nil])
    #expect(final.state.candidates?.online == 1 && final.state.candidates?.offline == 0)
    #expect(final.state.receiverLink == "unknown" && timeline.finish() == nil)
    let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(final)) as? [String: Any])
    #expect(Set(encoded.keys) == ["state", "observedAt", "newCandidates", "newCandidateAgesMicroseconds"])
    #expect((encoded["newCandidateAgesMicroseconds"] as? [Any])?.first is NSNull)
    let state = try #require(encoded["state"] as? [String: Any])
    #expect(state["registryID"] == nil && state["reportDescriptor"] == nil && state["receiverLink"] as? String == "unknown")
}

@Test func receiverCandidateAgeUsesTheMachTimebaseAndRejectsInvalidTimestamps() {
    let timebase = mach_timebase_info_data_t(numer: 125, denom: 3)
    #expect(ReceiverLinkArrival(kind: .offline, reportTicks: 2_000, readTicks: 26_000, timebase: timebase).microsecondsBeforeRead == 1_000)
    #expect(ReceiverLinkArrival(kind: .offline, reportTicks: 2_000, readTicks: 2_000, timebase: timebase).microsecondsBeforeRead == 0)
    #expect(ReceiverLinkArrival(kind: .offline, reportTicks: 2_001, readTicks: 2_000, timebase: timebase).microsecondsBeforeRead == nil)
    #expect(ReceiverLinkArrival(kind: .offline, reportTicks: 0, readTicks: 2_000, timebase: timebase).microsecondsBeforeRead == nil)
    #expect(ReceiverLinkArrival(kind: .offline, reportTicks: 1_000, readTicks: 2_000, timebase: .init()).microsecondsBeforeRead == nil)
}

@MainActor
@Test func receiverTimelineLeavesAmbiguousOrMissingReceiversAloneAndRetriesAClosedSession() throws {
    let first = try #require(USBPresence.Device(product: .receiver, interfaces: [receiverInterface(2, length: 16, report: Data())]))
    let second = try #require(USBPresence.Device(product: .receiver, interfaces: [receiverInterface(2, length: 16, report: Data(), location: 2)]))
    var opens = 0
    let timeline = ReceiverLinkTimeline { _, _ in
        opens += 1
        if opens == 1 { throw QKError("receiver busy") }
        let openNumber = opens
        var reads = 0
        return ("fingerprint", {
            reads += 1
            if openNumber == 2 && reads == 2 { throw QKError("receiver disconnected") }
            return (ReceiverLinkCandidates(), Date(), [])
        })
    }

    #expect(timeline.sample(receiverHostSample(.success([])), log: { _ in }).state.availability == .noReceiver)
    #expect(timeline.sample(receiverHostSample(.success([first, second])), log: { _ in }).state.availability == .multipleReceivers)
    let noInventory = timeline.sample(receiverHostSample(.failure(QKError("no registry"))), log: { _ in })
    #expect(noInventory.state.availability == .inventoryUnavailable && noInventory.state.error == "no registry")
    #expect(opens == 0)

    let host = receiverHostSample(.success([first]))
    let busy = timeline.sample(host, log: { _ in })
    #expect(busy.state.availability == .unavailable && busy.state.error == "receiver busy")
    #expect(timeline.sample(host, log: { _ in }).state.session == 1)
    let disconnected = timeline.sample(host, log: { _ in })
    #expect(disconnected.state.availability == .unavailable && disconnected.state.error == "receiver disconnected")
    #expect(disconnected.state.candidates == nil && timeline.finish() == nil)
    #expect(timeline.sample(host, log: { _ in }).state.session == 2 && opens == 3)
}
