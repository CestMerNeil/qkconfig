import Foundation
import Testing
@testable import QKCore

@Test func macroSummaryReportsOnlySafeRecordCounts() throws {
    var bank = Data(count: 3072)
    bank.replaceSubrange(0..<4, with: [0x90, 0x01, 0, 0])
    bank[0x190] = 2
    bank.replaceSubrange(4..<8, with: [0xff, 0xff, 0xff, 0xff])
    bank.replaceSubrange(8..<12, with: [0xf8, 0x0b, 0, 0])
    bank[0xbf8] = 1
    bank.replaceSubrange(0x3c..<0x40, with: [0xa0, 0x01, 0, 0])
    bank[0x1a0] = 4
    let summary = try MacroSummary(bank)
    #expect(summary.slots.count == 16)
    #expect(summary.slots[0] == MacroSlot(slot: 1, state: .hasRecords, recordCount: 2))
    #expect(summary.slots[1...2].allSatisfy { $0.state == .unrecognized && $0.recordCount == nil })
    #expect(summary.slots[3].state == .empty && summary.slots[3].recordCount == nil)
    #expect(summary.slots[15] == MacroSlot(slot: 16, state: .hasRecords, recordCount: 4))
    #expect(throws: QKError.self) { try MacroSummary(Data(count: 3071)) }
}

@Test func macroReadDecodesTheOriginalClientFixtureAndPreservesInspectOutput() throws {
    var bank = Data(count: 3072)
    bank.replaceSubrange(0..<4, with: [0x90, 1, 0, 0])
    bank[0x190] = 7
    bank.replaceSubrange(0x198..<0x1b4, with: [
        0, 0, 0x04, 0xb0, 0x34, 0x12, 0, 0x50, 0, 0, 0x04, 0x30, 10, 0, 0, 0x50,
        0, 0, 1, 0x90, 25, 0, 0, 0x50, 0, 0, 1, 0x10
    ] as [UInt8])
    #expect(try MacroSummary(bank).slots[0].records == nil)

    let detail = try MacroSummary(bank, includeRecords: true)
    let records = try #require(detail.slots[0].records)
    #expect(records.map(\.action) == [
        .key(code: 4, pressed: true), .delay(ticks: 4660), .key(code: 4, pressed: false), .delay(ticks: 10),
        .mouseButton(mask: 1, pressed: true), .delay(ticks: 25), .mouseButton(mask: 1, pressed: false)
    ])
    #expect(records[0].key?.name == "A")
    #expect(records[1].hex == "34120050")
    #expect(detail.slots[1].state == .empty && detail.slots[1].records == nil)
}

@Test func macroRecordsKeepTheFullDelayFieldAndPreserveUnknownTypes() {
    let wheel: [UInt8] = [0, 0, 0xfe, 0x20]
    let delay: [UInt8] = [0xab, 0xcd, 0xef, 0x57]
    let unknown: [UInt8] = [0, 0, 12, 0xe0]
    #expect(MacroRecord(wheel[...]).action == .mouseWheel(delta: -2))
    #expect(MacroRecord(delay[...]).action == .delay(ticks: 0x07ef_cdab))
    #expect(MacroRecord(unknown[...]).action == .unknown(tag: 0xe0))
    #expect(MacroRecord(unknown[...]).hex == "00000ce0")
}

@Test func macroWriterMatchesMacPaddingAndKeepsUnaffectedSectorsInItsPrediction() throws {
    let blank = try MacroWritePlan.encode([])
    #expect(blank.count == 512 && blank.suffix(2) == Data([0xaa, 0x55]))
    #expect(blank.dropLast(2).allSatisfy { $0 == 0 })

    let wait = OfficialLayoutMacro.Record(description: "", type: 1, value: 5)
    let aligned = try MacroWritePlan.encode([.init(id: 16, records: Array(repeating: wait, count: 10))])
    #expect(aligned.count == 512)
    #expect(aligned[60..<64] == Data([0x90, 1, 0, 0]) && aligned[0x190] == 10)
    #expect(aligned.suffix(2) == Data([0xaa, 0x55]))

    let saved = Data(repeating: 0x5a, count: 3072)
    let predicted = try MacroWritePlan.expectedBank(afterWriting: aligned, over: saved)
    #expect(predicted.prefix(512) == aligned)
    #expect(predicted[512..<1024] == Data(repeating: 0xff, count: 512))
    #expect(predicted.dropFirst(1024) == saved.dropFirst(1024))
    #expect(try MacroWritePlan.expectedBank(afterWriting: saved, over: predicted) == saved)
    #expect(throws: QKError.self) {
        try MacroWritePlan.encode([.init(id: 16, records: Array(repeating: wait, count: 651))])
    }
}

