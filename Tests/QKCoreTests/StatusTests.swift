import Foundation
import Testing
@testable import QKCore

@Test func coreBluetoothServiceMatchesKeepOnlyExactQKNames() throws {
    let matches = ConnectedBluetoothServices.ServiceMatches(serviceUUID: "180F",
        names: ["QK65V2 BT3", "Other Keyboard", "qk65v2 bt1", "QK65V2", "QK65V2 BT3", "QK65V2 BT4",
                "QK65V2 Classic", "QK65V2 2.4G", "QK65V2 BT1 (nearby)"])
    #expect(matches.matchingNamedPeripherals == 4)
    #expect(matches.nameSlotSuffixes == [1, 3, 3])
    #expect(matches.serviceUUID == "180F")
    let data = try JSONEncoder().encode(matches)
    let output = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(output.keys) == ["serviceUUID", "matchingNamedPeripherals", "nameSlotSuffixes"])
    #expect(ConnectedBluetoothServices.ServiceMatches(serviceUUID: "1812", names: []).matchingNamedPeripherals == 0)
}

@Test func keyLightingDecodesTaggedColorsWithoutTreatingTheMarkerAsColor() throws {
    var data = Data(count: 576)
    data.replaceSubrange((22 * 4)..<(23 * 4), with: [22, 23, 57, 106])
    data.replaceSubrange((33 * 4)..<(34 * 4), with: [34, 1, 2, 3])
    data[572] = 143
    let unmarked = try KeyLightingReadback(PagedRead(bytes: data, accumulator: 0))
    #expect(unmarked.storedColors == nil)
    data[574] = 0xaa
    data[575] = 0x55
    let marked = try KeyLightingReadback(PagedRead(bytes: data, accumulator: 0))
    #expect(marked.page.hostFormatMarkerHex == "aa55")
    #expect(marked.storedColors == [IndexedLightColor(index: 22, channels: [23, 57, 106])])
    #expect(throws: QKError.self) {
        try KeyLightingReadback(PagedRead(bytes: data.dropLast(), accumulator: 0))
    }
}

@Test func emptyProfileDoesNotImplyBlackOrPoweredOff() {
    let blank = PagedRead(bytes: Data(count: 64), accumulator: 0)
    let pages = SavedStatusPages(lighting: blank, settings: blank)
    #expect(pages.lightingPage.allZero && pages.storedLightingProfile == nil)
    #expect(pages.storedDisplayFormats == nil)
    #expect(pages.storedWirelessSleep == nil && pages.storedDebounce == nil)
}

@Test func decodeStoredFieldsOnlyUnderTheirOwnMarker() {
    var light = Data(count: 64), settings = Data(count: 64)
    light.replaceSubrange(0..<4, with: [3, 7, 8, 9])
    light.replaceSubrange(8..<12, with: [1, 2, 3, 4])
    light.replaceSubrange(14..<16, with: [0xaa, 0x55])
    settings.replaceSubrange(6..<9, with: [1, 0, 3])
    settings.replaceSubrange(9..<11, with: [0, 1])
    settings.replaceSubrange(62..<64, with: [0xaa, 0x55])
    let pages = SavedStatusPages(lighting: PagedRead(bytes: light, accumulator: 400),
                                 settings: PagedRead(bytes: settings, accumulator: 300))
    #expect(pages.storedLightingProfile?.rgb == [7, 8, 9])
    #expect(pages.storedLightingProfile?.modeName == "循环")
    #expect(pages.storedLightingProfile?.configurableFields == [.brightness, .speed])
    #expect(pages.storedLightingProfile?.brightnessCode == 2 && pages.storedLightingProfile?.speedCode == 3)
    #expect(pages.storedDisplayFormats?.timeFormat == "24-hour" && pages.storedDisplayFormats?.dateOrder == "day/month")
    #expect(pages.storedWirelessSleep?.code == 1 && pages.storedWirelessSleep?.idleTimeoutSeconds == 120)
    #expect(pages.storedDebounce?.code == 3 && pages.storedDebounce?.requiredStableScans == 10)
    let reversed = DisplayFormats(timeCode: 1, dateCode: 0)
    #expect(reversed.timeFormat == "12-hour" && reversed.dateOrder == "month/day")
    #expect(DisplayFormats(timeCode: 6, dateCode: 9).dateOrder == nil)
}

