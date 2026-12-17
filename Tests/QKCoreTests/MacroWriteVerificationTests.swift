import Foundation
import Testing
@testable import QKCore

private actor MemoryMacroChannel: MacroWriteChannel {
    enum CancellationPoint {
        case afterSelection, afterFirstDataPage
    }

    struct Region {
        let name: String
        let address: UInt32
        let selector: ReadSelector
        var bytes: Data { Data(count: selector.pages * 64) }
    }

    private let regions: [Region] = [
        .init(name: "keymap0", address: 0x9400, selector: .keymapStorage(.zero)),
        .init(name: "keymap1", address: 0xb000, selector: .keymapStorage(.one)),
        .init(name: "keymap2", address: 0xb400, selector: .keymapStorage(.two)),
        .init(name: "keymap3", address: 0xb800, selector: .keymapStorage(.three)),
        .init(name: "lightingProfile", address: 0x9800, selector: .lightingProfile),
        .init(name: "generalSettings", address: 0x9000, selector: .generalSettings),
        .init(name: "macros", address: 0xa000, selector: .macros),
        .init(name: "keyLighting", address: 0x9c00, selector: .keyLighting),
        .init(name: "bankAC00", address: 0xac00, selector: .bankAC00)
    ]
    private var pending: Data?
    private var reading = Data()
    private var offset = 0
    private var keymaps: [KeymapBank: Data] = [:]
    private var writingLayer: KeymapBank?
    private var interruptLayer: KeymapBank?
    private var prefetchSum: UInt32 = 0
    private var writing = Data()
    private var eraseSource = Data()
    var macroBank = Data(count: 3072)
    var acknowledgedWrites: [UInt8] = []
    var attemptedDataPages = 0
    var simulatedIdleChecks = 0
    var interruptSecondDataPage = false
    private var cancelAt: CancellationPoint?
    private var connected = true
    private let disconnectOnCancel: Bool

    init(cancelAt: CancellationPoint? = nil, disconnectOnCancel: Bool = false) {
        self.cancelAt = cancelAt
        self.disconnectOnCancel = disconnectOnCancel
    }

    func interruptKeymap(_ layer: KeymapBank) { interruptLayer = layer }
    func simulateSecondPageInterruption() { interruptSecondDataPage = true }
    func reconnect() { connected = true }
    func installOriginalMacro(_ payload: Data) { macroBank.replaceSubrange(0..<payload.count, with: payload) }

    func backupData(boundSlot: Bool = false, inaccurateMacroSum: Bool = false) throws -> Data {
        let captured = regions.map { region in
            var bytes = region.name == "macros" ? macroBank : region.bytes
            if boundSlot && region.name == "keymap3" {
                bytes[0x38] = 0x83
                bytes[191] = 0xa5
            }
            let sum = PagedRead.byteSum(bytes) + (inaccurateMacroSum && region.name == "macros" ? 1 : 0)
            return BackedUpRegion(name: region.name, flashAddress: region.address, page: .init(bytes: bytes, accumulator: sum))
        }
        return try JSONEncoder().encode(ConfigurationBackup(formatVersion: 2, product: "QK65V2", usbRelease: 0x0116,
            descriptorFingerprint: HIDTransport.ansi116DescriptorFingerprint, complete: false, regions: captured))
    }

    func send(_ frame: ReadFrame) async throws {
        switch frame {
        case .select(let selector):
            reading = selector == .macros ? macroBank : try #require(regions.first { $0.selector == selector }).bytes
            prefetchSum = 0
            if case .keymapStorage(let bank) = selector, let written = keymaps[bank] {
                reading = written
                prefetchSum = 64 * 0xff
            }
            offset = 0
            stageAck(frame.bytes)
        case .finishRead:
            #expect(offset == reading.count)
            stageAck(frame.bytes, sum: PagedRead.byteSum(reading) + prefetchSum)
        }
    }

    func get(id: Int) async throws -> Data {
        if id == 4, let ack = pending {
            pending = nil
            if ack[1] == 0x15 { cancelOperation(at: .afterSelection) }
            return ack
        }
        #expect(id == 0 && offset + 64 <= reading.count)
        defer { offset += 64 }
        return Data(reading[offset..<(offset + 64)])
    }

    func sendMacroReport(_ bytes: Data, id: Int) async throws {
        if id == 0 {
            if interruptSecondDataPage && writing.count == 64 {
                interruptSecondDataPage = false
                throw QKError("synthetic disconnect")
            }
            attemptedDataPages += 1
            writing.append(bytes)
            if let writingLayer {
                keymaps[writingLayer] = writing + Data(repeating: 0xff, count: 576 - writing.count)
                if writingLayer == interruptLayer {
                    interruptLayer = nil
                    throw QKError("synthetic interruption after first keymap page")
                }
                return
            }
            macroBank = try MacroWritePlan.expectedBank(afterWriting: writing, over: eraseSource)
            if writing.count == 64 { cancelOperation(at: .afterFirstDataPage) }
            return
        }
        #expect(id == 4)
        acknowledgedWrites.append(bytes[1])
        if bytes[1] == 0x11 {
            let bank = try #require(KeymapBank(rawValue: bytes[2]))
            writingLayer = bank
            writing = Data()
        } else if bytes[1] == 0x15 {
            writingLayer = nil
            eraseSource = macroBank
            writing = Data()
        }
        stageAck(bytes, sum: bytes[1] == 2 ? PagedRead.byteSum(writing) : 0)
    }

    private func stageAck(_ request: Data, sum: UInt32 = 0) {
        var ack = request
        ack[3] = 1
        for index in 0..<4 { ack[4 + index] = UInt8(truncatingIfNeeded: sum >> (8 * index)) }
        pending = ack
    }

    private func cancelOperation(at point: CancellationPoint) {
        guard cancelAt == point else { return }
        cancelAt = nil
        connected = !disconnectOnCancel
        withUnsafeCurrentTask { $0?.cancel() }
    }

    func waitForIdle() async throws {
        simulatedIdleChecks += 1
        try Task.checkCancellation()
        guard connected else { throw QKError("synthetic disconnect") }
    }
}