private func sparseMacroRegion() -> BackedUpRegion {
    var bytes = Data(count: MacroBankFormat.bankBytes)
    bytes.replaceSubrange(0..<4, with: [0xb0, 1, 0, 0])
    bytes.replaceSubrange(12..<16, with: [0x90, 1, 0, 0])
    bytes.replaceSubrange(204..<208, with: [0x50, 8, 0, 0])
    bytes.replaceSubrange(0x1b0..<0x1bc, with: [1, 0, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 5, 0, 0, 0x50])
    bytes.replaceSubrange(0x190..<0x19c, with: [1, 0, 3, 2, 1, 0, 5, 6, 1, 2, 0x70, 0xe0])
    bytes.replaceSubrange(0x850..<0x85c, with: [1, 0, 8, 7, 6, 5, 4, 3, 3, 0, 0, 0x50])
    return BackedUpRegion(name: "macros", flashAddress: 0xa000, page: .init(bytes: bytes, accumulator: PagedRead.byteSum(bytes)))
}

@Test func manualMacroDraftReusesTheBankWriterAndRetainsUnchangedSlots() throws {
    let bank = sparseMacroRegion()
    let draft = try MacroEditDraft.prepare(bank: bank, edits: Data("""
        {"slot":1,"edits":[
          {"op":"set-delay","row":1,"milliseconds":4660},
          {"op":"insert","before":1,"event":{"type":"key","code":4,"pressed":true}},
          {"op":"insert","event":{"type":"key","code":4,"pressed":false}},
          {"op":"insert","event":{"type":"button","button":"right","pressed":true}},
          {"op":"insert","event":{"type":"delay","milliseconds":25}},
          {"op":"insert","event":{"type":"button","button":"right","pressed":false}}
        ]}
        """.utf8))
    #expect(draft.rows.map(\.hex) == ["000004b0", "34120050", "00000430", "00000290", "19000050", "00000210"])
    #expect(draft.insertedDefaultDelays == 1 && draft.deviceRecordCount == 7)
    #expect(draft.plan.editedSlots == [1] && draft.plan.originalBank == bank.bytes && draft.plan.writePages == 9)
    let predicted = try MacroWritePlan.expectedBank(afterWriting: draft.plan.writePayload, over: bank.bytes)
    let blocks = try MacroBankFormat.storedBlocks(in: predicted)
    let before = try MacroBankFormat.storedBlocks(in: bank.bytes)
    #expect(blocks[4] == before[4] && blocks[52] == before[52])
    #expect(blocks[1]?.prefix(8) == Data([7, 0, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]))
    let saved = try MacroSummary(predicted, includeRecords: true)
    #expect(saved.slots[0].records?.map(\.hex) ==
        ["000004b0", "34120050", "00000430", "0a000050", "00000290", "19000050", "00000210"])
}

private func bankWithMacroRows(_ records: [[UInt8]]) -> BackedUpRegion {
    let bank = sparseMacroRegion()
    var bytes = bank.bytes
    bytes[0x1b0] = UInt8(records.count)
    let offset = 0x1b8
    bytes.replaceSubrange(offset..<(offset + records.count * 4), with: records.flatMap { $0 })
    return BackedUpRegion(name: bank.name, flashAddress: bank.flashAddress,
        page: .init(bytes: bytes, accumulator: PagedRead.byteSum(bytes)))
}

@Test func macroDraftReplicatesAdjacentMoveGuardsAndPairedRemoval() throws {
    let bank = bankWithMacroRows([
        [0, 0, 4, 0xb0], [4, 0, 0, 0x50], [0, 0, 4, 0xb0], [4, 0, 0, 0x50], [0, 0, 4, 0x30],
        [0xab, 0xcd, 0xef, 0x57], [1, 2, 3, 0xe0]
    ])
    let noChange = try MacroEditDraft.prepare(bank: bank, edits: Data("""
        {"slot":1,"edits":[{"op":"move-down","row":1},{"op":"move-up","row":5},{"op":"move-down","row":7}]}
        """.utf8))
    #expect(!noChange.plan.changed && noChange.plan.writePayload.isEmpty)
    #expect(noChange.rows.suffix(2).map(\.hex) == ["abcdef57", "010203e0"])

    let removed = try MacroEditDraft.prepare(bank: bank, edits: Data("""
        {"slot":1,"edits":[{"op":"delete","row":5}]}
        """.utf8))
    #expect(removed.rows.map(\.hex) == ["04000050", "000004b0", "04000050", "abcdef57", "010203e0"])
    #expect(removed.insertedDefaultDelays == 0)
    let cleared = try MacroEditDraft.prepare(bank: bank, edits: Data("""
        {"slot":1,"edits":[{"op":"clear"}]}
        """.utf8))
    let result = try MacroWritePlan.expectedBank(afterWriting: cleared.plan.writePayload, over: bank.bytes)
    #expect(cleared.deviceRecordCount == 0 && MacroBankFormat.offset(of: 1, in: Array(result)) == 0)
}

