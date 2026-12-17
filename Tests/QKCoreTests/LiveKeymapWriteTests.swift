import Foundation
import Testing
@testable import QKCore

private let bankBytes = KeymapWritePlan.writableBytes
private let firstThreePages = ReadSelector.keymap(.zero).pages * KeymapWritePlan.pageBytes

private func storedMap() -> Data {
    var bytes = Data(repeating: 0xff, count: bankBytes)
    bytes[0x38] = 0x04
    bytes[0x4e] = 0x05
    bytes[0x75] = 0xb9
    bytes[191] = 0xa5
    return bytes
}

private func keymap(_ bytes: Data, bank: KeymapBank = .zero) throws -> (KeymapLayer, PhysicalKeyLayout) {
    let stored = Data(bytes.prefix(firstThreePages))
    let selected = try KeymapLayer(bank: bank, data: stored, accumulator: PagedRead.byteSum(stored))
    let layout = try PhysicalKeyLayout.make(firmware: .ansi116, layers: [selected], layoutValue: 0, spacebar: .standard)
    return (selected, layout)
}

@Test(arguments: [KeymapBank.one, .two, .three])
func liveKeymapActivatesFactoryFnWithoutChangingUntargetedActions(bank: KeymapBank) throws {
    let original = Data(count: bankBytes)
    let (factory, layout) = try keymap(original, bank: bank)
    let key = try #require(layout.keys.first { $0.positionCode == 0x04 })
    let stored = try KeymapStorage(observed(original, extraSum: 0))
    let proposed = try #require(factory.applyingChanges([key.index: 0x05], to: original.prefix(firstThreePages)))
    let payload = stored.payload(updating: proposed)
    let plan = try LiveKeymapWrite(layer: factory, key: key, code: 0x05, observed: observed(original, extraSum: 0))
    #expect(plan.pageCount == 9 && payload.count == bankBytes)
    #expect(payload[191] == 0xa5 && payload[0x38] == 0x05)
    #expect(payload.dropFirst(firstThreePages).allSatisfy { $0 == 0 })
    #expect(factory.keys.filter { $0.index != key.index }.allSatisfy { payload[$0.index] == $0.layerCode })
    #expect(stored.restored.prefix(bankBytes) == original && stored.restored.suffix(64).allSatisfy { $0 == 0xff })
}

private func observed(_ bytes: Data, extraSum: UInt32 = 64 * 255) -> PagedRead {
    PagedRead(bytes: bytes, accumulator: PagedRead.byteSum(bytes) + extraSum)
}

private func readResponses(_ payload: Data, bank: KeymapBank = .zero) -> [Data] {
    let window = KeymapWritePlan.readback(after: payload)
    var selector = ReadFrame.select(.keymapStorage(bank)).bytes
    selector[3] = 1
    var finish = ReadFrame.finishRead.bytes
    finish[3] = 1
    let sum = PagedRead.byteSum(window)
    for offset in 0..<4 { finish[4 + offset] = UInt8(truncatingIfNeeded: sum >> (offset * 8)) }
    let pages = stride(from: 0, to: bankBytes, by: 64).map { Data(payload[$0..<($0 + 64)]) }
    return [selector] + pages + [finish]
}

private actor KeymapChannel: ReadChannel {
    private(set) var sent: [Data] = []
    private(set) var reads: [ReadFrame] = []
    private(set) var idleChecks = 0
    private var responses: [Data]
    private let failureAtSend: Int?

    init(_ responses: [Data], failureAtSend: Int? = nil) {
        self.responses = responses
        self.failureAtSend = failureAtSend
    }

    func send(_ frame: ReadFrame) async throws { reads.append(frame) }

    func get(id: Int) async throws -> Data {
        guard !responses.isEmpty else { throw QKError("缺少测试响应") }
        return responses.removeFirst()
    }

    func write(_ bytes: Data, id: Int) async throws {
        sent.append(bytes)
        if sent.count == failureAtSend { throw QKError("模拟分页写入中断") }
    }

    func idle() async throws { idleChecks += 1 }
}

@Test func liveHomeReplay() async throws {
    let original = storedMap()
    let (selected, layout) = try keymap(original)
    let home = try #require(layout.keys.first { $0.positionCode == 0x4a })
    #expect(home.index == 0x75)
    var updated = original
    updated[0x75] = 0x05
    let frames = FF13WriteReport.pagedWrite(updated.prefix(firstThreePages), command: 0x11, selection: 0)
    let channel = KeymapChannel(readResponses(original) + frames.compactMap(\.expectedAck) + readResponses(updated))

    let start = ContinuousClock.now
    let before = try await PagedRead.fetch(.keymapStorage(.zero), via: channel)
    let plan = try LiveKeymapWrite(layer: selected, key: home, code: 0x05, observed: before)
    let readback = try await plan.apply(via: channel, send: channel.write, waitForIdle: channel.idle)
    let elapsed = start.duration(to: .now)

    #expect(await channel.sent == frames.map(\.bytes))
    let read: [ReadFrame] = [.select(.keymapStorage(.zero)), .finishRead]
    #expect(await channel.reads == read + read)
    #expect(readback.keys.first { $0.index == 0x75 }?.layerCode == 0x05)
    #expect(readback.keys.first { $0.index == 0x38 }?.layerCode == 0x04)
    print("liveHomeReplay elapsed=\(elapsed)")
}