@Test func namesOnlyKnownLightingPresetsAndKeepsUnknownModeCodes() {
    let blank = PagedRead(bytes: Data(count: 64), accumulator: 0)
    let modes: [(UInt8, String?, [LightingProfile.Field]?)] = [
        (0, "关闭", []), (1, "波纹", [.brightness, .speed, .color]),
        (2, "呼吸", [.brightness, .speed, .color]), (3, "循环", [.brightness, .speed]),
        (4, "常亮", [.brightness, .color]), (5, "延伸", [.brightness, .speed, .color]),
        (0xff, nil, nil)
    ]
    for (code, name, fields) in modes {
        var data = Data(count: 64)
        data[0] = code
        data.replaceSubrange(14..<16, with: [0xaa, 0x55])
        let pages = SavedStatusPages(lighting: PagedRead(bytes: data, accumulator: 0), settings: blank)
        #expect(pages.storedLightingProfile?.modeCode == code)
        #expect(pages.storedLightingProfile?.modeName == name)
        #expect(pages.storedLightingProfile?.configurableFields == fields)
    }
}

@Test func savedSettingsInterpretKnownCodesAndPreserveUnrecognizedCodes() {
    #expect((0...3).map { WirelessSleepSetting(code: $0).idleTimeoutSeconds } == [60, 120, 300, 600])
    #expect((1...5).map { DebounceSetting(code: $0).requiredStableScans } == [3, 5, 10, 20, 30])
    var data = Data(count: 65)
    data[7] = 0xff
    data[9] = 0
    data.replaceSubrange(63..<65, with: [0xaa, 0x55])
    let pages = SavedStatusPages(lighting: PagedRead(bytes: Data(count: 64), accumulator: 0),
                                 settings: PagedRead(bytes: data.dropFirst(), accumulator: 0))
    #expect(pages.storedWirelessSleep?.code == 0xff && pages.storedWirelessSleep?.idleTimeoutSeconds == nil)
    #expect(pages.storedDebounce?.code == 0 && pages.storedDebounce?.requiredStableScans == nil)
}

@Test func absentOrInconsistentBatteryDoesNotProduceAPercentage() throws {
    #expect(BatteryObservation(observed: [], interfaces: [0, 1, 2, 3]).percent == nil)
    #expect(BatteryObservation(observed: [0, 0], interfaces: [0, 1]).percent == 0)
    #expect(BatteryObservation(observed: [101], interfaces: [0]).percent == nil)
    #expect(BatteryObservation(observed: [255], interfaces: [0]).percent == nil)
    #expect(BatteryObservation(observed: [22, 23], interfaces: [0, 1]).percent == nil)
    let absent = BatteryObservation(observed: [], interfaces: [])
    let model = try #require(BluetoothModelName("QK65V2 BT3"))
    let bluetooth = HostBluetooth(services: [], peers: [(model, true)])
    let status = BoardStatus(interfaces: [], bluetooth: bluetooth, battery: absent, pages: nil)
    #expect(status.boardInputMode == "unknown" && status.boardBluetoothSlot == "unknown")
    #expect(status.bluetoothOnThisMac.matchingConnectedPeers == 1)
}

@Test func failedWiredQueryPreservesIndependentHostObservations() throws {
    let model = try #require(BluetoothModelName("QK65V2 BT2"))
    let service = BluetoothHIDService(transport: "BluetoothLowEnergy", model: model, batteryProperty: NSNumber(value: 77))
    let bluetooth = HostBluetooth(services: [service], peers: [(model, true)])
    let receiver = USBInfo(product: "QK65V2 2.4G", manufacturer: nil, vendorID: 0x05ac, productID: 0x024f,
        bcdDevice: 0x0135, bcdUSB: 0x0110, configuration: 1, maxPacketSize0: 8, locationID: 1)
    let gatt = ConnectedBluetoothServices(authorization: .allowed, state: .observed, connectedServiceMatches: [
        .init(serviceUUID: BluetoothGATT.hidService, names: ["QK65V2 BT2"]),
        .init(serviceUUID: BluetoothGATT.batteryService, names: ["QK65V2 BT2", "QK65V2 BT3"])
    ])
    let status = BoardStatus(interfaces: [], bluetooth: bluetooth,
        battery: BatteryObservation(observed: [], interfaces: []), pages: nil,
        attachedReceivers: [receiver], wiredQueryError: "exclusive access", bluetoothServices: gatt)
    let encoded = try JSONEncoder().encode(status)
    let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    let host = try #require(object["bluetoothOnThisMac"] as? [String: Any])
    #expect(object["wiredQueryError"] as? String == "exclusive access")
    #expect(object["boardInputMode"] as? String == "unknown")
    #expect(object["modeEvidence"] as? String == "wiredQueryFailed")
    #expect(object["boardBluetoothSlot"] as? String == "unknown")
    #expect(object["receiverLink"] as? String == "unknown")
    #expect(host["connectedNameSlotSuffixes"] as? [Int] == [2])
    #expect(host["matchingHIDServices"] as? Int == 1)
    let hostLink = try #require(object["bluetoothLinkOnThisMac"] as? [String: Any])
    #expect(hostLink["state"] as? String == "connected")
    #expect(hostLink["connectedSources"] as? [String] == ["pairedPeerConnection", "connectedHIDService", "connectedBatteryService"])
    #expect(hostLink["observedNameSlotSuffixes"] as? [Int] == [2, 3])
    #expect((object["bluetoothServicesOnThisMac"] as? [String: Any])?["state"] as? String == "observed")
    let services = try #require(host["registeredHIDServices"] as? [[String: Any]])
    #expect(services.first?["batteryPercent"] as? Int == 77)
    #expect(services.first?["nameSlotSuffix"] as? Int == 2)
    #expect((object["battery"] as? [String: Any])?["percent"] == nil)
    #expect((object["attachedReceivers"] as? [[String: Any]])?.count == 1)
    #expect(object["savedPages"] == nil)
}

