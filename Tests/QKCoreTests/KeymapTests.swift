import CryptoKit
import Foundation
import Testing
@testable import QKCore

private final class RecordedFeature: ReadChannel {
    var sent: [ReadFrame] = []
    var getIDs: [Int] = []
    var recoveries: [(selector: ReadSelector, sent: Int, getIDs: [Int])] = []
    var responses: [Data]
    let recovery: Result<Bool, QKError>

    init(_ responses: [Data], recovery: Result<Bool, QKError> = .success(false)) {
        self.responses = responses
        self.recovery = recovery
    }

    func send(_ frame: ReadFrame) async throws { sent.append(frame) }
    func get(id: Int) async throws -> Data {
        getIDs.append(id)
        guard !responses.isEmpty else { throw QKError("缺少测试响应") }
        return responses.removeFirst()
    }

    func recoverRejectedSelection(_ selector: ReadSelector) async throws -> Bool {
        recoveries.append((selector, sent.count, getIDs))
        return try recovery.get()
    }
}

private func ack(_ frame: ReadFrame) -> Data {
    var data = frame.bytes
    data[3] = 1
    return data
}

private let snapshotUSB = USBInfo(product: "QK65V2", manufacturer: "SONiX", vendorID: 0x05ac, productID: 0x024f,
                                  bcdDevice: 0x0116, bcdUSB: 0x0200, configuration: 1, maxPacketSize0: 64, locationID: 1)

private func completeRead(_ selector: ReadSelector, bytes: Data) -> [Data] {
    let pages = stride(from: 0, to: bytes.count, by: 64).map { Data(bytes[$0..<($0 + 64)]) }
    var end = ack(.finishRead)
    let sum = PagedRead.byteSum(bytes)
    for offset in 0..<4 { end[4 + offset] = UInt8(truncatingIfNeeded: sum >> (offset * 8)) }
    return [ack(.select(selector))] + pages + [end]
}

@Test(arguments: [Optional(HostLayout.mac), nil])
func wiredConfigurationUsesOneOrderedReadSequenceAndKeepsMissingLayoutUnknown(layout: HostLayout?) async throws {
    var base = Data(count: 192)
    base[0x75] = 0xb9
    base[191] = 0xa5
    var light = Data(count: 64)
    light.replaceSubrange(0..<4, with: [4, 11, 22, 33])
    light.replaceSubrange(14..<16, with: [0xaa, 0x55])
    var general = Data(count: 64)
    general[4] = 1
    general[6] = 2
    general[8] = 3
    general[9] = 1
    general[12] = 0xff
    general.replaceSubrange(62..<64, with: [0xaa, 0x55])
    var macros = Data(count: 3072)
    macros.replaceSubrange(0..<4, with: [0x90, 1, 0, 0])
    macros[0x190] = 1
    macros.replaceSubrange(0x198..<0x19c, with: [150, 0, 0, 0x50])
    var header = Data(count: 64)
    header.replaceSubrange(4..<10, with: [0xac, 0x05, 0x4f, 0x02, 0x16, 0x01])
    let payloads: [(ReadSelector, Data)] = [
        (.keymap(.zero), base), (.keymap(.one), Data(count: 192)), (.keymap(.two), Data(count: 192)),
        (.keymap(.three), Data(count: 192)), (.lightingProfile, light), (.generalSettings, general),
        (.macros, macros), (.firmwareHeader, header)
    ]
    let trace = RecordedFeature(payloads.flatMap { completeRead($0.0, bytes: $0.1) })
    let snapshot = try await WiredConfiguration.read(device: snapshotUSB, via: trace, reportedHostLayout: { settings in
        #expect(settings.bytes == general && settings.accumulator == PagedRead.byteSum(general))
        return layout
    }, log: { _ in })
    #expect(snapshot.device == snapshotUSB && snapshot.firmware.releaseMatchesUSB)
    #expect(snapshot.layers.map(\.selector) == [0, 1, 2, 3])
    #expect(HIDTransport.writableKeymapLayers(snapshot) == [0, 1, 2, 3])
    #expect(HIDTransport.supportsLightingWrite(snapshot))
    #expect(snapshot.layers[0].anchors.first { $0.index == 0x75 }?.layerCode == 0xb9)
    #expect(snapshot.layers.dropFirst().allSatisfy { !$0.storedBankSelected })
    #expect(snapshot.savedPages.storedLightingProfile?.rgb == [11, 22, 33])
    #expect(snapshot.savedPages.storedDisplayFormats?.timeFormat == "12-hour")
    #expect(snapshot.savedPages.storedWirelessSleep?.idleTimeoutSeconds == 300)
    #expect(snapshot.savedPages.storedDebounce?.requiredStableScans == 10)
    #expect(snapshot.macros.slots.count == 16 && snapshot.macros.slots.first?.records?.first?.action == .delay(ticks: 150))
    #expect(snapshot.boardHostLayout == layout && snapshot.savedWindowsKeyLock == true && snapshot.savedMacGraveSwap == true)
    #expect(trace.sent == payloads.flatMap { [.select($0.0), .finishRead] })
    let expectedReportIDs: [Int] = payloads.flatMap {
        [4] + Array(repeating: 0, count: $0.0.pages) + [4]
    }
    #expect(trace.getIDs == expectedReportIDs)
    #expect(trace.responses.isEmpty && trace.recoveries.isEmpty)

    let displayed = try PhysicalKeyLayout.prepare(configuration: snapshot)
    let home = try #require(displayed.keys.first { $0.positionCode == 0x4a })
    #expect(home.assignments.map(\.layer) == [0, 1, 2, 3])
    #expect(home.assignments[0].code == 0xb9)
    let exported = try OfficialLayout.inspect(DeviceLayoutExport.xml(configuration: snapshot, layoutValue: displayed.layoutValue))
    #expect(exported.keys.count == 272 && exported.macros.count == 16)
    #expect(exported.keys.first { $0.layer == 0 && $0.keyValue == 0x4a }?.layoutKeyValue == 0xb9)
    #expect(exported.macros.first?.records.map(\.value) == [150])

    let sparse = Data("""
        <layout><keyitems><item key_value="74" fnlayer="0" layoutkeyvalue="256" layoutkeydesc="禁用"/></keyitems></layout>
        """.utf8)
    #expect(try OfficialLayout.inspect(sparse).newDisablesFromCode256(in: snapshot) == 1)
    let file = try KeymapProfile(xml: sparse, overlaying: snapshot)
    let preview = try file.physicalLayout(layoutValue: nil)
    #expect(preview.keys.first { $0.positionCode == 0x4a }?.assignments[0].code == 0)
    let a = try #require(preview.keys.first { $0.positionCode == 4 })
    #expect(a.assignments.map(\.code) == [0, 4, 4, 4])
    var edits = KeymapDraft()
    edits.assign(5, to: a, assignment: a.assignments[0])
    let output = try OfficialLayout.inspect(file.xml(layoutValue: nil, draft: edits))
    #expect(output.keys.map(\.keyValue) == [74, 4] && output.keys.map(\.layoutKeyValue) == [256, 5])
    let disabled = try #require(preview.keys.first { $0.positionCode == 0x4a })
    edits.assign(6, to: disabled, assignment: disabled.assignments[0])
    let edited = try OfficialLayout.inspect(file.xml(layoutValue: nil, draft: edits))
    #expect(edited.newDisablesFromCode256(in: snapshot) == 0)
}