@Test func nativeMacroRemovalPairsTheSelectedReleaseWithItsOwnPress() throws {
    let bank = bankWithMacroRows([
        [0, 0, 4, 0xb0], [0, 0, 4, 0x30], [20, 0, 0, 0x50], [0, 0, 4, 0xb0], [0, 0, 4, 0x30]
    ])
    let edited = try MacroEditDraft.prepare(bank: bank, edit: .remove(slot: 1, row: 5))
    #expect(edited.rows.map(\.hex) == ["000004b0", "00000430", "14000050"])
}

@Test func nativeMacroInsertionKeepsTheOriginalTimingAndOtherSlots() throws {
    let bank = bankWithMacroRows([[0, 0, 4, 0xb0], [20, 0, 0, 0x50], [0, 0, 4, 0x30]])
    let edit = try MacroEditDraft.prepare(bank: bank,
        edit: .insert(slot: 1, before: 2, event: .mouseButton(button: .middle, pressed: true)))
    #expect(edit.rows.map(\.hex) == ["000004b0", "00000490", "14000050", "00000430"])
    #expect(edit.plan.editedSlots == [1] && edit.insertedDefaultDelays == 1)

    let predicted = try MacroWritePlan.expectedBank(afterWriting: edit.plan.writePayload, over: bank.bytes)
    var otherSlots = try MacroBankFormat.storedBlocks(in: predicted)
    let editedBlock = otherSlots.removeValue(forKey: 1)
    var originalOtherSlots = try MacroBankFormat.storedBlocks(in: bank.bytes)
    originalOtherSlots.removeValue(forKey: 1)
    #expect(otherSlots == originalOtherSlots)
    #expect(editedBlock?.prefix(8) == Data([5, 0, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]))
    let records = try #require(MacroSummary(predicted, includeRecords: true).slots[0].records)
    #expect(records.map(\.hex) == ["000004b0", "0a000050", "00000490", "14000050", "00000430"])

    let appended = try MacroEditDraft.prepare(bank: bank, edit: .insert(slot: 1, before: nil, event: .delay(milliseconds: 25)))
    #expect(appended.rows.map(\.hex) == ["000004b0", "14000050", "00000430", "19000050"])
    #expect(appended.insertedDefaultDelays == 0)
    let emptySlot = try MacroEditDraft.prepare(bank: bank, edit: .insert(slot: 16, before: nil, event: .key(code: 4, pressed: false)))
    #expect(emptySlot.rows.map(\.hex) == ["00000430"])
}

@Test func nativeMacroInsertionRejectsInvalidSlotsAndPositions() {
    let bank = sparseMacroRegion()
    for slot: UInt8 in [0, 17] {
        #expect(throws: QKError.self) {
            try MacroEditDraft.prepare(bank: bank, edit: .insert(slot: slot, before: nil, event: .delay(milliseconds: 1)))
        }
    }
    for before in [0, 3] {
        #expect(throws: QKError.self) {
            try MacroEditDraft.prepare(bank: bank, edit: .insert(slot: 1, before: before, event: .delay(milliseconds: 1)))
        }
    }
}

@Test(arguments: ["recorded", "none", "fixed"])
func macroDraftCompilesTheThreeRecordingTimingChoices(mode: String) throws {
    let bank = sparseMacroRegion()
    let draft = try MacroEditDraft.prepare(bank: bank, edits: Data("""
        {"slot":16,"edits":[{"op":"record","recording":{"timing":"\(mode)","milliseconds":12,"events":[
          {"atMilliseconds":400,"code":4,"pressed":true},
          {"atMilliseconds":437,"code":4,"pressed":false},
          {"atMilliseconds":42437,"code":161,"pressed":true},
          {"atMilliseconds":42437,"code":161,"pressed":false}
        ]}}]}
        """.utf8))
    let saved = try MacroWritePlan.expectedBank(afterWriting: draft.plan.writePayload, over: bank.bytes)
    let records = try #require(MacroSummary(saved, includeRecords: true).slots[15].records)
    let delays = records.compactMap { record -> UInt32? in
        if case .delay(let ticks) = record.action { return ticks }
        return nil
    }
    let expected: [UInt32] = mode == "recorded" ? [37, 31_000, 0] : Array(repeating: mode == "fixed" ? 12 : 10, count: 3)
    #expect(delays == expected && records.count == 7)
    #expect(draft.insertedDefaultDelays == (mode == "none" ? 3 : 0))
}

