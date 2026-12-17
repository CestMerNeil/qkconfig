import Foundation
import Testing
@testable import QKCore

private let sampleUSB = USBInfo(product: "QK65V2", manufacturer: "SONiX", vendorID: 0x05ac,
    productID: 0x024f, bcdDevice: 0x116, bcdUSB: 0x200, configuration: 1, maxPacketSize0: 64,
    locationID: 0x1120000)

@Test func deviceDescriptorRequiresMatchingIdentityAndExactLength() throws {
    var frame: [UInt8] = [18, 1, 0, 2, 0, 0, 0, 64, 0xac, 5, 0x4f, 2, 0x16, 1, 1, 2, 0, 1]
    let result = try DeviceDescriptor(Data(frame), expected: sampleUSB)
    #expect(result.bcdDevice == 0x0116 && result.configurations == 1)
    #expect(throws: QKError.self) { try DeviceDescriptor(Data(frame.dropLast()), expected: sampleUSB) }
    frame[10] = 0
    #expect(throws: QKError.self) { try DeviceDescriptor(Data(frame), expected: sampleUSB) }
}

@Test func usbProductStringRequiresTheAdvertisedLanguageAndExactProduct() throws {
    let languageDescriptor = Data([6, 3, 9, 4, 4, 8])
    let languages = try USBProductString.languageIDs(languageDescriptor)
    #expect(languages == [0x0409, 0x0804])
    #expect(throws: QKError.self) { try USBProductString.languageIDs(Data([4, 3, 0, 0])) }
    #expect(throws: QKError.self) { try USBProductString.languageIDs(Data(languageDescriptor.dropLast())) }

    let name = USBProduct.receiver.rawValue
    let text = try #require(name.data(using: .utf16LittleEndian))
    let product = Data([UInt8(text.count + 2), 3]) + text
    let decoded = try USBProductString(product, index: 2, languageID: 0x0409, languages: languages, expected: name)
    #expect(decoded.value == name && decoded.hex == product.hex)
    #expect(throws: QKError.self) {
        try USBProductString(product, index: 2, languageID: 0x0411, languages: languages, expected: name)
    }
    #expect(throws: QKError.self) {
        try USBProductString(product, index: 2, languageID: 0x0409, languages: languages, expected: "2.4G Dongle")
    }
}

@Test func firmwareHeaderUsesItsOwnCountAndVerifiesTheDeviceIdentity() throws {
    let frame = ReadFrame.select(.firmwareHeader)
    #expect(frame.bytes.prefix(9) == Data([4, 5, 0, 0, 0, 0, 0, 0, 0]))
    var data = Data(count: 64)
    data.replaceSubrange(4..<10, with: [0xac, 5, 0x4f, 2, 0x16, 1])
    let sum = data.reduce(UInt32(0)) { $0 + UInt32($1) }
    #expect(PagedRead.acceptsAccumulator(sum, for: data, includesPrefetch: false))
    #expect(!PagedRead.acceptsAccumulator(sum + 1, for: data, includesPrefetch: false))
    let read = PagedRead(bytes: data, accumulator: sum)
    let matching = try FirmwareHeader(read, expected: sampleUSB)
    #expect(matching.flashRelease == 0x0116 && matching.releaseMatchesUSB)
    data[8] = 0x15
    let different = try FirmwareHeader(PagedRead(bytes: data, accumulator: sum - 1), expected: sampleUSB)
    #expect(different.flashRelease == 0x0115 && !different.releaseMatchesUSB)
    data[6] ^= 1
    #expect(throws: QKError.self) {
        try FirmwareHeader(PagedRead(bytes: data, accumulator: sum), expected: sampleUSB)
    }
}

@Test func configurationSeparatesReportAndUSBPacketLengths() throws {
    var frame: [UInt8] = [9,2,34,0,1,1,0,0x80,50, 9,4,3,0,1,3,0,0,0,
                          9,0x21,0x11,1,0,1,0x22,35,0, 7,5,0x83,3,64,0,1]
    let config = try ConfigurationDescriptor(Data(frame))
    let iface = try #require(config.interfaces.first)
    #expect(iface.reportDescriptorLength == 35 && iface.number == 3)
    #expect(iface.endpoints.first?.maxPacketSize == 64)
    #expect(throws: QKError.self) { try ConfigurationDescriptor(Data(frame.dropLast())) }
    frame[18] = 0
    #expect(throws: QKError.self) { try ConfigurationDescriptor(Data(frame)) }
}