@Test func wiredConfigurationStopsBeforeFirmwareIfTheMacroReadIsInterrupted() async {
    let finished: [ReadSelector] = KeymapBank.allCases.map { .keymap($0) } + [.lightingProfile, .generalSettings]
    let responses = finished.flatMap { completeRead($0, bytes: Data(count: $0.pages * 64)) }
    let trace = RecordedFeature(responses + [ack(.select(.macros)), Data(count: 63)])
    var requestedLayout = false
    await #expect(throws: QKError.self) {
        try await WiredConfiguration.read(device: snapshotUSB, via: trace, reportedHostLayout: { _ in
            requestedLayout = true
            return nil
        }, log: { _ in })
    }
    #expect(!requestedLayout)
    #expect(trace.sent == finished.flatMap { [.select($0), .finishRead] } + [.select(.macros)])
    #expect(trace.getIDs.suffix(2) == [4, 0] && trace.recoveries.isEmpty)
}

@Test func firmwareFactoryAndStoredBankUseDifferentSources() throws {
    var bytes = Data(repeating: 0, count: 192)
    let defaults = try KeymapLayer(bank: .one, data: bytes, accumulator: 0)
    #expect(!defaults.storedBankSelected && defaults.anchors[0].storedByte == 0)
    #expect(defaults.anchors[0].layerCode == 0x35 && defaults.anchors[1].layerCode == 4)
    bytes[0x38] = 5
    bytes[191] = 0xa5
    let stored = try KeymapLayer(bank: .zero, data: bytes, accumulator: 170)
    #expect(stored.storedBankSelected && stored.anchors[1].index == 0x38)
    #expect(stored.anchors[1].layerCode == 5 && stored.anchors[0].layerCode == 0)
    #expect(throws: QKError.self) { try KeymapLayer(bank: .zero, data: bytes, accumulator: 169) }
    #expect(throws: QKError.self) { try KeymapLayer(bank: .zero, data: bytes, accumulator: 20_000) }
    #expect(throws: QKError.self) { try KeymapLayer(bank: .zero, data: bytes.dropLast(), accumulator: 170) }
}