@Test func macroDraftRejectsBadIndicesAndInvalidRecordedTiming() {
    let invalid = [
        #"{"slot":0,"edits":[]}"#,
        #"{"slot":1,"edits":[{"op":"delete","row":0}]}"#,
        #"{"slot":1,"edits":[{"op":"insert","before":3,"event":{"type":"delay","milliseconds":7}}]}"#,
        #"{"slot":1,"edits":[{"op":"set-delay","row":1,"milliseconds":65536}]}"#,
        #"{"slot":1,"edits":[{"op":"record","recording":{"timing":"fixed","events":[]}}]}"#,
        #"{"slot":1,"edits":[{"op":"record","recording":{"timing":"recorded","events":[{"atMilliseconds":2,"code":4,"pressed":true},{"atMilliseconds":1,"code":4,"pressed":false}]}}]}"#
    ]
    for recipe in invalid {
        #expect(throws: QKError.self) { try MacroEditDraft.prepare(bank: sparseMacroRegion(), edits: Data(recipe.utf8)) }
    }
}

@Test func macroSlotEditKeepsOpaqueBlocksAndHeadersAndCanClearOneSlot() throws {
    let bank = sparseMacroRegion()
    let before = try MacroBankFormat.storedBlocks(in: bank.bytes)
    let delay = OfficialLayoutMacro.Record(description: "", type: 1, value: 13)
    let plan = try MacroWritePlan.edit([.init(id: 16, records: [delay]), .init(id: 1, records: [delay])], in: bank)
    let predicted = try MacroWritePlan.expectedBank(afterWriting: plan.writePayload, over: bank.bytes)
    let after = try MacroBankFormat.storedBlocks(in: predicted)
    #expect(plan.editedSlots == [1, 16] && plan.changed && plan.affectedSectors == 1)
    #expect(after[4] == before[4] && after[52] == before[52])
    #expect(after[1] == Data([1, 0, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 13, 0, 0, 0x50]))
    #expect(after[16] == Data([1, 0, 0, 0, 0, 0, 0, 0, 13, 0, 0, 0x50]))
    #expect(MacroBankFormat.offset(of: 52, in: Array(predicted)) != 0x850)
    #expect(predicted[1024...] == bank.bytes[1024...])

    let clear = try MacroWritePlan.edit([.init(id: 4, records: [])], in: bank)
    let clearedBytes = try MacroWritePlan.expectedBank(afterWriting: clear.writePayload, over: bank.bytes)
    let cleared = try MacroBankFormat.storedBlocks(in: clearedBytes)
    #expect(clear.editedSlots == [4] && cleared[4] == nil)
    #expect(cleared[1] == before[1] && cleared[52] == before[52])
}

@Test func effectiveNoOpMacroEditDoesNotRepackOrErase() throws {
    let bank = sparseMacroRegion()
    let originalDelay = OfficialLayoutMacro.Record(description: "renamed in XML", type: 1, value: 5)
    let plan = try MacroWritePlan.edit([.init(id: 1, records: [originalDelay]), .init(id: 16, records: [])], in: bank)
    #expect(!plan.changed && plan.editedSlots == [] && plan.writePayload.isEmpty)
    #expect(plan.writePages == 0 && plan.affectedSectors == 0 && plan.expectedSHA256 == bank.sha256)
}

@Test func macroEditorRejectsDirectoryEntriesItCannotPreserve() throws {
    let bank = sparseMacroRegion()
    for offset in [Data([0xb0, 1, 0, 0]), Data([0xfc, 0xb, 0, 0])] {
        var bytes = bank.bytes
        bytes.replaceSubrange(204..<208, with: offset)
        let damaged = BackedUpRegion(name: "macros", flashAddress: 0xa000, page: .init(bytes: bytes, accumulator: PagedRead.byteSum(bytes)))
        #expect(throws: QKError.self) { try MacroWritePlan.edit([.init(id: 4, records: [])], in: damaged) }
    }
}

private final class MacroWriteTestChannel: MacroWriteChannel {
    var reports: [(id: Int, bytes: Data)] = []
    var corruptAckFor: UInt8?
    var signalledWriteSum: UInt32 = 0

    func send(_ frame: ReadFrame) async throws { throw QKError("unexpected read") }