@Test func macroExperimentPreflightRejectsBoundSlotsAndChecksTheExactPrefetchSum() async throws {
    let channel = MemoryMacroChannel()
    let bound = try await channel.backupData(boundSlot: true)
    let invalid = try await channel.backupData(inaccurateMacroSum: true)
    #expect(throws: QKError.self) { try MacroWriteVerification(backupData: bound) }
    #expect(throws: QKError.self) { try MacroWriteVerification(backupData: invalid) }
    let trial = try await MacroWriteVerification(backupData: channel.backupData())
    let result = try await trial.run(.preflight, via: channel, waitForIdle: channel.waitForIdle)
    #expect(result.comparedOtherRegions == 8 && result.testedSlot == 16 && !result.flashWriteAttempted)
    #expect(await channel.acknowledgedWrites.isEmpty)
}

@Test func macroExperimentValidatesSaveAndRestoresTheOriginalBank() async throws {
    let channel = MemoryMacroChannel()
    let trial = try await MacroWriteVerification(backupData: channel.backupData())
    let result = try await trial.run(.exercise, via: channel, waitForIdle: channel.waitForIdle)
    #expect(result.temporaryMacroSHA256 == result.plannedMacroSHA256)
    #expect(result.restoredMacroSHA256 == result.originalMacroSHA256 && result.flashWriteAttempted)
    #expect(await channel.attemptedDataPages == 8 + 48)
    #expect(await channel.simulatedIdleChecks == 0)
    #expect(await channel.macroBank == Data(count: 3072))
}

@Test func macroExperimentWaitsForIdleAndRestoresAfterTheFirstDataPage() async throws {
    let channel = MemoryMacroChannel()
    await channel.simulateSecondPageInterruption()
    let trial = try await MacroWriteVerification(backupData: channel.backupData())
    await #expect(throws: QKError.self) {
        try await trial.run(.exercise, via: channel, waitForIdle: channel.waitForIdle)
    }
    #expect(await channel.acknowledgedWrites == [0x19, 0x15, 0x19, 0x15, 2])
    #expect(await channel.attemptedDataPages == 1 + 48)
    #expect(await channel.simulatedIdleChecks == 1)
    #expect(await channel.macroBank == Data(count: 3072))
}

@Test func ordinaryMacroSaveVerifiesTheBankAndDoesNotApplyAStaleEdit() async throws {
    let channel = MemoryMacroChannel()
    let wait = OfficialLayoutMacro.Record(description: "", type: 1, value: 17)
    let initial = try MacroWritePlan.encode([.init(id: 1, records: [wait])])
    await channel.installOriginalMacro(initial)
    let bank = try await MacroDeviceBank(backupData: channel.backupData())
    let plan = try MacroWritePlan.edit([.init(id: 4, records: [wait])], in: bank.original)
    let expectedBlocks = try MacroBankFormat.storedBlocks(in: bank.original.bytes)

    let unchanged = try await bank.replace(Data(), via: channel, waitForIdle: channel.waitForIdle)
    #expect(unchanged.saved == bank.original)
    #expect(await channel.acknowledgedWrites.isEmpty)

    let saved = try await bank.replace(plan.writePayload, via: channel, waitForIdle: channel.waitForIdle)
    let storedBlocks = try MacroBankFormat.storedBlocks(in: saved.saved.bytes)
    #expect(saved.restored == nil && saved.saved.sha256 == plan.expectedSHA256)
    #expect(storedBlocks[1] == expectedBlocks[1] && storedBlocks[4] == expectedBlocks[1])
    #expect(await channel.attemptedDataPages == plan.writePages)

    await #expect(throws: QKError.self) { try await bank.replace(plan.writePayload, via: channel, waitForIdle: channel.waitForIdle) }
    #expect(await channel.attemptedDataPages == plan.writePages)
    #expect(await channel.macroBank == saved.saved.bytes)

    let restored = try await bank.restore(via: channel)
    #expect(restored.before == saved.saved && restored.after == bank.original)
    #expect(await channel.macroBank == bank.original.bytes)
    #expect(await channel.attemptedDataPages == plan.writePages + 48)
    #expect(await channel.simulatedIdleChecks == 0)
}