@Test func isoUsesItsOwnScanIndexesForStoredBanksAndFactoryFallback() throws {
    var data = Data(count: 192)
    data[0x43] = 0x04
    data[0x6e] = 0x05
    data[191] = 0xa5
    let stored = try KeymapLayer(bank: .zero, data: data, accumulator: PagedRead.byteSum(data), firmware: .iso125)
    #expect(stored.keys.first { $0.scan == 0x63 }?.layerCode == 0x05)
    #expect(stored.keys.first { $0.scan == 0x6a }?.layerCode == 0x04)
    data[191] = 0
    let factory = try KeymapLayer(bank: .zero, data: data, accumulator: PagedRead.byteSum(data), firmware: .iso125)
    #expect(factory.keys.first { $0.scan == 0x63 }?.layerCode == 0x32)
    #expect(factory.keys.first { $0.scan == 0x6a }?.layerCode == 0x31)
    #expect(factory.keys.allSatisfy { $0.codeSource == .iso125FactoryReference })
    let ansi = try KeymapLayer(bank: .zero, data: data, accumulator: PagedRead.byteSum(data), firmware: .ansi115)
    #expect(ansi.keys.first { $0.scan == 0x63 }?.layerCode == 0x31)
    #expect(ansi.keys.allSatisfy { $0.codeSource == .ansi115FactoryReference })
    var layers = try KeymapBank.allCases.map { try KeymapLayer(bank: $0, data: data, accumulator: PagedRead.byteSum(data), firmware: .iso125) }
    layers[0] = ansi
    #expect(throws: QKError.self) { try KeymapResolution(layers: layers, mask: 3) }

    let settings = Data(repeating: 0xff, count: 64)
    #expect(KeymapHostObservation(layout: .mac, settingsPage: settings, firmware: .iso125).savedMacGraveSwap == nil)
    #expect(KeymapHostObservation(layout: .mac, settingsPage: settings, firmware: .ansi115).savedMacGraveSwap == nil)

    // Both older releases translate remapped left modifiers even away from their stock scans.
    for firmware in [StockWiredFirmware.ansi115, .iso125] {
        #expect(KeymapHostEffect(scan: 0x0b, code: 0xa3, layout: .mac, firmware: firmware)?.codeWhenUnlocked == 0xa2)
        #expect(KeymapHostEffect(scan: 0x0b, code: 0xa2, layout: .mac, firmware: firmware)?.codeWhenUnlocked == 0xa3)
    }
    #expect(KeymapHostEffect(scan: 0x0b, code: 0xa3, layout: .mac)?.codeWhenUnlocked == 0xa3)
    #expect(KeymapHostEffect(scan: 0x0b, code: 0xa2, layout: .mac) == nil)
}

@Test func readTransactionPreservesPageOrderAndIDs() async throws {
    let zero = Data(repeating: 0, count: 64)
    var last = zero
    last[63] = 0xa5
    var close = ack(.finishRead)
    close[4] = 0xa5
    let trace = RecordedFeature([ack(.select(.keymap(.two))), zero, zero, last, close])
    let result = try await KeymapProtocol.read(.two, via: trace)
    #expect(result.selector == 2 && result.storedBankSelected && result.endAccumulator == 165)
    #expect(trace.sent == [.select(.keymap(.two)), .finishRead])
    #expect(trace.getIDs == [4, 0, 0, 0, 4])
}

@Test func storedVolumeBindingsAreDecodedAsConsumerActions() throws {
    var bytes = Data(repeating: 0, count: 192)
    bytes[191] = 0xa5
    bytes[0x75] = 0xb9
    bytes[0x77] = 0xba
    let bank = try KeymapLayer(bank: .zero, data: bytes, accumulator: 536)
    #expect(bank.anchors.suffix(2).map(\.mediaAction) == ["Volume Increment", "Volume Decrement"])
    #expect(bank.anchors.suffix(2).map(\.index) == [0x75, 0x77])
}

@Test func scanLookupAgreesWithReplayedFirmwareAcrossAllLayerMasks() throws {
    let cases = [
        (false, "be9969efa25b393c7b21a7e28f5cb6d746408aa948172cee1878d233722ed33e"),
        (true, "8efb8122a9859aecfc01d5678089d974b13cf7dead2588a14787855e0713b156")
    ]
    // Digests are over the return codes from the original Thumb function at 0x2BA4,
    // ordered by mask then scan index. See artifacts/offline/keymap-resolve.c.
    for (synthetic, digest) in cases {
        let layers = try KeymapBank.allCases.map { bank in
            var data = Data(count: 192)
            if synthetic {
                let codes: [UInt8] = [3, 0, 4, 0x74, 0xb9, 0xe6, 0xfe]
                for slot in 0..<191 { data[slot] = codes[(slot + Int(bank.rawValue)) % codes.count] }
                data[191] = bank == .two ? 0x5a : 0xa5
            }
            return try KeymapLayer(bank: bank, data: data, accumulator: data.reduce(0) { $0 + UInt32($1) })
        }
        #expect(layers.allSatisfy { Set($0.keys.map(\.scan)).count == 68 && Set($0.keys.map(\.index)).count == 68 })
        let codes = try (UInt8(0)...15).flatMap { mask in
            try KeymapResolution(layers: layers, mask: mask).keys.map(\.code)
        }
        #expect(SHA256.hash(data: Data(codes)).hex == digest)
        #expect(throws: QKError.self) { try KeymapResolution(layers: layers, mask: 16) }
        #expect(throws: QKError.self) { try KeymapResolution(layers: Array(layers.dropLast()), mask: 1) }
    }
}

@Test func hostModifierAndLockEffectsMatchFirmwarePressReplay() {
    let codes: [UInt8] = [0x04, 0x65, 0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7]
    var fixture = Data()
    for (layoutNumber, layout) in [HostLayout.windows, .mac].enumerated() {
        for lockBits in 0..<4 {
            let locked = lockBits & (1 << layoutNumber) != 0
            for key in KeymapPosition.all {
                for code in codes {
                    let effect = KeymapHostEffect(scan: key.scan, code: code, layout: layout)
                    let suppressed = locked && effect?.suppressedWhenLocked == true
                    fixture.append(suppressed ? code : effect?.codeWhenUnlocked ?? code)
                    fixture.append(suppressed ? 0 : 1)
                }
            }
        }
    }
    // Sorted by layout, lock bits, scan and code in keymap-resolve.c.
    // Each pair holds the candidate code and whether the report update routine ran.
    #expect(fixture.count == 5_440 * 2)
    #expect(SHA256.hash(data: fixture).hex == "a1d66448c5d22b4409450f4456992968d4c9393e311e2a2810662774f2bc98d2")
    #expect(KeymapHostEffect(scan: 0x15, code: 0xa2, layout: .mac)?.suppressedWhenLocked == false)
    #expect(KeymapHostEffect(scan: 0x0d, code: 0xa3, layout: .mac)?.actionWhenUnlocked.hidUsage == 0xe2)
    #expect(KeyAction(0x65).name == "Application" && KeyAction(0x65).hidUsage == 0x65)
    #expect(KeyAction(0xfa).name == "Toggle Win Key Lock" && KeyAction(0xfa).kind == .board)
}

