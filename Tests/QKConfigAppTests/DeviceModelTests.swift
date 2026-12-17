import Foundation
import Testing
@testable import QKCore
@testable import QKConfigApp

private func keyboard(complete: Bool = true) throws -> USBPresence.Device {
    let usb = USBInfo(product: "QK65V2", manufacturer: "SONiX", vendorID: 0x05ac, productID: 0x024f,
                      bcdDevice: 0x116, bcdUSB: 0x200, configuration: 1, maxPacketSize0: 64, locationID: 1)
    let interfaces = (0...(complete ? 3 : 2)).map { index in
        Interface(registryID: UInt64(index + 1), usbRegistryID: 10, usb: usb, number: index,
                  interfaceSubclass: 0, interfaceProtocol: 0, transport: "USB", versionNumber: 278,
                  firmwareVersion: nil, primaryUsage: Usage(page: 0xff13, usage: 1),
                  registryMaxBytes: Sizes(input: 64, output: 64, feature: 64),
                  reportDescriptor: Data([6,19,255,9,1,161,1,21,0,38,255,0,117,8,149,64,9,2,129,2,9,3,145,2,10,0,255,177,2,192]))
    }
    return try #require(USBPresence.Device(product: .keyboard, interfaces: interfaces))
}

@MainActor @Test func incompleteKeyboardNeverStartsARead() throws {
    let model = WiredDeviceModel(readConfiguration: { _ in
        Issue.record("Incomplete device was read")
        throw CancellationError()
    }, pendingRecords: { [] })
    model.select(try keyboard(complete: false))
    guard case .error = model.state else { Issue.record("Missing interface should be reported"); return }
    #expect(!model.canApplyLayout && !model.canWriteMacro && !model.canUploadScreen)
}

@MainActor @Test func staleReadCannotReplaceDisconnectedState() async throws {
    let (started, signal) = AsyncStream<Void>.makeStream()
    let (resume, gate) = AsyncStream<Void>.makeStream()
    let model = WiredDeviceModel(readConfiguration: { _ in
        signal.yield(())
        for await _ in resume { break }
        throw QKError("stale")
    }, pendingRecords: { [] })
    model.select(try keyboard())
    guard model.state.isReading else { Issue.record("Expected a read"); return }
    for await _ in started { break }
    model.select(nil)
    gate.finish()
    await model.waitForRead()
    guard case .disconnected = model.state else { Issue.record("Stale result replaced disconnected state"); return }
}

@MainActor @Test func recoveryScanFailsClosedAndAllowsRecheck() throws {
    var failed = true
    let model = WiredDeviceModel(pendingRecords: {
        if failed { throw CocoaError(.fileReadNoPermission) }
        return []
    })
    #expect(model.writesBlocked && model.recoveryScanFailed)
    failed = false
    model.scanRecovery()
    #expect(!model.writesBlocked)
}

@MainActor @Test(arguments: ["macro-legacy.json", "generalSettings-interrupted.json"])
func interruptedWriteSurvivesRelaunch(filename: String) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let record = dir.appendingPathComponent(filename)
    try Data().write(to: record)
    let model = WiredDeviceModel(pendingRecords: { try WriteRecoveryRecord.pending(in: dir) })
    #expect(model.writesBlocked && model.recoveryRecords.map(\.url.lastPathComponent) == [filename])
    #expect(!model.writeInProgress)
    #expect(FileManager.default.fileExists(atPath: record.path))
}