@Test(arguments: KeymapBank.allCases, [false, true])
func liveKeymapWritesOnlyTheSelectedLayerAndPreservesOtherBytes(bank: KeymapBank, hasSavedTail: Bool) async throws {
    var original = storedMap()
    if hasSavedTail { original[260] = 0x42 }
    let (selected, layout) = try keymap(original, bank: bank)
    #expect(layout.keys.count == 65)
    let key = try #require(layout.keys.first { $0.positionCode == 0x04 })
    #expect(key.scan == 0x0b && key.index == 0x38)
    #expect(layout.keys.first { $0.positionCode == 0x4a }?.index == 0x75)
    let plan = try LiveKeymapWrite(layer: selected, key: key, code: 0x05, observed: observed(original))
    #expect(plan.pageCount == (hasSavedTail ? 5 : 3))
    var updated = original
    updated[0x38] = 0x05
    let frames = FF13WriteReport.pagedWrite(updated.prefix(plan.pageCount * 64), command: 0x11, selection: bank.rawValue)
    let channel = KeymapChannel(frames.compactMap(\.expectedAck) + readResponses(updated, bank: bank))

    let readback = try await plan.apply(via: channel, send: channel.write, waitForIdle: channel.idle)
    #expect(await channel.sent == frames.map(\.bytes))
    #expect(await channel.reads == [.select(.keymapStorage(bank)), .finishRead])
    #expect(readback.selector == bank.rawValue)
    #expect(readback.keys.first { $0.index == 0x38 }?.layerCode == 0x05)
    #expect(readback.keys.first { $0.index == 0x75 }?.layerCode == 0xb9)
}

@Test func liveKeymapLeavesAnUnchangedFactoryLayerInactive() async throws {
    let original = Data(count: bankBytes)
    let (selected, layout) = try keymap(original, bank: .one)
    let key = try #require(layout.keys.first { $0.positionCode == 0x04 })
    let code = try #require(key.assignments.first?.code)
    let plan = try LiveKeymapWrite(layer: selected, key: key, code: code, observed: observed(original, extraSum: 0))
    let channel = KeymapChannel([])
    let result = try await plan.apply(via: channel, send: channel.write, waitForIdle: channel.idle)
    #expect(!result.storedBankSelected && result.sha256 == selected.sha256)
    #expect(await channel.sent.isEmpty)
}

@Test func liveKeymapDoesNotOverwriteUnrecognizedReadback() async throws {
    let original = storedMap()
    let (selected, layout) = try keymap(original)
    let key = try #require(layout.keys.first { $0.positionCode == 0x04 })
    let plan = try LiveKeymapWrite(layer: selected, key: key, code: 0x05, observed: observed(original))
    var updated = original
    updated[0x38] = 0x05
    let frames = KeymapWritePlan.makeReports(for: updated.prefix(firstThreePages), bank: .zero)
    updated[0x75] = 0xba
    let channel = KeymapChannel(frames.compactMap(\.expectedAck) + readResponses(updated) + readResponses(updated))
    await #expect(throws: QKError.self) {
        try await plan.apply(via: channel, send: channel.write, waitForIdle: channel.idle)
    }
    #expect(await channel.idleChecks == 1)
    #expect(await channel.sent == frames.map(\.bytes))
}

@Test func liveKeymapRejectsAStaleSnapshotOrAnUnwritablePrefetchPage() throws {
    let original = storedMap()
    let (selected, layout) = try keymap(original)
    let key = try #require(layout.keys.first { $0.positionCode == 0x04 })
    var changed = original
    changed[0x75] = 0xba
    #expect(throws: QKError.self) {
        try LiveKeymapWrite(layer: selected, key: key, code: 0x05, observed: observed(changed))
    }
    #expect(throws: QKError.self) {
        try LiveKeymapWrite(layer: selected, key: key, code: 0x05, observed: observed(original, extraSum: 0))
    }
}

@Test func liveKeymapRestoresAndChecksTheOriginalAfterAnInterruptedPage() async throws {
    let original = storedMap()
    let (selected, layout) = try keymap(original)
    let key = try #require(layout.keys.first { $0.positionCode == 0x04 })
    let plan = try LiveKeymapWrite(layer: selected, key: key, code: 0x05, observed: observed(original))
    var partial = Data(repeating: 0xff, count: bankBytes)
    partial.replaceSubrange(0..<64, with: original.prefix(64))
    partial[0x38] = 0x05
    let restore = KeymapWritePlan.makeReports(for: original.prefix(firstThreePages), bank: .zero)
    let controlACKs = restore.prefix(2).compactMap(\.expectedAck)
    let channel = KeymapChannel(controlACKs + readResponses(partial) + restore.compactMap(\.expectedAck) +
        readResponses(original), failureAtSend: 4)

    do {
        _ = try await plan.apply(via: channel, send: channel.write, waitForIdle: channel.idle)
        Issue.record("中断的写入不应报告成功")
    } catch {
        #expect(String(describing: error).contains("已读回原键位"))
    }
    let sent = await channel.sent
    #expect(sent.dropFirst(4).elementsEqual(restore.map(\.bytes)))
    #expect(await channel.idleChecks == 1)
}