@Test func hostPreviewDistinguishesObservedLayoutSavedBitAndUnknownLiveLock() throws {
    let layers = try KeymapBank.allCases.map {
        try KeymapLayer(bank: $0, data: Data(count: 192), accumulator: 0)
    }
    var page = Data(count: 64)
    page.replaceSubrange(62..<64, with: [0xaa, 0x55])
    page[4] = 0x03
    let observed = KeymapHostObservation(layout: .mac, settingsPage: page)
    let result = try KeymapResolution(layers: layers, mask: 1, hostLayout: .current, observation: observed)
    let preview = try #require(result.hostLayoutPreview)
    #expect(preview.source == .boardNotification && preview.layout == .mac)
    #expect(preview.savedWindowsKeyLock == true && preview.activeWinKeyLock == "unknown")
    #expect(result.keys.first { $0.scan == 0x0d }?.code == 0xa3)
    #expect(preview.modifierAndLockEffects?.map(\.scan) == [0x0d, 0x15])
    #expect(preview.modifierAndLockEffects?.map(\.codeWhenUnlocked) == [0xa2, 0xa3])
    #expect(preview.modifierAndLockEffects?.map(\.suppressedWhenLocked) == [true, false])

    page[4] = 0xfe
    let unreported = KeymapHostObservation(layout: nil, settingsPage: page)
    let missing = try KeymapResolution(layers: layers, mask: 1, hostLayout: .current, observation: unreported)
    #expect(missing.hostLayoutPreview?.source == .unavailable && missing.hostLayoutPreview?.layout == nil)
    #expect(missing.hostLayoutPreview?.savedWindowsKeyLock == false)
    #expect(missing.hostLayoutPreview?.modifierAndLockEffects == nil)
    page[63] = 0
    #expect(KeymapHostObservation(layout: .windows, settingsPage: page).savedWindowsKeyLock == nil)
    #expect(KeymapHostObservation(layout: .windows, settingsPage: page.dropFirst()).savedWindowsKeyLock == nil)

    let selected = try KeymapResolution(layers: layers, mask: 1, hostLayout: .windows, observation: observed)
    #expect(selected.hostLayoutPreview?.layout == .windows && selected.hostLayoutPreview?.source == .selected)
    #expect(selected.hostLayoutPreview?.savedWindowsKeyLock == nil)
    #expect(selected.hostLayoutPreview?.modifierAndLockEffects?.map(\.scan) == [0x0d])

    let lookup = try KeymapResolution(layers: layers, mask: 1)
    let encoded = try JSONEncoder().encode(lookup)
    let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(Set(json.keys) == ["mask", "keys"])
}

@Test func hostPreviewUsesTheSavedMacPunctuationFlagAndKeepsLayerCodes() throws {
    var base = Data(repeating: 0x03, count: 192)
    base[0x01] = 0x02
    base[0x38] = 0xd0
    base[0x43] = 0x32
    base[0x6f] = 0x64
    base[0x75] = 0x35
    base[191] = 0xa5
    let layers = try KeymapBank.allCases.map { bank in
        let data = bank == .zero ? base : Data(count: 192)
        return try KeymapLayer(bank: bank, data: data, accumulator: PagedRead.byteSum(data))
    }
    var page = Data(count: 64)
    page[12] = 0xff // The firmware reads offset 12 even with no valid settings marker.
    let observed = KeymapHostObservation(layout: .mac, settingsPage: page)
    let result = try KeymapResolution(layers: layers, mask: 1, hostLayout: .current, observation: observed)
    let changes = try #require(result.hostLayoutPreview?.macPunctuationUsageChanges)
    #expect(result.hostLayoutPreview?.savedMacGraveSwap == true && result.hostLayoutPreview?.savedWindowsKeyLock == nil)
    #expect(result.keys.first { $0.scan == 0x0c }?.code == 0x64)
    #expect(changes.map(\.scan) == [0x01, 0x0b, 0x0c, 0x71])
    #expect(changes.map(\.usageBeforeSwap) == [0x35, 0x35, 0x64, 0x35])
    #expect(changes.map(\.usageAfterSwap) == [0x64, 0x64, 0x35, 0x64])
    #expect(changes.map(\.modifierMask) == [nil, 0x02, nil, nil])
    #expect(changes.map(\.trigger) == [.shiftOrGUIHeld, nil, nil, nil])

    let windows = KeymapHostPreview(option: .current, observation: .init(layout: .windows, settingsPage: page), keys: result.keys)
    #expect(windows.savedMacGraveSwap == true && windows.macPunctuationUsageChanges == nil)
    let selected = KeymapHostPreview(option: .mac, observation: nil, keys: result.keys)
    #expect(selected.savedMacGraveSwap == nil && selected.macPunctuationUsageChanges == nil)
    #expect(KeymapHostObservation(layout: .mac, settingsPage: Data(count: 63)).savedMacGraveSwap == nil)

    page[12] = 0
    let disabled = KeymapHostPreview(option: .current, observation: .init(layout: .mac, settingsPage: page), keys: result.keys)
    #expect(disabled.savedMacGraveSwap == false && disabled.macPunctuationUsageChanges?.isEmpty == true)
}