private func mockInterface(usb: USBInfo = sampleUSB, page: UInt32 = 0xff13, descriptor: Data? = nil,
                           number: Int = 3, registryID: UInt64 = 1, usbRegistryID: UInt64 = 2) -> Interface {
    let data = descriptor ?? Data([6,19,255,9,1,161,1,21,0,38,255,0,117,8,149,64,9,2,129,2,9,3,145,2,10,0,255,177,2,192])
    return Interface(registryID: registryID, usbRegistryID: usbRegistryID, usb: usb, number: number, interfaceSubclass: 0, interfaceProtocol: 0,
                     transport: "USB", versionNumber: 278, firmwareVersion: nil,
                     primaryUsage: Usage(page: page, usage: 1), registryMaxBytes: Sizes(input: 64, output: 64, feature: 64),
                     reportDescriptor: data)
}

@Test func vendorFeatureGuardRequiresDescriptorAndModel() {
    #expect(mockInterface().isKnownFeatureEndpoint)
    #expect(!mockInterface(page: 0x0c).isKnownFeatureEndpoint)
    #expect(!mockInterface(descriptor: Data()).isKnownFeatureEndpoint)
    let collision = USBInfo(product: "Other", manufacturer: "SONiX", vendorID: 0x05ac, productID: 0x024f,
                            bcdDevice: 0x116, bcdUSB: 0x200, configuration: 1, maxPacketSize0: 64, locationID: 100)
    #expect(!mockInterface(usb: collision).isKnownFeatureEndpoint)
}

@Test func receiverWithASharedVIDPIDIsNeverAKeyboardFeatureTarget() {
    let receiver = USBInfo(product: USBProduct.receiver.rawValue, manufacturer: sampleUSB.manufacturer,
        vendorID: sampleUSB.vendorID, productID: sampleUSB.productID, bcdDevice: sampleUSB.bcdDevice,
        bcdUSB: sampleUSB.bcdUSB, configuration: sampleUSB.configuration, maxPacketSize0: sampleUSB.maxPacketSize0,
        locationID: sampleUSB.locationID)
    #expect(!mockInterface(usb: receiver).isKnownFeatureEndpoint)
}

@Test(arguments: StockWiredFirmware.allCases)
func stockReadProfilesKeepMacroWritesRestrictedToThePhysicalSample(firmware: StockWiredFirmware) {
    let usb = USBInfo(product: sampleUSB.product, manufacturer: sampleUSB.manufacturer, vendorID: sampleUSB.vendorID,
        productID: sampleUSB.productID, bcdDevice: firmware.rawValue, bcdUSB: sampleUSB.bcdUSB,
        configuration: sampleUSB.configuration, maxPacketSize0: sampleUSB.maxPacketSize0, locationID: sampleUSB.locationID)
    let group = (0...3).map { mockInterface(usb: usb, number: $0) }
    #expect(group.last?.stockWiredFirmware == firmware)
    #expect(mockInterface(usb: usb, descriptor: Data()).stockWiredFirmware == nil)
    #expect(USBPresence(groups: [(.keyboard, group)], location: nil).devices.first?.configurationCandidate == true)
    #expect(FF13Access.configurationRead.permits(firmware))
    #expect(FF13Access.ansi116Read.permits(firmware) == (firmware == .ansi116))
    #expect(FF13Access.macroWrite.permits(firmware) == (firmware == .ansi116))

    let page = PagedRead(bytes: Data(count: 64), accumulator: 0)
    let status = BoardStatus(interfaces: group, bluetooth: .init(services: [], peers: nil),
        battery: .init(observed: [], interfaces: []), pages: .init(lighting: page, settings: page))
    let names: [StockWiredFirmware: String] = [.ansi115: "ANSI115", .ansi116: "ANSI116", .iso125: "ISO125"]
    #expect(status.boardInputMode == "wired")
    #expect(status.modeEvidence == "inferredFromAcknowledged\(names[firmware]!)WiredDispatcher")
}