@MainActor @Test func pendingGeneralSettingsBlockWritesUntilReviewed() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = WiredDeviceModel(pendingRecords: { try WriteRecoveryRecord.pending(in: dir) })
    #expect(!model.writesBlocked)
    var original = Data(count: 64)
    original[8] = 2
    original.replaceSubrange(62..<64, with: [0xaa, 0x55])
    var target = original
    target[8] = 5
    let settings = try WriteRecoveryRecord.GeneralSettings(device: keyboard().usb, change: .keyboardSettings,
                                                            original: .init(original), target: .init(target))
    let file = try WriteRecoveryRecord.save(settings, in: dir)
    model.scanRecovery()
    #expect(model.writesBlocked)
    let reopened = WiredDeviceModel(pendingRecords: { try WriteRecoveryRecord.pending(in: dir) })
    let record = try #require(reopened.recoveryRecords.first)
    #expect(reopened.writesBlocked && record.operation == .generalSettings && record.isVerified)
    try FileManager.default.moveItem(at: file, to: dir.appendingPathComponent("reviewed.json"))
    reopened.scanRecovery()
    #expect(!reopened.writesBlocked)
}

@MainActor @Test func keyboardSettingsWriteTracksTheCurrentDeviceAndVerifiedValues() async throws {
    let target = try keyboard()
    var header = Data(count: 64)
    header.replaceSubrange(4..<10, with: [0xac, 0x05, 0x4f, 0x02, 0x16, 0x01])
    let firmware = try FirmwareHeader(.init(bytes: header, accumulator: PagedRead.byteSum(header)), expected: target.usb)
    var bytes = Data(count: 64)
    bytes[6] = 2
    bytes[8] = 3
    bytes.replaceSubrange(62..<64, with: [0xaa, 0x55])
    let pages = SavedStatusPages(lighting: .init(bytes: Data(count: 64), accumulator: 0),
                                 settings: .init(bytes: bytes, accumulator: PagedRead.byteSum(bytes) + 64 * 255))
    let macros = Data(count: 3072)
    let original = try WiredConfiguration(device: target.usb, firmware: firmware, layers: [], macros: MacroSummary(macros),
        savedPages: pages, boardHostLayout: nil, savedWindowsKeyLock: false, savedMacGraveSwap: false, macroBankData: macros)
    bytes[8] = 5
    let updated = original.replacingGeneralSettings(.init(bytes: bytes, accumulator: PagedRead.byteSum(bytes) + 64 * 255))
    let model = WiredDeviceModel(readConfiguration: { _ in original }, pendingRecords: { [] },
                                 writers: .init(settings: { interfaces, current, edit, _ in
        #expect(interfaces == target.interfaces && edit.sleepMinutes == nil)
        if current.savedPages.storedDebounce?.code == 5 { throw QKError("changed") }
        #expect(edit.debounce == 5)
        return updated
    }))
    let edit = KeyboardSettingsEdit(sleepMinutes: nil, debounce: 5)
    #expect(!model.canWriteKeyboardSettings(edit))
    model.select(target)
    await model.waitForRead()
    let snapshotID = try #require(model.state.snapshotID)
    model.applyProfile(.keyboardSettings(edit), snapshotID: UUID())
    #expect(!model.writeInProgress && model.canWriteKeyboardSettings(edit))
    model.applyProfile(.keyboardSettings(edit), snapshotID: snapshotID)
    #expect(model.writeInProgress && !model.canWriteKeyboardSettings(edit))
    await model.waitForWrite()
    #expect(model.state.snapshotID == snapshotID && !model.canWriteKeyboardSettings(edit))
    #expect(model.state.configuration?.savedPages.storedDebounce?.code == 5)
    let revert = KeyboardSettingsEdit(sleepMinutes: nil, debounce: 3)
    model.applyProfile(.keyboardSettings(revert), snapshotID: snapshotID)
    await model.waitForWrite()
    guard case .failed = model.keyboardSettingsState else { Issue.record("A failed write must require a reread"); return }
    #expect(!model.canWriteKeyboardSettings(revert))
    model.refresh()
    await model.waitForRead()
    #expect(model.canWriteKeyboardSettings(edit))
    model.applyProfile(.keyboardSettings(edit), snapshotID: try #require(model.state.snapshotID))
    model.select(nil)
    await model.waitForWrite()
    guard case .disconnected = model.state else { Issue.record("A stale write replaced disconnected state"); return }
}

@available(macOS 26, *)
@MainActor @Test func clockOnlyOffersFormatWritesForEditsToKnownFormats() {
    let current = DisplayFormats(timeCode: 0, dateCode: 1)
    var draft = ScreenFormatView.Draft(current)
    #expect(draft.formatEdit(over: current) == nil)
    draft.hours = 12
    #expect(draft.formatEdit(over: current) == .syncAndApply(hours: 12, dateOrder: "day/month"))
    draft.hours = 24
    draft.dateOrder = "month/day"
    #expect(draft.formatEdit(over: current) == .syncAndApply(hours: 24, dateOrder: "month/day"))
    #expect(draft.formatEdit(over: nil) == nil)
    #expect(draft.formatEdit(over: .init(timeCode: 9, dateCode: 0)) == nil)
    #expect(draft.formatEdit(over: .init(timeCode: 0, dateCode: 9)) == nil)
}

private func profileSnapshot(for target: USBPresence.Device, flashVersion: UInt8 = 0x16) throws -> WiredConfiguration {
    var header = Data(count: 64)
    header.replaceSubrange(4..<10, with: [0xac, 0x05, 0x4f, 0x02, flashVersion, 0x01])
    let firmware = try FirmwareHeader(.init(bytes: header, accumulator: PagedRead.byteSum(header)), expected: target.usb)
    let layers = try KeymapBank.allCases.map { try KeymapLayer(bank: $0, data: Data(count: 192), accumulator: 0) }
    let page = PagedRead(bytes: Data(count: 64), accumulator: 0)
    let macros = Data(count: 3072)
    return try WiredConfiguration(device: target.usb, firmware: firmware, layers: layers,
        macros: MacroSummary(macros), savedPages: SavedStatusPages(lighting: page, settings: page),
        boardHostLayout: nil, savedWindowsKeyLock: nil, savedMacGraveSwap: nil, macroBankData: macros)
}

@MainActor @Test func profileWritesInvalidateOverlappingVerifications() async throws {
    let target = try keyboard()
    let snapshot = try profileSnapshot(for: target)
    let model = WiredDeviceModel(readConfiguration: { _ in snapshot }, pendingRecords: { [] }, writers: .init(
        keymap: { _, current, _, _, _, _ in current },
        macro: { _, current, _, _, _ in current },
        layout: { _, current, xml, _, _ in
            if xml.isEmpty { throw QKError("interrupted") }
            return current
        },
        recoveryURL: { _ in FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    ))
    model.select(target)
    await model.waitForRead()
    let id = try #require(model.state.snapshotID)
    let key = try #require(PhysicalKeyLayout.prepare(configuration: snapshot).keys.first { $0.positionCode == 4 })
    let layout = WiredDeviceModel.ProfileEdit.layout(Data("<layout><keyitems/></layout>".utf8))
    model.applyProfile(layout, snapshotID: id)
    await model.waitForWrite()
    guard case .verified = model.layoutState else { Issue.record("Layout was not verified"); return }
    model.applyProfile(.macro(.clear(slot: 1)), snapshotID: id)
    await model.waitForWrite()
    if case .verified = model.layoutState { Issue.record("Macro left stale layout verification") }
    model.applyKeymap(5, to: key, layer: 0, snapshotID: id)
    await model.waitForWrite()
    guard case .verified = model.macroState, case .verified = model.keymapState else {
        Issue.record("Independent key and macro writes should both be verified")
        return
    }
    model.applyProfile(layout, snapshotID: id)
    await model.waitForWrite()
    if case .verified = model.keymapState { Issue.record("Layout left stale key verification") }
    if case .verified = model.macroState { Issue.record("Layout left stale macro verification") }
    model.applyKeymap(5, to: key, layer: 0, snapshotID: id)
    await model.waitForWrite()
    if case .verified = model.layoutState { Issue.record("Key left stale layout verification") }
    model.applyProfile(.layout(Data()), snapshotID: id)
    await model.waitForWrite()
    #expect(model.keymapWritesBlocked && !model.canWriteMacro && !model.canApplyLayout)
}

@available(macOS 26, *)
@MainActor @Test func nativeLayoutNeedsConfirmationBeforeDisablingAnEntireLayer() async throws {
    let target = try keyboard()
    let snapshot = try profileSnapshot(for: target)
    let rows = KeymapPosition.all.map {
        OfficialLayoutKey(keyValue: UInt32($0.base), layer: 1, layoutKeyValue: 256, layoutKeyDescription: "")
    }
    let xml = try OfficialLayout(layoutValue: nil, keys: rows, macros: []).xmlData()
    let model = WiredDeviceModel(readConfiguration: { _ in snapshot }, pendingRecords: { [] }, writers: .init(
        layout: { _, current, submitted, _, _ in
            #expect(submitted == xml)
            return current
        },
        recoveryURL: { _ in FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    ))
    model.select(target)
    await model.waitForRead()
    let request = try ConfigurationWindow.LayoutApplication(workspaceID: UUID(),
        snapshotID: #require(model.state.snapshotID), xml: xml, configuration: snapshot)
    #expect(request.disabledKeyCount == 68)
    #expect(!request.apply(to: model))
    #expect(!model.writeInProgress)
    #expect(request.apply(to: model, confirmed: true))
    await model.waitForWrite()
    guard case .verified = model.layoutState else { Issue.record("Confirmed layout was not applied"); return }
    model.refresh()
    await model.waitForRead()
    #expect(!request.apply(to: model, confirmed: true))
}

@MainActor @Test(arguments: [UInt8(0x15), 0x16])
func layoutRequiresMatchingFirmwareAndNoPendingRecovery(flashVersion: UInt8) async throws {
    let target = try keyboard()
    let snapshot = try profileSnapshot(for: target, flashVersion: flashVersion)
    var pending: [WriteRecoveryRecord] = []
    let model = WiredDeviceModel(readConfiguration: { _ in snapshot }, pendingRecords: { pending })
    model.select(target)
    await model.waitForRead()
    #expect(model.canApplyLayout == (flashVersion == 0x16))
    pending = [WriteRecoveryRecord(url: URL(filePath: "/tmp/layout-synthetic.json"), operation: .layout, locationID: 1)]
    model.scanRecovery()
    #expect(!model.canApplyLayout)
    pending = []
    model.scanRecovery()
    #expect(model.canApplyLayout == (flashVersion == 0x16))
    model.select(nil)
    #expect(!model.canApplyLayout)
}

@MainActor @Test func fixedColorRequiresSingleColorModeAndSupportedEffect() throws {
    for mode in UInt8(0)...5 {
        for colorful in [UInt8(0), 1, 255] {
            var page = Data(count: 64)
            page[0] = mode
            page[8] = colorful
            page[14] = 0xaa
            page[15] = 0x55
            let readback = try #require(LightingReadback(.init(bytes: page, accumulator: PagedRead.byteSum(page) + 64 * 255)))
            let expected = colorful == 0 && [1, 2, 4, 5].contains(mode)
            #expect(WiredDeviceModel.LightingState.ready(readback).showsFixedColor == expected)
            #expect(WiredDeviceModel.LightingState.verified(readback).showsFixedColor == expected)
        }
    }
    #expect(!WiredDeviceModel.LightingState.unavailable.showsFixedColor)
}

@Test func stripPaletteAndCustomRGBPreserveDeviceBytes() {
    #expect(StripColor.presets.map { StripColor(preset: $0).hex } ==
        ["#FF0000", "#FF00FC", "#7E00FF", "#0000FF", "#0089FD", "#00FCFF", "#339933", "#00FF00"])
    for value in [UInt32(0), 0xffffff, 0xf5c6e8, 0x808080, 0x12cb37, 0x010203, 0x3322ab, 0x12f2f2] {
        #expect(StripColor(preset: value).hex == String(format: "#%06X", value))
    }
}

@Test func displayedSlotLimitsMatchUploadValidation() throws {
    for slot in [ScreenSlot.one, .two, .three, .four] {
        try ScreenAsset.validateFrameCount(slot.frameLimit, slot: slot)
        #expect(throws: QKError.self) {
            try ScreenAsset.validateFrameCount(slot.frameLimit + 1, slot: slot)
        }
    }
}

@MainActor @Test func lightingModesCoalesceAndNeverReplayOnFailure() async throws {
    let target = try keyboard()
    var header = Data(count: 64)
    header.replaceSubrange(4..<10, with: [0xac, 0x05, 0x4f, 0x02, 0x16, 0x01])
    let firmware = try FirmwareHeader(.init(bytes: header, accumulator: PagedRead.byteSum(header)), expected: target.usb)
    var page = Data(count: 64)
    page[0] = 3
    page[14] = 0xaa
    page[15] = 0x55
    let pages = SavedStatusPages(lighting: .init(bytes: page, accumulator: PagedRead.byteSum(page) + 64 * 255),
                                 settings: .init(bytes: Data(count: 64), accumulator: 0))
    let macros = Data(count: 3072)
    let configuration = try WiredConfiguration(device: target.usb, firmware: firmware, layers: [], macros: MacroSummary(macros),
        savedPages: pages, boardHostLayout: nil, savedWindowsKeyLock: false, savedMacGraveSwap: false, macroBankData: macros)
    let (writes, events) = AsyncStream<UInt8>.makeStream()
    let model = WiredDeviceModel(readConfiguration: { _ in configuration }, pendingRecords: { [] },
                                 writers: .init(lighting: { _, edit, baseline, _ in
        #expect(baseline.pageSHA256 == pages.lightingReadback?.pageSHA256)
        events.yield(edit.mode ?? 255)
        throw QKError("ACK")
    }))
    model.select(target)
    await model.waitForRead()
    let snapshot = try #require(model.state.snapshotID)
    for mode: UInt8 in [1, 2, 3] { model.applyLighting(.init(mode: mode), snapshotID: snapshot) }
    await model.waitForWrite()
    for mode: UInt8 in [4, 5, 2] { model.applyLighting(.init(mode: mode), snapshotID: snapshot) }
    #expect(model.pendingLightingMode == 2)
    await model.waitForWrite()
    events.finish()
    var sent = [UInt8]()
    for await mode in writes { sent.append(mode) }
    #expect(sent == [2])
    #expect(model.pendingLightingMode == nil && !model.lightingState.canEdit)
    #expect(model.lightingState.readback?.profile.modeCode == 3)
}

@MainActor @Test func lightingLevelsCoalesceDuringInFlightWriteAndNeverReplayOnFailure() async throws {
    let target = try keyboard()
    var header = Data(count: 64)
    header.replaceSubrange(4..<10, with: [0xac, 0x05, 0x4f, 0x02, 0x16, 0x01])
    let firmware = try FirmwareHeader(.init(bytes: header, accumulator: PagedRead.byteSum(header)), expected: target.usb)
    var page = Data(count: 64)
    page[0] = 4 // 常亮: supports brightness and color
    page[9] = 3 // brightness 3
    page[14] = 0xaa
    page[15] = 0x55
    let pages = SavedStatusPages(lighting: .init(bytes: page, accumulator: PagedRead.byteSum(page) + 64 * 255),
                                 settings: .init(bytes: Data(count: 64), accumulator: 0))
    let macros = Data(count: 3072)
    let configuration = try WiredConfiguration(device: target.usb, firmware: firmware, layers: [], macros: MacroSummary(macros),
        savedPages: pages, boardHostLayout: nil, savedWindowsKeyLock: false, savedMacGraveSwap: false, macroBankData: macros)
    let (writes, events) = AsyncStream<UInt8>.makeStream()
    let (started, signal) = AsyncStream<Void>.makeStream()
    let (resume, gate) = AsyncStream<Void>.makeStream()
    let templatePage = page
    let model = WiredDeviceModel(readConfiguration: { _ in configuration }, pendingRecords: { [] },
                                 writers: .init(lighting: { _, edit, baseline, _ in
        if edit.brightness == 5 { #expect(baseline.profile.brightnessCode == 4) }
        if edit.brightness == 1 || edit.brightness == 2 {
            events.yield(edit.brightness ?? 255)
            throw QKError("ACK")
        }
        signal.yield(())
        for await _ in resume { break }
        let brightness = edit.brightness ?? 3
        events.yield(brightness)
        var updated = templatePage
        updated[9] = brightness
        return try #require(LightingReadback(.init(bytes: updated, accumulator: PagedRead.byteSum(updated) + 64 * 255)))
    }))
    model.select(target)
    await model.waitForRead()
    let snapshot = try #require(model.state.snapshotID)

    @available(macOS 26, *)
    func feedback() -> FloatingActivityOverlay.Content? {
        FloatingActivityOverlay(device: model, activePage: .lighting, screenTab: .library,
                                fileMessage: nil, showLayoutFeedback: false, dismissFileMessage: {}).resolvedContent
    }

    model.applyLighting(.init(brightness: 4), snapshotID: snapshot)
    for await _ in started { break }
    #expect(!model.lightingBlockedByOtherWork)
    model.applyLighting(.init(brightness: 2), snapshotID: snapshot)
    model.applyLighting(.init(brightness: 5), snapshotID: snapshot)
    #expect(model.displayedLighting.brightness == 5)
    if #available(macOS 26, *) { #expect(feedback() == nil) }
    gate.finish()
    await model.waitForWrite()
    #expect(model.lightingState.readback?.profile.brightnessCode == 5)
    if #available(macOS 26, *) { #expect(feedback() == nil) }

    model.applyLighting(.init(brightness: 5), snapshotID: snapshot)
    await model.waitForWrite()
    model.applyLighting(.init(brightness: 2), snapshotID: snapshot)
    model.applyLighting(.init(brightness: 1), snapshotID: snapshot)
    await model.waitForWrite()
    events.finish()

    var sent = [UInt8]()
    for await b in writes { sent.append(b) }
    #expect(sent == [4, 5, 1])
    #expect(model.lightingState.hasFailed && model.displayedLighting.brightness == nil)
    if #available(macOS 26, *) {
        guard case .failure(_, _, "lighting-error", "lighting-reread") = feedback() else {
            Issue.record("Failed lighting writes must offer a reread")
            return
        }
    }
}

@MainActor @Test func partialUSBConnectionStopsWaitingAndCanDisconnect() async throws {
    let model = WiredDeviceModel(pendingRecords: { [] })
    model.select(try keyboard(complete: false))
    #expect(model.connecting)
    await model.waitForRead()
    #expect(!model.connecting)
    guard case .error = model.state else { Issue.record("Incomplete interface should expose retry"); return }
    model.refresh()
    #expect(model.connecting)
    model.select(nil)
    #expect(!model.connecting)
}

@Test func stockLogoUsesAnAnimationSlotWithoutDiscardingFrames() {
    #expect(ScreenSlot.one.preferred(forFrames: 50) == .one)
    #expect(ScreenSlot.one.preferred(forFrames: 70) == .two)
    #expect(ScreenSlot.three.preferred(forFrames: 70) == .three)
    #expect(!ScreenSlot.one.accepts(frames: 70))
    #expect(ScreenSlot.allCases.allSatisfy { !$0.accepts(frames: 129) })
}