@Test func keyActionsKeepFirmwareCodesSeparateFromHIDUsages() {
    #expect(KeyAction(0x03).kind == .transparent)
    #expect(KeyAction(0x74).kind == .macro && KeyAction(0x74).number == 1 && KeyAction(0x74).hidUsage == nil)
    #expect(KeyAction(0x83).number == 16)
    #expect(KeyAction(0xa7).kind == .modifier && KeyAction(0xa7).hidUsage == 0xe7)
    #expect(KeyAction(0xb9).kind == .consumer && KeyAction(0xb9).hidUsage == 0x00e9)
    #expect(KeyAction(0xba).hidUsage == 0x00ea)
    #expect(KeyAction(0xe6).kind == .layer && KeyAction(0xe6).number == 1)
    #expect(KeyAction(0xf0).kind == .board && KeyAction(0xf0).hidUsage == nil)
    #expect(KeyAction(0xaf).kind == .board && KeyAction(0xaf).name == "Hold Timer Only" && KeyAction(0xaf).hidUsage == nil)
    #expect(KeyAction(0xad).kind == .unknown)
}

@Test func keyActionCatalogMatchesEveryOriginalModel11Choice() throws {
    let groups = KeyActionCatalog().groups
    #expect(groups.map { $0.entries.count } == [128, 10, 8, 35, 14, 16])
    let entries = groups.flatMap(\.entries)
    #expect(Set(entries.map(\.selectionID)).count == 209)
    #expect(entries.allSatisfy { $0.action.kind != .unknown })
    #expect(!entries.contains { $0.code == 0xaf })

    let disabled = try #require(entries.first { $0.selectionID == 0x100 })
    #expect(disabled.code == 0 && disabled.action.kind == .disabled && disabled.hidUsagePage == nil)
    #expect(groups.filter { $0.entries.contains { $0.selectionID == 0xe6 } }.map(\.category) == [.keyboard, .layers])
    #expect(groups.filter { $0.entries.contains { $0.selectionID == 0xfd } }.map(\.category) == [.advanced, .lightingAndScreen])

    let normalized = groups.map { group in
        let ids = group.entries.map { String($0.selectionID, radix: 16) }.joined(separator: ",")
        return "\(group.category.rawValue):\(ids)"
    }.joined(separator: "\n")
    // Digest over the numeric choices recorded by artifacts/offline/key-palette-host-replay.c.
    #expect(SHA256.hash(data: Data(normalized.utf8)).hex == "e3f1ad8416159bfad0898bb27d7e81f2d56d4a1896aae53878210ac682ab44ba")
}

@Test func keyActionCatalogUsesReportSemanticsForMixedGroups() throws {
    let groups = KeyActionCatalog().groups
    let lights = try #require(groups.first { $0.category == .lightingAndScreen })
    for code: UInt8 in [0x92, 0x9f] {
        let entry = try #require(lights.entries.first { $0.code == code })
        #expect(entry.action.kind == .keyboard && entry.action.hidUsage == UInt16(code) && entry.hidUsagePage == 0x07)
    }

    let entries = groups.flatMap(\.entries)
    let shifted = try #require(entries.first { $0.code == 0xd0 })
    #expect(shifted.action.kind == .chord && shifted.action.hidUsage == 0x35 && shifted.action.modifierMask == 0x02)
    #expect(shifted.hidUsagePage == 0x07 && KeyAction(0xe4).hidUsage == 0x38)
    let sleep = try #require(entries.first { $0.code == 0xa9 })
    #expect(sleep.action.kind == .system && sleep.action.hidUsage == 0x82 && sleep.hidUsagePage == 0x01)
    let fastForward = try #require(entries.first { $0.code == 0xb6 })
    #expect(fastForward.action.name == "Fast Forward" && fastForward.action.hidUsage == 0x00b3 && fastForward.hidUsagePage == 0x0c)
    #expect(KeyAction(0xf8).name == "Factory Reset (hold)")

    // A firmware keymap chord and a raw macro record use different execution paths.
    let macro = MacroRecord([0, 0, 0xd0, 0xb0][...])
    #expect(macro.action == .key(code: 0xd0, pressed: true) && macro.key == nil)
}

@Test func rejectedOrInterruptedReadNeverSendsAnotherFrame() async {
    let zero = Data(repeating: 0, count: 64)
    for responses in [[zero], [ack(.select(.keymap(.one)))], [ack(.select(.keymap(.zero))), Data(count: 63)],
                      [ack(.select(.keymap(.zero))), zero, zero]] {
        let trace = RecordedFeature(responses)
        await #expect(throws: QKError.self) { try await KeymapProtocol.read(.zero, via: trace) }
        #expect(trace.sent == [.select(.keymap(.zero))])
    }
    let trace = RecordedFeature([ack(.select(.keymap(.zero))), zero, zero, zero, zero])
    await #expect(throws: QKError.self) { try await KeymapProtocol.read(.zero, via: trace) }
    #expect(trace.sent == [.select(.keymap(.zero)), .finishRead])
}