@Test func manualMacroEditsSurviveRepeatedSavesAndReopening() async throws {
    let channel = MemoryMacroChannel()
    let wait = OfficialLayoutMacro.Record(description: "", type: 1, value: 17)
    let initial = try MacroWritePlan.encode([.init(id: 1, records: [wait])])
    await channel.installOriginalMacro(initial)

    let edits: [MacroSlotEdit] = [
        .insert(slot: 16, before: nil, event: .key(code: 4, pressed: true)),
        .insert(slot: 16, before: nil, event: .key(code: 4, pressed: false)),
        .changeDelay(slot: 16, row: 2, milliseconds: 42),
        .insert(slot: 16, before: 3, event: .mouseButton(button: .right, pressed: true)),
        .insert(slot: 16, before: nil, event: .mouseButton(button: .right, pressed: false))
    ]
    for edit in edits {
        let bank = try await MacroDeviceBank(backupData: channel.backupData())
        let draft = try MacroEditDraft.prepare(bank: bank.original, edit: edit)
        _ = try await bank.replace(draft.plan.writePayload, via: channel, waitForIdle: channel.waitForIdle)
    }

    let reopened = try await MacroDeviceBank(backupData: channel.backupData())
    let slots = try MacroSummary(reopened.original.bytes, includeRecords: true).slots
    #expect(slots[0].records?.map(\.hex) == ["11000050"])
    #expect(slots[1..<15].allSatisfy { $0.state == .empty })
    #expect(slots[15].records?.map(\.hex) == [
        "000004b0", "2a000050", "00000290", "0a000050", "00000430", "0a000050", "00000210"
    ])
}

@Test func cancellingMacroSaveAfterSelectionDoesNotProgramData() async throws {
    let channel = MemoryMacroChannel(cancelAt: .afterSelection)
    let trial = try await MacroWriteVerification(backupData: channel.backupData())
    let operation = Task { try await trial.run(.exercise, via: channel, waitForIdle: channel.waitForIdle) }
    await #expect(throws: CancellationError.self) { try await operation.value }
    #expect(await channel.acknowledgedWrites == [0x19, 0x15])
    #expect(await channel.attemptedDataPages == 0)
    #expect(await channel.simulatedIdleChecks == 0)
    #expect(await channel.macroBank == Data(count: 3072))
}

@Test func cancellingMacroSaveAfterFirstPageRestoresBeforeReturning() async throws {
    let channel = MemoryMacroChannel(cancelAt: .afterFirstDataPage)
    let original = try MacroWritePlan.encode([.init(id: 1, records: [.init(description: "", type: 1, value: 17)])])
    await channel.installOriginalMacro(original)
    let bank = try await MacroDeviceBank(backupData: channel.backupData())
    let plan = try MacroWritePlan.edit([.init(id: 4, records: [.init(description: "", type: 1, value: 28)])], in: bank.original)
    let operation = Task { try await bank.replace(plan.writePayload, via: channel, waitForIdle: channel.waitForIdle) }
    await #expect(throws: QKError.self) { try await operation.value }
    #expect(await channel.acknowledgedWrites == [0x19, 0x15, 0x19, 0x15, 2])
    #expect(await channel.attemptedDataPages == 1 + 48)
    #expect(await channel.simulatedIdleChecks == 1)
    #expect(await channel.macroBank == bank.original.bytes)
}

@Test func cancelledMacroSaveCanRecoverAfterDeviceReconnects() async throws {
    let channel = MemoryMacroChannel(cancelAt: .afterFirstDataPage, disconnectOnCancel: true)
    let bank = try await MacroDeviceBank(backupData: channel.backupData())
    let plan = try MacroWritePlan.edit([.init(id: 4, records: [.init(description: "", type: 1, value: 28)])], in: bank.original)
    let operation = Task { try await bank.replace(plan.writePayload, via: channel, waitForIdle: channel.waitForIdle) }
    do {
        _ = try await operation.value
        Issue.record("disconnected write succeeded")
    } catch let error as QKError {
        #expect(error.description.contains("自动恢复未能确认"))
        #expect(error.description.contains("synthetic disconnect"))
    }
    #expect(await channel.attemptedDataPages == 1)
    await channel.reconnect()
    let restored = try await bank.restore(via: channel)
    #expect(restored.after == bank.original)
    #expect(await channel.attemptedDataPages == 1 + 48)
}