    func sendMacroReport(_ bytes: Data, id: Int) async throws {
        reports.append((id, bytes))
    }

    func get(id: Int) async throws -> Data {
        guard id == 4, let last = reports.last, last.id == 4 else { throw QKError("unexpected ACK request") }
        var ack = last.bytes
        ack[3] = 1
        if ack[1] == 2 {
            signalledWriteSum = reports.filter { $0.id == 0 }.reduce(0) { $0 + PagedRead.byteSum($1.bytes) }
            for index in 0..<4 { ack[4 + index] = UInt8(truncatingIfNeeded: signalledWriteSum >> (8 * index)) }
        }
        if ack[1] == corruptAckFor { ack[7] ^= 1 }
        return ack
    }
}

@Test func macroWriterValidatesAllAcksAndNeverSendsAnOverlongOrUnselectedPayload() async throws {
    let target = MacroWriteTestChannel()
    let payload = try MacroWritePlan.encode([])
    target.corruptAckFor = 0x15
    await #expect(throws: QKError.self) { try await MacroWriteTransaction.transfer(payload, via: target) }
    #expect(target.reports.map { $0.bytes[1] } == [0x19, 0x15])

    target.reports.removeAll()
    await #expect(throws: QKError.self) { try await MacroWriteTransaction.transfer(Data(count: 3136), via: target) }
    #expect(target.reports.isEmpty)

    target.corruptAckFor = 2
    await #expect(throws: QKError.self) { try await MacroWriteTransaction.transfer(payload, via: target) }
    #expect(target.reports.map(\.id) == [4, 4] + Array(repeating: 0, count: 8) + [4])
    #expect(target.signalledWriteSum == PagedRead.byteSum(payload))
}

@Test func nativeMacroEditorStagesMultipleRowsBeforeEncodingDelaysOnce() throws {
    let bank = sparseMacroRegion()
    var editor = try MacroEditDraft.Editor(bank: bank.bytes, slot: 16)
    try editor.append(.insert(slot: 16, before: nil, event: .key(code: 4, pressed: true)))
    try editor.append(.insert(slot: 16, before: nil, event: .key(code: 4, pressed: false)))
    #expect(editor.preview.recordCount == 2)
    try editor.append(.insert(slot: 16, before: 2, event: .delay(milliseconds: 10)))
    try editor.append(.changeDelay(slot: 16, row: 2, milliseconds: 15))
    let draft = try MacroEditDraft.prepare(bank: bank, edit: .saved(editor))
    #expect(draft.rows.map(\.hex) == ["000004b0", "0f000050", "00000430"])
    #expect(draft.insertedDefaultDelays == 0 && draft.plan.editedSlots == [16])
    #expect(draft.plan.originalBank == bank.bytes)
    try editor.append(.clear(slot: 16))
    #expect(!editor.changed)
    #expect(try MacroEditDraft.prepare(bank: bank, edit: .saved(editor)).plan.writePayload.isEmpty)
}

@Test func nativeMacroEditorRejectsWrongSlotAndReplacedBank() throws {
    let bank = sparseMacroRegion()
    var editor = try MacroEditDraft.Editor(bank: bank.bytes, slot: 1)
    try editor.append(.changeDelay(slot: 1, row: 1, milliseconds: 12))
    let before = editor.preview
    #expect(throws: QKError.self) { try editor.append(.clear(slot: 2)) }
    #expect(throws: QKError.self) { try editor.append(.remove(slot: 1, row: 2)) }
    #expect(editor.preview == before)
    let changed = bankWithMacroRows([[9, 0, 0, 0x50]])
    #expect(throws: QKError.self) { try MacroEditDraft.prepare(bank: changed, edit: .saved(editor)) }
}

@Test func nativeMacroRecordingCanBeEditedBeforeSaving() throws {
    let bank = sparseMacroRegion()
    var editor = try MacroEditDraft.Editor(bank: bank.bytes, slot: 1)
    let recipe = Data("""
        {"slot":1,"edits":[{"op":"record","recording":{"timing":"fixed","milliseconds":45,
        "events":[{"atMilliseconds":0,"code":4,"pressed":true},{"atMilliseconds":10,"code":4,"pressed":false}]}}]}
        """.utf8)
    try editor.append(.recording(recipe))
    #expect(editor.preview.records?[1].action == .delay(ticks: 45))
    try editor.append(.changeDelay(slot: 1, row: 2, milliseconds: 70))
    let draft = try MacroEditDraft.prepare(bank: bank, edit: .saved(editor))
    #expect(draft.rows.map(\.hex) == ["000004b0", "46000050", "00000430"])
    #expect(draft.plan.editedSlots == [1])
}