@Test func exactSelectorRejectionAllowsOneRetryAfterIdleCheck() async throws {
    let selector = ReadSelector.keymap(.one)
    let request = ReadFrame.select(selector)
    var rejected = request.bytes
    rejected[3] = 0xff
    let pages = Array(repeating: Data(count: 64), count: 3)
    let recovered = RecordedFeature([rejected, ack(request)] + pages + [ack(.finishRead)], recovery: .success(true))
    let bank = try await PagedRead.fetch(selector, via: recovered)
    #expect(bank.bytes == Data(count: 192))
    #expect(recovered.sent == [request, request, .finishRead])
    #expect(recovered.getIDs == [4, 4, 0, 0, 0, 4])
    let attempt = try #require(recovered.recoveries.first)
    #expect(recovered.recoveries.count == 1)
    #expect(attempt.selector == selector && attempt.sent == 1 && attempt.getIDs == [4])

    let deniedAgain = RecordedFeature([rejected, rejected], recovery: .success(true))
    await #expect(throws: QKError.self) { try await PagedRead.fetch(selector, via: deniedAgain) }
    #expect(deniedAgain.recoveries.count == 1 && deniedAgain.sent == [request, request] && deniedAgain.getIDs == [4, 4])

    let noIdle = RecordedFeature([rejected], recovery: .failure(QKError("空闲检查返回非零数据")))
    await #expect(throws: QKError.self) { try await PagedRead.fetch(selector, via: noIdle) }
    #expect(noIdle.recoveries.count == 1 && noIdle.sent == [request] && noIdle.getIDs == [4])
}

@Test func malformedSelectionAndRejectedCloseNeverRecover() async {
    let selector = ReadSelector.keymap(.one)
    let request = ReadFrame.select(selector)
    var malformed = request.bytes
    malformed[3] = 0xff
    malformed[5] = 1
    let wrong = RecordedFeature([malformed], recovery: .success(true))
    await #expect(throws: QKError.self) { try await PagedRead.fetch(selector, via: wrong) }
    #expect(wrong.recoveries.isEmpty && wrong.sent == [request])

    var rejectedClose = ReadFrame.finishRead.bytes
    rejectedClose[3] = 0xff
    let responses = [ack(request)] + Array(repeating: Data(count: 64), count: 3) + [rejectedClose]
    let failedClose = RecordedFeature(responses, recovery: .success(true))
    await #expect(throws: QKError.self) { try await PagedRead.fetch(selector, via: failedClose) }
    #expect(failedClose.recoveries.isEmpty && failedClose.sent == [request, .finishRead])
}

@Test func keymapCommandHasOnlyTheDocumentedSelectorBytes() {
    for bank in KeymapBank.allCases {
        var expected = Data(repeating: 0, count: 64)
        expected[0] = 4
        expected[1] = 0x10
        expected[2] = bank.rawValue
        expected[8] = 3
        #expect(ReadFrame.select(.keymap(bank)).bytes == expected)
    }
    #expect(ReadFrame.finishRead.bytes == Data([4, 2]) + Data(count: 62))
}

@Test func statusReadsUseFixedSinglePageRequests() async throws {
    for (selector, command) in [(ReadSelector.lightingProfile, UInt8(0x12)), (.generalSettings, 0x16)] {
        let request = ReadFrame.select(selector)
        var expected = Data(repeating: 0, count: 64)
        expected[0] = 4
        expected[1] = command
        expected[8] = 1
        #expect(request.bytes == expected)
        let page = Data(repeating: 1, count: 64)
        var end = ack(.finishRead)
        end[4] = 64
        let trace = RecordedFeature([ack(request), page, end])
        let result = try await PagedRead.fetch(selector, via: trace)
        #expect(result.bytes == page && result.accumulator == 64)
        #expect(trace.sent == [request, .finishRead] && trace.getIDs == [4, 0, 4])
        let wrong = RecordedFeature([ack(.select(.keymap(.one)))])
        await #expect(throws: QKError.self) { try await PagedRead.fetch(selector, via: wrong) }
        #expect(wrong.sent == [request])
        var denied = request.bytes
        denied[3] = 0xff
        let rejected = RecordedFeature([denied])
        do {
            _ = try await PagedRead.fetch(selector, via: rejected)
            Issue.record("firmware rejection was accepted")
        } catch {
            #expect(String(describing: error).contains("ACK FF"))
        }
        #expect(rejected.sent == [request] && rejected.getIDs == [4])
        let short = RecordedFeature([ack(request), Data(count: 63)])
        await #expect(throws: QKError.self) { try await PagedRead.fetch(selector, via: short) }
        #expect(short.sent == [request])
        let badSum = RecordedFeature([ack(request), page, ack(.finishRead)])
        await #expect(throws: QKError.self) { try await PagedRead.fetch(selector, via: badSum) }
    }
}