@Test func bluetoothLinkRequiresConnectionEvidenceAndReportsWhichQueriesRan() throws {
    let model = try #require(BluetoothModelName("QK65V2 BT1"))
    let registered = BluetoothHIDService(transport: "BluetoothLowEnergy", model: model, batteryProperty: NSNumber(value: 80))
    let noInventory = HostBluetooth(services: [registered], peers: nil)
    let denied = ConnectedBluetoothServices(authorization: .denied, state: .unauthorized, connectedServiceMatches: nil)
    let unavailable = HostBluetoothLink(paired: noInventory, gatt: denied)
    #expect(unavailable.state == .unavailable && unavailable.checkedSources.isEmpty)
    #expect(unavailable.observedNameSlotSuffixes.isEmpty)

    let disconnected = HostBluetooth(services: [registered], peers: [(model, false)])
    let partial = HostBluetoothLink(paired: disconnected, gatt: denied)
    #expect(partial.state == .notObserved && partial.checkedSources == [.pairedPeerConnection])
    #expect(partial.connectedSources.isEmpty && partial.observedNameSlotSuffixes.isEmpty)

    let connected = ConnectedBluetoothServices(authorization: .allowed, state: .observed, connectedServiceMatches: [
        .init(serviceUUID: BluetoothGATT.hidService, names: ["QK65V2"]),
        .init(serviceUUID: BluetoothGATT.batteryService, names: ["Other Keyboard"])
    ])
    let gattOnly = HostBluetoothLink(paired: noInventory, gatt: connected)
    #expect(gattOnly.state == .connected && gattOnly.connectedSources == [.connectedHIDService])
    #expect(gattOnly.checkedSources == [.connectedHIDService, .connectedBatteryService])
    #expect(gattOnly.observedNameSlotSuffixes.isEmpty)
}

@Test func watchedHostStatusKeepsConnectedServiceEvidenceWhenOtherInventoriesFail() throws {
    let hid = ConnectedBluetoothServices.ServiceMatches(serviceUUID: BluetoothGATT.hidService, names: ["QK65V2 BT2"])
    let gatt = ConnectedBluetoothServices(authorization: .allowed, state: .observed, connectedServiceMatches: [hid])
    let before = HostTransportStatus(usb: .success([]), bluetooth: .failure(QKError("Bluetooth registry unavailable")),
                                      services: gatt)
    let during = HostTransportStatus(usb: .failure(QKError("USB registry unavailable")),
                                      bluetooth: .failure(QKError("Bluetooth registry unavailable")), services: gatt)
    #expect(during != before)
    #expect(during.usbDevices == nil && before.usbDevices == [])
    #expect(during.bluetoothLinkOnThisMac.connectedSources == [.connectedHIDService])
    #expect(during.bluetoothLinkOnThisMac.observedNameSlotSuffixes == [2])
    let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(during)) as? [String: Any])
    #expect(object["usbInventoryError"] as? String == "USB registry unavailable")
    #expect(object["bluetoothInventoryError"] as? String == "Bluetooth registry unavailable")
    #expect(object["boardInputMode"] == nil && object["boardBluetoothSlot"] == nil)
}