@Test func ambiguousAndMissingLocationsFail() throws {
    let secondUSB = USBInfo(product: "QK65V2", manufacturer: "SONiX", vendorID: 0x05ac, productID: 0x024f,
        bcdDevice: 0x116, bcdUSB: 0x200, configuration: 1, maxPacketSize0: 64, locationID: 100)
    let two = [mockInterface(), mockInterface(usb: secondUSB)]
    #expect(throws: QKError.self) { try DeviceRegistry.select(two, location: nil) }
    #expect(throws: QKError.self) { try DeviceRegistry.select([], location: nil) }
    #expect(throws: QKError.self) { try DeviceRegistry.select(two, location: 1) }
    #expect(try DeviceRegistry.select(two, location: 100).map(\.usb.locationID) == [100])
}

@Test func usbRecoveryInventoryKeepsCandidateIdentityAndFiltersByPort() throws {
    typealias Candidate = USBRecoveryInventory.Candidate
    let firstPort = sampleUSB.locationID
    let secondPort = firstPort + 1
    #expect(Candidate(vendorID: 0x05ac, productID: 0x024f, locationID: firstPort, bcdDevice: 0x116) == nil)
    #expect(Candidate(vendorID: 0x0c45, productID: 0x7141, locationID: firstPort, bcdDevice: nil) == nil)
    let expected = try #require(Candidate(vendorID: 0x0c45, productID: 0x7140, locationID: firstPort, bcdDevice: nil))
    let other = try #require(Candidate(vendorID: 0x0c45, productID: 0x7140, locationID: secondPort, bcdDevice: 0x100))
    let runtime = USBPresence(groups: [(.keyboard, [mockInterface()])], location: nil)
    let all = USBRecoveryInventory(runtime: runtime, candidates: [other, expected], location: nil)
    #expect(all.runtimeDevices.map(\.product) == [.keyboard])
    #expect(all.sonixBootloaderCandidates == [expected, other])
    let atSamplePort = USBRecoveryInventory(runtime: runtime, candidates: [other, expected], location: firstPort)
    #expect(atSamplePort.runtimeDevices.map(\.usb.locationID) == [firstPort])
    #expect(atSamplePort.sonixBootloaderCandidates == [expected])
    let atOtherPort = USBRecoveryInventory(runtime: runtime, candidates: [other, expected], location: secondPort)
    #expect(atOtherPort.runtimeDevices.isEmpty)
    #expect(atOtherPort.sonixBootloaderCandidates == [other])
}

@Test func usbPresenceDistinguishesProductsAndRequiresOneCompleteConfigurationCandidate() {
    let receiver = USBInfo(product: USBProduct.receiver.rawValue, manufacturer: sampleUSB.manufacturer,
        vendorID: sampleUSB.vendorID, productID: sampleUSB.productID, bcdDevice: 0x0135,
        bcdUSB: sampleUSB.bcdUSB, configuration: sampleUSB.configuration, maxPacketSize0: sampleUSB.maxPacketSize0,
        locationID: 200)
    let receiverInterfaces = (0...4).map { index in
        mockInterface(usb: receiver, page: 0xff60, number: index, registryID: UInt64(100 + index))
    }
    let boardInterfaces = (0...3).reversed().map { index in
        mockInterface(number: index, registryID: UInt64(10 + index))
    }
    let groups: [(USBProduct, [Interface])] = [(.keyboard, boardInterfaces), (.receiver, receiverInterfaces)]
    let presence = USBPresence(groups: groups, location: nil)
    #expect(presence.devices.map(\.product) == [.keyboard, .receiver])
    #expect(presence.devices.map(\.interfaceNumbers) == [[0, 1, 2, 3], [0, 1, 2, 3, 4]])
    #expect(presence.devices.map(\.configurationCandidate) == [true, false])
    #expect(USBPresence(groups: groups, location: 200).devices.map(\.product) == [.receiver])
    #expect(USBPresence(groups: groups, location: 201).devices.isEmpty)

    let partial = USBPresence(groups: [(.keyboard, Array(boardInterfaces.dropFirst()))], location: nil)
    #expect(partial.devices.first?.interfaceNumbers == [0, 1, 2])
    #expect(partial.devices.first?.configurationCandidate == false)
    let duplicate = USBPresence(groups: [(.keyboard, boardInterfaces + [mockInterface()])], location: nil)
    #expect(duplicate.devices.first?.configurationCandidate == false)
    let wrongDescriptor = Array(boardInterfaces.dropFirst()) + [mockInterface(descriptor: Data())]
    let unsupported = USBPresence(groups: [(.keyboard, wrongDescriptor)], location: nil)
    #expect(unsupported.devices.first?.configurationCandidate == false)
    let mixedConnections = Array(boardInterfaces.dropFirst()) + [mockInterface(usbRegistryID: 3)]
    let mixed = USBPresence(groups: [(.keyboard, mixedConnections)], location: nil)
    #expect(mixed.devices.first?.interfaceNumbers == [0, 1, 2, 3])
    #expect(mixed.devices.first?.configurationCandidate == false)
}