@Test func flashPrefetchKeepsTheSelectorCountAndRequiresAnExactChecksum() async throws {
    let request = ReadFrame.select(.generalSettings)
    let visible = Data(repeating: 1, count: 64)
    var prefetched = Data(count: 64)
    prefetched[7] = 0x31
    prefetched[63] = 0x22
    var finish = ack(.finishRead)
    finish[4] = 64 + 0x31 + 0x22
    let trace = RecordedFeature([ack(request), visible, prefetched, finish])
    let read = try await PagedRead.fetch(.generalSettings, via: trace, includePrefetchedPage: true)
    #expect(read.bytes == visible + prefetched && read.accumulator == 147)
    #expect(trace.sent == [request, .finishRead] && trace.getIDs == [4, 0, 0, 4])
    #expect(trace.sent[0].bytes[8] == 1)

    let stale = RecordedFeature([ack(request), visible, visible, finish])
    await #expect(throws: QKError.self) { try await PagedRead.fetch(.generalSettings, via: stale, includePrefetchedPage: true) }

    let truncated = RecordedFeature([ack(request), visible, Data(count: 63)])
    await #expect(throws: QKError.self) { try await PagedRead.fetch(.generalSettings, via: truncated, includePrefetchedPage: true) }
    #expect(truncated.sent == [request])
    for selector in [ReadSelector.firmwareHeader, .matrixLighting] {
        let unsupported = RecordedFeature([])
        await #expect(throws: QKError.self) { try await PagedRead.fetch(selector, via: unsupported, includePrefetchedPage: true) }
        #expect(unsupported.sent.isEmpty && unsupported.getIDs.isEmpty)
    }
}

@Test func matrixLightingReadChecksPositionsBeforeClosingAndRequiresAZeroAccumulator() async throws {
    let request = ReadFrame.select(.matrixLighting)
    var expected = Data(count: 64)
    expected[0] = 4
    expected[1] = 0xf5
    expected[8] = 8
    #expect(request.bytes == expected)
    let pages = (0..<8).map { page -> Data in
        var data = Data(count: 64)
        for index in 0..<16 { data[index * 4] = UInt8(page * 16 + index) }
        if page == 1 { data.replaceSubrange(1..<4, with: [17, 63, 155]) }
        return data
    }
    let partial = RecordedFeature([ack(request), pages[0], pages[0]])
    await #expect(throws: QKError.self) { try await PagedRead.fetch(.matrixLighting, via: partial) }
    #expect(partial.sent == [request])

    let trace = RecordedFeature([ack(request)] + pages + [ack(.finishRead)])
    let matrix = try await MatrixLightingReadback(PagedRead.fetch(.matrixLighting, via: trace))
    #expect(trace.sent == [request, .finishRead] && trace.getIDs == [4] + Array(repeating: 0, count: 8) + [4])
    #expect(matrix.colors.count == 128 && matrix.nonzeroPositions == 1 && matrix.endAccumulator == 0)
    #expect(matrix.colors[16] == IndexedLightColor(index: 16, channels: [17, 63, 155]))
    #expect(matrix.colors[127].index == 127)

    var badFinish = ack(.finishRead)
    badFinish[4] = 1
    let bad = RecordedFeature([ack(request)] + pages + [badFinish])
    await #expect(throws: QKError.self) { try await PagedRead.fetch(.matrixLighting, via: bad) }
    #expect(bad.sent == [request, .finishRead])
}

@Test func macroReadUsesOneSelectorAndFortyEightPages() async throws {
    let request = ReadFrame.select(.macros)
    var bytes = Data(count: 64)
    bytes[0] = 4
    bytes[1] = 0x14
    bytes[8] = 0x30
    #expect(request.bytes == bytes)
    let responses = [ack(request)] + Array(repeating: Data(count: 64), count: 48) + [ack(.finishRead)]
    let trace = RecordedFeature(responses)
    #expect(try await PagedRead.fetch(.macros, via: trace).bytes.count == 3072)
    #expect(trace.sent == [request, .finishRead])
    #expect(trace.getIDs == [4] + Array(repeating: 0, count: 48) + [4])
}

private struct PrefetchBackupFixture {
    let prefixes: [Data]
    let prefetched: [Data]

    init(mixed: [Int]) {
        let requests = ConfigurationBackup.requests
        let source = requests.enumerated().map { index, request in
            Data(repeating: UInt8(index + 10), count: request.selector.pages * 64)
        }
        prefixes = source
        let macroPage = Data(source[8].prefix(64))
        prefetched = requests.enumerated().map { index, request in
            if request.selector == .macros { return macroPage }
            if mixed.contains(index) { return Data((0..<64).map { UInt8($0 + index) }) }
            return Data(repeating: index.isMultiple(of: 2) ? 0xff : 0, count: 64)
        }
    }

    func responses(_ index: Int, directly: Bool, prefix: Data? = nil) -> [Data] {
        let selector = ConfigurationBackup.requests[index].selector
        var reports = completeRead(selector, bytes: (prefix ?? prefixes[index]) + prefetched[index])
        if !directly { reports.remove(at: reports.count - 2) }
        return reports
    }

    var nominalResponses: [Data] { prefixes.indices.flatMap { responses($0, directly: false) } }
}