@Test(arguments: [false, true])
func nativeLayoutVerifiesMacrosAndLayersOrRestoresBothAfterInterruption(interrupt: Bool) async throws {
    let channel = MemoryMacroChannel()
    let wait = OfficialLayoutMacro.Record(description: "", type: 1, value: 17)
    let initial = try MacroWritePlan.encode([.init(id: 1, records: [wait]), .init(id: 2, records: [wait])])
    await channel.installOriginalMacro(initial)
    let before = try await ConfigurationBackup.readResolvingPrefetch(via: channel,
        waitAfterPrefetch: channel.waitForIdle, log: { _ in })
    let xml = Data("""
        <layout value="12"><keyitems>
          <item key_value="4" fnlayer="0" layoutkeyvalue="256" layoutkeydesc=""/>
          <item key_value="4" fnlayer="1" layoutkeyvalue="5" layoutkeydesc="B"/>
          <item key_value="4" fnlayer="3" layoutkeyvalue="6" layoutkeydesc="C"/>
        </keyitems>
        <macro macroid="2"/>
        <macro macroid="3"><item type="1" value="42" desc=""/></macro>
        </layout>
        """.utf8)
    let plan = try LayoutWritePlan.prepareForDevice(layout: xml, backup: before)
    #expect(plan.changedMacroSlots == [2, 3])
    #expect(plan.regions.map(\.name) == ["macros", "keymap0", "keymap1", "keymap3"])
    if interrupt {
        await channel.interruptKeymap(.three)
        await #expect(throws: QKError.self) {
            try await plan.applyAndVerify(via: channel, waitForIdle: channel.waitForIdle)
        }
        let restored = try await ConfigurationBackup.readResolvingPrefetch(via: channel,
            waitAfterPrefetch: channel.waitForIdle, log: { _ in })
        #expect(try restored.checkedMacroPrefetch() == before.checkedMacroPrefetch())
        for layer in KeymapBank.allCases {
            #expect(try restored.keymapLayer(layer).bytes == before.keymapLayer(layer).bytes)
        }
        #expect(await channel.acknowledgedWrites.filter { $0 == 0x11 }.count == 6)
    } else {
        let verified = try await plan.applyAndVerify(via: channel, waitForIdle: channel.waitForIdle)
        let layers = try KeymapBank.allCases.map { try verified.keymapLayer($0).layer }
        #expect(layers.map(\.validityMarker) == [0xa5, 0xa5, 0, 0xa5])
        #expect(layers.map { $0.keys.first { $0.index == 0x38 }?.layerCode } == [0, 5, 4, 6])
        let slots = try MacroSummary(verified.checkedMacroPrefetch().bytes, includeRecords: true).slots
        #expect(slots[0].records?.first?.action == .delay(ticks: 17))
        #expect(slots[1].state == .empty)
        #expect(slots[2].records?.first?.action == .delay(ticks: 42))
        let displayOnly = Data(#"<layout value="2"><keyitems/></layout>"#.utf8)
        #expect(try LayoutWritePlan.prepareForDevice(layout: displayOnly, backup: verified).regions.isEmpty)
        #expect(try LayoutWritePlan.prepareForDevice(layout: xml, backup: verified).regions.isEmpty)
        let writes = await channel.attemptedDataPages
        await #expect(throws: QKError.self) {
            try await plan.applyAndVerify(via: channel, waitForIdle: channel.waitForIdle)
        }
        #expect(await channel.attemptedDataPages == writes)
    }
}

@Test func layoutHomeEditVerifiesWithoutWatchdogPauses() async throws {
    let channel = MemoryMacroChannel()
    let before = try await ConfigurationBackup.readResolvingPrefetch(via: channel,
        waitAfterPrefetch: channel.waitForIdle, log: { _ in })
    let xml = Data("""
        <layout><keyitems>
          <item key_value="74" fnlayer="0" layoutkeyvalue="5" layoutkeydesc="B"/>
        </keyitems></layout>
        """.utf8)
    let plan = try LayoutWritePlan.prepareForDevice(layout: xml, backup: before)
    #expect(plan.regions.map(\.name) == ["keymap0"])
    let verified = try await plan.applyAndVerify(via: channel, waitForIdle: channel.waitForIdle)
    let layer = try verified.keymapLayer(.zero).layer
    #expect(layer.keys.first { $0.index == 0x75 }?.layerCode == 5)
    #expect(await channel.simulatedIdleChecks == 0)
}