@Test func usbPresenceTreatsRepluggedInterfacesAtTheSamePortAsNewWithoutExportingTheirRegistryIDs() throws {
    let original = (0...3).map { mockInterface(number: $0, registryID: UInt64(10 + $0)) }
    let replacement = (0...3).map { mockInterface(number: $0, registryID: UInt64(20 + $0), usbRegistryID: 3) }
    let before = USBPresence(groups: [(.keyboard, original)], location: nil)
    #expect(before == USBPresence(groups: [(.keyboard, Array(original.reversed()))], location: nil))
    let disconnected = USBPresence(groups: [(.keyboard, [])], location: nil)
    #expect(before != disconnected && disconnected.devices.isEmpty)
    let after = USBPresence(groups: [(.keyboard, replacement)], location: nil)
    #expect(after != before && after.devices.first?.configurationCandidate == true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let first = try encoder.encode(before)
    #expect(try first == encoder.encode(after))
    let object = try #require(JSONSerialization.jsonObject(with: first) as? [String: [[String: Any]]])
    let device = try #require(object["devices"]?.first)
    #expect(Set(device.keys) == ["product", "usb", "interfaceNumbers", "configurationCandidate"])
}

@Test func watchedUSBBatteryRejectsInterfacesFromDifferentRegistryInstances() throws {
    let first = mockInterface(number: 1, registryID: 110, usbRegistryID: 55)
    let second = mockInterface(number: 2, registryID: 111, usbRegistryID: 56)
    let torn = try #require(USBPresence.Device(product: .keyboard, interfaces: [first, second]))
    let observed = HostTransportStatus.USBDevice.observe(torn)
    #expect(observed.battery == nil)
    #expect(observed.batteryReadError == "同一 USB 端口的 HID 登记正在变化")
}

private func wiredTimelineHost(_ devices: Result<[USBPresence.Device], any Error>) -> HostTransportStatus {
    HostTransportStatus(
        usb: devices.map { $0.map { .init(device: $0, reading: .success(BatteryObservation(observed: [], interfaces: []))) } },
        bluetooth: .success(HostBluetooth(services: [], peers: [])),
        services: .init(authorization: .allowed, state: .observed, connectedServiceMatches: []))
}

@MainActor
private func waitForWiredTimeline(_ timeline: WiredModeTimeline, host: HostTransportStatus,
                                  state: WiredModeObservation.State) async throws -> WiredModeObservation {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    repeat {
        let sample = timeline.sample(host, log: { _ in })
        if sample.state == state { return sample }
        try await Task.sleep(for: .milliseconds(5))
    } while ContinuousClock.now < deadline
    throw QKError("未取得有线观测状态 \(state.rawValue)")
}

@MainActor
@Test(arguments: [true, false])
func wiredTimelineRequiresACompletedSuccessfulQuery(succeeds: Bool) async throws {
    let board = try #require(USBPresence.Device(product: .keyboard, interfaces: (0...3).map { mockInterface(number: $0) }))
    let host = wiredTimelineHost(.success([board]))
    let timeline = WiredModeTimeline { _, _ in
        if !succeeds { throw QKError("合成独占冲突") }
    }
    defer { timeline.cancel() }
    let checking = timeline.sample(host, log: { _ in })
    #expect(checking.state == .checking && checking.boardInputMode == "unknown")
    let result = try await waitForWiredTimeline(timeline, host: host, state: succeeds ? .confirmed : .queryFailed)
    #expect(result.boardInputMode == (succeeds ? "wired" : "unknown"))
    #expect(result.locationID == board.usb.locationID && result.usbRelease == 0x0116)
    #expect(result.startedAt != nil && result.completedAt != nil)
    #expect(result.error == (succeeds ? nil : "合成独占冲突"))
    #expect(await timeline.finish() == result)
}