@Test(arguments: [[], [1, 5]] as [[Int]], [false, true])
func fastBackupOnlyRereadsAmbiguousPagesAndMatchesDirectBytes(mixed: [Int], continuing: Bool) async throws {
    let fixture = PrefetchBackupFixture(mixed: mixed)
    let selectors = ConfigurationBackup.requests.map(\.selector)
    let session = RecordedFeature(fixture.nominalResponses + mixed.flatMap { fixture.responses($0, directly: true) })
    var idleAfterSets: [Int] = []
    var log: [String] = []
    let fast = try await ConfigurationBackup.readResolvingPrefetch(via: session, settleLastPrefetch: continuing,
        waitAfterPrefetch: { idleAfterSets.append(session.sent.count) }, log: { log.append($0) })
    let directSession = RecordedFeature(selectors.indices.flatMap { fixture.responses($0, directly: selectors[$0] != .macros) })
    let direct = try await ConfigurationBackup.read(via: directSession, waitAfterPrefetch: {})

    #expect(fast.regions == direct.regions && fast.formatVersion == 3 && !fast.complete)
    #expect(fast.regions.reduce(0) { $0 + $1.byteCount } == 7168)
    #expect(session.sent == (selectors + mixed.map { selectors[$0] }).flatMap { [.select($0), .finishRead] })
    #expect(session.responses.isEmpty && directSession.responses.isEmpty)
    let expectedWaits = continuing ? [20, 22] : [20]
    #expect(idleAfterSets == (mixed.isEmpty ? [] : expectedWaits))
    #expect(log.count { $0.contains("read directly") } == mixed.count)
    #expect(log.count { $0.contains("determined by accumulator") } == 8 - mixed.count)
}

@Test func fastBackupRejectsARereadWithSameSumAndChangedSavedData() async throws {
    let fixture = PrefetchBackupFixture(mixed: [5])
    var changed = fixture.prefixes[5]
    changed[0] += 1
    changed[1] -= 1
    let session = RecordedFeature(fixture.nominalResponses + fixture.responses(5, directly: true, prefix: changed))
    do {
        _ = try await ConfigurationBackup.readResolvingPrefetch(via: session, waitAfterPrefetch: {}, log: { _ in })
        Issue.record("快照在已读数据变化后仍导出")
    } catch let error as QKError {
        #expect(error.description.contains("重读 generalSettings 时配置数据或累计和已改变"))
    }
    #expect(session.sent.count == 20 && session.responses.isEmpty)
}

@Test(arguments: [false, true])
func backupUsesOnlyKnownLogicalBanksAndPreservesTheirRawBytes(includePrefetch: Bool) async throws {
    let selectors: [ReadSelector] = [
        .keymapStorage(.zero), .keymapStorage(.one), .keymapStorage(.two), .keymapStorage(.three), .lightingProfile, .generalSettings, .macros,
        .keyLighting, .bankAC00
    ]
    let pageCounts = [9, 9, 9, 9, 1, 1, 48, 9, 9]
    let capturedPageCounts = zip(selectors, pageCounts).map { selector, count in
        count + (includePrefetch && selector != .macros ? 1 : 0)
    }
    let lengths = capturedPageCounts.map { $0 * 64 }
    var responses: [Data] = []
    var allBytes: [Data] = []
    for (index, selector) in selectors.enumerated() {
        let pattern = UInt8(index + 1)
        var bytes = Data(repeating: pattern, count: pageCounts[index] * 64)
        if capturedPageCounts[index] > pageCounts[index] {
            bytes.append(Data(repeating: pattern + 30, count: 64))
        }
        allBytes.append(bytes)
        responses.append(ack(.select(selector)))
        for offset in stride(from: 0, to: bytes.count, by: 64) {
            responses.append(Data(bytes[offset..<(offset + 64)]))
        }
        var end = ack(.finishRead)
        let sum = PagedRead.byteSum(bytes) + (selector == .macros ? UInt32(64 * selectors.count) : 0)
        for index in 0..<4 { end[4 + index] = UInt8(truncatingIfNeeded: sum >> (8 * index)) }
        responses.append(end)
    }
    let session = RecordedFeature(responses)
    var idleChecks: [Int] = []
    let wait: (() async throws -> Void)? = includePrefetch ? { idleChecks.append(session.sent.count) } : nil
    let backup = try await ConfigurationBackup.read(via: session, waitAfterPrefetch: wait)
    #expect(backup.formatVersion == (includePrefetch ? 3 : 2) && !backup.complete && backup.usbRelease == 0x0116)
    #expect(idleChecks == (includePrefetch ? [2, 4, 6, 8, 10, 12, 16] : []))
    #expect(backup.regions.map(\.flashAddress) == [0x9400, 0xb000, 0xb400, 0xb800, 0x9800, 0x9000, 0xa000, 0x9c00, 0xac00])
    #expect(backup.regions.map(\.byteCount) == lengths && backup.regions.map(\.bytes) == allBytes)
    #expect(backup.regions.map(\.sha256) == allBytes.map { SHA256.hash(data: $0).hex })
    #expect(session.sent == selectors.flatMap { [ReadFrame.select($0), .finishRead] })
    let expectedReportIDs: [Int] = capturedPageCounts.flatMap {
        [4] + Array(repeating: 0, count: $0) + [4]
    }
    #expect(session.getIDs == expectedReportIDs)
    #expect(session.sent[6].bytes.prefix(9) == Data([4, 0x10, 3, 0, 0, 0, 0, 0, 9]))
    #expect(session.sent[14].bytes.prefix(9) == Data([4, 0x22, 0, 0, 0, 0, 0, 0, 9]))
    #expect(session.sent[16].bytes.prefix(9) == Data([4, 0x26, 0, 0, 0, 0, 0, 0, 9]))

    // Stop before any more selectors if the second bank has an invalid ACK.
    let interrupted = RecordedFeature(Array(responses.prefix(capturedPageCounts[0] + 2)) + [Data(count: 64)])
    await #expect(throws: QKError.self) { try await ConfigurationBackup.read(via: interrupted, waitAfterPrefetch: wait) }
    #expect(interrupted.sent == [.select(.keymapStorage(.zero)), .finishRead, .select(.keymapStorage(.one))])
}