@Test func watchedHostStatusRecordsNamedPeerTransitionsSeparatelyFromAStoredBatteryProperty() throws {
    let model = try #require(BluetoothModelName("QK65V2 BT1"))
    let battery = BluetoothHIDService(transport: "BluetoothLowEnergy", model: model, batteryProperty: NSNumber(value: 77))
    let gatt = ConnectedBluetoothServices(authorization: .allowed, state: .observed, connectedServiceMatches: [
        .init(serviceUUID: BluetoothGATT.hidService, names: []),
        .init(serviceUUID: BluetoothGATT.batteryService, names: [])
    ])
    let disconnected = HostBluetooth(services: [battery], peers: [(model, false)])
    let connected = HostBluetooth(services: [battery], peers: [(model, true)])
    let initial = HostTransportStatus(usb: .success([]), bluetooth: .success(disconnected), services: gatt)
    let repeatRead = HostTransportStatus(usb: .success([]), bluetooth: .success(disconnected), services: gatt)
    let transition = HostTransportStatus(usb: .success([]), bluetooth: .success(connected), services: gatt)
    #expect(initial == repeatRead && initial != transition)
    #expect(initial.bluetoothLinkOnThisMac.state == .notObserved)
    #expect(transition.bluetoothLinkOnThisMac.state == .connected)
    #expect(transition.bluetoothLinkOnThisMac.observedNameSlotSuffixes == [1])
    #expect(transition.bluetoothOnThisMac?.registeredHIDServices.first?.batteryPercent == 77)
}

@Test func bluetoothBatteryPercentRequiresAnIntegerInRangeAndKeepsTheHIDSource() throws {
    let model = try #require(BluetoothModelName("QK65V2 BT1"))
    for value in [0, 77, 100] {
        let reported = BluetoothHIDService(transport: "Bluetooth", model: model, batteryProperty: NSNumber(value: value))
        #expect(reported.batteryPercent == value && reported.batteryPercentProperty == .published)
    }
    let absent = BluetoothHIDService(transport: "Bluetooth", model: model)
    #expect(absent.batteryPercent == nil && absent.batteryPercentProperty == .notPublished)
    let invalidValues: [Any] = [
        "77", NSNumber(value: true), NSNumber(value: 76.5), NSNumber(value: -1), NSNumber(value: 101), NSNumber(value: 255)
    ]
    for value in invalidValues {
        let invalid = BluetoothHIDService(transport: "Bluetooth", model: model, batteryProperty: value)
        #expect(invalid.batteryPercent == nil && invalid.batteryPercentProperty == .invalid)
    }
}

@Test func bluetoothBatteryReportDeclarationsDoNotProduceABatteryValue() throws {
    let model = try #require(BluetoothModelName("QK65V2"))
    let controls: [UInt8] = [0x05, 0x06, 0x09, 0x01, 0xa1, 0x01, 0x15, 0, 0x25, 100, 0x75, 8]
    let reports: [UInt8] = [0x85, 1, 0x95, 1, 0x09, 0x20, 0x81, 0x02, // Input, data/variable.
                            0x85, 2, 0x95, 2, 0x19, 0x1f, 0x29, 0x20, 0xb1, 0x02] // Feature, usage range.
    let service = BluetoothHIDService(transport: "BluetoothLowEnergy", model: model,
        reportDescriptor: Data(controls + reports + [0xc0]))
    #expect(service.batteryStrengthReportKinds == [.input, .feature])
    #expect(service.batteryPercent == nil && service.batteryPercentProperty == .notPublished)

    let irrelevantReports: [UInt8] = [0x95, 1, 0x09, 0x20, 0x81, 0x03, // Constant input.
                                     0x09, 0x20, 0xb1, 0x00, // Array feature.
                                     0x09, 0x20, 0x91, 0x02, // Output.
                                     0x19, 0x1f, 0x29, 0x20, 0xb1, 0x02] // Range entry beyond report count.
    let unrelated = BluetoothHIDService(transport: "Bluetooth", model: model,
        reportDescriptor: Data(controls + irrelevantReports + [0xc0]))
    #expect(unrelated.batteryStrengthReportKinds == [])
    let malformed = BluetoothHIDService(transport: "Bluetooth", model: model, reportDescriptor: Data([0x05]))
    #expect(malformed.batteryStrengthReportKinds == nil)
}

@Test func pairedBluetoothNamesKeepOnlyKnownModelAndSlotSuffix() {
    #expect(BluetoothModelName("QK65V2 BT") != nil && BluetoothModelName("QK65V2 BT")?.slotSuffix == nil)
    #expect(BluetoothModelName("QK65v2 BT2")?.slotSuffix == 2)
    #expect(BluetoothModelName("QK65V2 BT4") == nil)
    #expect(BluetoothModelName("QK65v2 Classic") == nil)
}