@MainActor
@Test func wiredTimelineDiscardsOldRepliesAndKeepsUnverifiedDevicesPassive() async throws {
    let first = try #require(USBPresence.Device(product: .keyboard, interfaces: (0...3).map { mockInterface(number: $0) }))
    let replacement = try #require(USBPresence.Device(product: .keyboard, interfaces: (0...3).map {
        mockInterface(number: $0, registryID: UInt64(100 + $0), usbRegistryID: 9)
    }))
    let partial = try #require(USBPresence.Device(product: .keyboard, interfaces: [mockInterface()]))
    let (released, release) = AsyncStream<Void>.makeStream()
    let (started, start) = AsyncStream<Void>.makeStream()
    let firstResponse = Task.detached {
        var iterator = released.makeAsyncIterator()
        _ = await iterator.next()
    }
    let timeline = WiredModeTimeline { device, _ in
        if device == first {
            start.yield(())
            await firstResponse.value // Simulate a device reply arriving after cancellation.
        } else {
            throw QKError("替换设备未应答")
        }
    }
    defer {
        release.finish()
        start.finish()
        timeline.cancel()
    }
    let log: @Sendable (String) -> Void = { _ in }
    #expect(timeline.sample(wiredTimelineHost(.failure(QKError("枚举失败"))), log: log).state == .inventoryUnavailable)
    #expect(timeline.sample(wiredTimelineHost(.success([])), log: log).state == .noBoard)
    #expect(timeline.sample(wiredTimelineHost(.success([partial])), log: log).state == .unverifiedBoard)
    #expect(timeline.sample(wiredTimelineHost(.success([first, replacement])), log: log).state == .multipleBoards)
    #expect(timeline.sample(wiredTimelineHost(.success([first])), log: log).state == .checking)
    var opening = started.makeAsyncIterator()
    _ = await opening.next()
    let newHost = wiredTimelineHost(.success([replacement]))
    #expect(timeline.sample(newHost, log: log).boardInputMode == "unknown")
    release.yield(())
    let outcome = try await waitForWiredTimeline(timeline, host: newHost, state: .queryFailed)
    #expect(outcome.error == "替换设备未应答" && outcome.boardInputMode == "unknown")
    #expect(timeline.sample(wiredTimelineHost(.success([])), log: log).completedAt == nil)
}

@MainActor
@Test func endingWiredTimelineCancelsAnUnfinishedProbe() async throws {
    let board = try #require(USBPresence.Device(product: .keyboard, interfaces: (0...3).map { mockInterface(number: $0) }))
    let timeline = WiredModeTimeline { _, _ in try await Task.sleep(for: .seconds(12)) }
    let host = wiredTimelineHost(.success([board]))
    let shortDeadline = ContinuousClock.now.advanced(by: .seconds(1))
    #expect(timeline.sample(host, deadline: shortDeadline, log: { _ in }).state == .insufficientTime)
    #expect(await timeline.finish() == nil)
    #expect(timeline.sample(host, log: { _ in }).state == .checking)
    let cancelled = await timeline.finish()
    #expect(cancelled?.state == .checkCancelled && cancelled?.boardInputMode == "unknown")
    #expect(cancelled?.completedAt == nil)
}

@Test func screenTransportChecksBothInterruptEndpoints() throws {
    let endpoints: [UInt8] = [
        7, 5, 0x03, 3, 64, 0, 1,
        7, 5, 0x84, 3, 64, 0, 1
    ]
    let header: [UInt8] = [9, 2, 32, 0, 1, 1, 0, 0x80, 50, 9, 4, 2, 0, 2, 3, 0, 0, 0]
    let frame = header + endpoints
    let read = try ScreenUSBEndpoints(ConfigurationDescriptor(Data(frame)))
    #expect(read.input.address == 0x84 && read.output.address == 0x03)

    let variants: [(Int, UInt8)] = [(11, 3), (12, 1), (20, 0x04), (21, 2), (22, 32), (29, 32)]
    for (offset, value) in variants {
        var wrong = frame
        wrong[offset] = value
        #expect(throws: QKError.self) { try ScreenUSBEndpoints(ConfigurationDescriptor(Data(wrong))) }
    }
}