@Test func hostLayoutAcceptsOnlyTheFF13LayoutNotification() {
    var report = [UInt8](repeating: 0, count: 64)
    report.replaceSubrange(0..<4, with: [5, 0xb1, 0xa6, 1])
    #expect(report.withUnsafeBufferPointer { HostLayout(report: $0) } == .mac)
    report[3] = 0
    report[4] = 0x44
    report[63] = 0x7f
    #expect(report.withUnsafeBufferPointer { HostLayout(report: $0) } == .windows)
    report[3] = 2
    #expect(report.withUnsafeBufferPointer { HostLayout(report: $0) } == nil)
    #expect([5, 0xb1, 0xa6, 1].withUnsafeBufferPointer { HostLayout(report: $0) } == nil)
    report[0] = 0
    report[3] = 1
    #expect(report.withUnsafeBufferPointer { HostLayout(report: $0) } == nil)
}

@Test func hostLayoutObservationKeepsOnlyReportsFromTheCurrentReadWindow() {
    let notifications = HostLayoutNotifications()
    notifications.record(.windows, at: 99)
    #expect(notifications.value == nil)
    notifications.begin(at: 100)
    notifications.record(.windows, at: 99)
    #expect(notifications.value == nil)
    notifications.record(.mac, at: 102)
    notifications.record(.windows, at: 101)
    #expect(notifications.value == .mac)
    notifications.begin(at: 150)
    notifications.record(.mac, at: 120)
    #expect(notifications.value == nil)
    notifications.record(.windows, at: 152)
    #expect(notifications.value == .windows)
}

@Test func layoutRecoveryOnlyRepeatsSettingsForAMissingLayout() async throws {
    let settings = PagedRead(bytes: Data(count: 64), accumulator: 0)
    var attempts = 0
    let original = try await HostLayoutRecovery.observe(initial: .windows, settings: settings, log: { _ in }) {
        attempts += 1
        return (settings, .mac)
    }
    #expect(original == .windows && attempts == 0)

    let recovered = try await HostLayoutRecovery.observe(initial: nil, settings: settings, log: { _ in }) {
        attempts += 1
        return (settings, .mac)
    }
    #expect(recovered == .mac && attempts == 1)
}

@Test func layoutRecoveryRequiresMatchingSettingsAndKeepsCancellationVisible() async throws {
    let settings = PagedRead(bytes: Data(count: 64), accumulator: 10)
    let alternatives: [(PagedRead, HostLayout?)] = [
        (PagedRead(bytes: Data(repeating: 1, count: 64), accumulator: 10), .mac),
        (PagedRead(bytes: settings.bytes, accumulator: 11), .mac),
        (settings, nil)
    ]
    for observation in alternatives {
        let result = try await HostLayoutRecovery.observe(initial: nil, settings: settings, log: { _ in }) { observation }
        #expect(result == nil)
    }
    let failed = try await HostLayoutRecovery.observe(initial: nil, settings: settings, log: { _ in }) {
        throw QKError("试验中的接口忙")
    }
    #expect(failed == nil)
    await #expect(throws: CancellationError.self) {
        try await HostLayoutRecovery.observe(initial: nil, settings: settings, log: { _ in }) {
            throw CancellationError()
        }
    }
}

@Test func bluetoothHIDRegistrationReportsIdentityInItsOwnNamespace() throws {
    let reportMap = Data([0x05, 0x01, 0x09, 0x06])
    let registration = try #require(BluetoothHIDIdentity(vendorIDSource: 1, vendorID: 0x0c45,
        productID: 0xfefe, versionNumber: 0x0135, reportDescriptor: reportMap))
    let otherNamespace = BluetoothHIDIdentity(vendorIDSource: 2, vendorID: 0x0c45,
        productID: 0xfefe, versionNumber: 0x0135, reportDescriptor: reportMap)
    #expect(registration != otherNamespace)
    #expect(registration.vendorIDSource == 1 && registration.vendorID == 0x0c45 && registration.productID == 0xfefe)
    #expect(registration.versionNumber == 0x0135 && registration.reportDescriptorBytes == reportMap.count)
    let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(registration)) as? [String: Any])
    #expect(Set(json.keys) == ["vendorIDSource", "vendorID", "productID", "versionNumber",
        "reportDescriptorBytes", "reportDescriptorSHA256"])
    #expect((json["reportDescriptorSHA256"] as? String)?.count == 64)
    #expect(BluetoothHIDIdentity(vendorIDSource: true, vendorID: -1, productID: 0x10000,
        versionNumber: 1.5, reportDescriptor: Data()) == nil)
}
