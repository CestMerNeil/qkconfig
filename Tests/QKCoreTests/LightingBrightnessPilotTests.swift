import CryptoKit
import Foundation
import Testing
@testable import QKCore

actor MemorySettingsChannel: MacroWriteChannel {
    private var bytes: Data
    private var pendingAck: Data?
    private var prepareReplies: [Data]
    private var earlyPage: Bool
    private var invalidReadSum = false
    private var readOffset = 0
    private var failNextSelection: Bool
    private let readBytes: Int
    private let selector: ReadSelector
    private var writeSelection: UInt8?
    private var settingsSelectors: [UInt8]
    private(set) var writtenPages: [Data] = []
    private(set) var operations: [UInt8] = []
    private(set) var featureCommands: [UInt8] = []
    private(set) var clockPages: [Data] = []

    init(_ bytes: Data, selector: ReadSelector = .lightingProfile, failAfterErase: Bool = false,
         readBytes: Int = 128, settingsSelectors: [UInt8] = [], prepareReplies: [Data] = [], earlyPage: Bool = false) {
        self.earlyPage = earlyPage
        self.prepareReplies = prepareReplies
        self.bytes = bytes
        self.selector = selector
        failNextSelection = failAfterErase
        self.readBytes = readBytes
        self.settingsSelectors = settingsSelectors
    }

    func corruptReadSum() { invalidReadSum = true }

    var snapshot: Data { bytes }

    func swapStoredBytes(_ first: Int, _ second: Int) {
        bytes.swapAt(first, second)
    }

    func send(_ frame: ReadFrame) async throws {
        operations.append(frame.bytes[1])
        switch frame {
        case .select(let requested) where requested == selector:
            if earlyPage {
                earlyPage = false
                pendingAck = Data(bytes.prefix(64))
                readOffset = 64
                return
            }
            var ack = frame.bytes
            ack[3] = 1
            pendingAck = ack
            readOffset = 0
        case .finishRead:
            #expect(readOffset == readBytes)
            pendingAck = FF13WriteReport.control(0x02, sum: invalidReadSum ? 0 : PagedRead.byteSum(bytes)).expectedAck
        default:
            Issue.record("Unexpected read selector: \(frame)")
        }
    }

    func get(id: Int) async throws -> Data {
        if id == 4 {
            let ack = try #require(pendingAck)
            pendingAck = nil
            return ack
        }
        #expect(id == 0 && readOffset < 128)
        defer { readOffset += 64 }
        return Data(bytes[readOffset..<(readOffset + 64)])
    }

    func sendMacroReport(_ page: Data, id: Int) async throws {
        operations.append(id == 0 ? 0 : page[1])
        if id == 0 {
            #expect(page.count == 64)
            if writeSelection == 0x28 { clockPages.append(page) }
            else {
                bytes.replaceSubrange(0..<64, with: page)
                writtenPages.append(page)
            }
            return
        }
        #expect(id == 4)
        featureCommands.append(page[1])
        switch page[1] {
        case 0x18:
            pendingAck = prepareReplies.isEmpty ? FF13WriteReport.control(0x18).expectedAck : prepareReplies.removeFirst()
        case 0x28:
            #expect(page == FF13WriteReport.control(0x28, pages: 1).bytes)
            writeSelection = 0x28
            pendingAck = FF13WriteReport.control(0x28, pages: 1).expectedAck
        case 0x13, 0x17:
            let command: UInt8 = selector == .lightingProfile ? 0x13 : 0x17
            let selection = settingsSelectors.isEmpty ? 0 : settingsSelectors.removeFirst()
            let select = FF13WriteReport.control(command, selector: selection, pages: 1)
            #expect(page == select.bytes)
            writeSelection = command
            bytes = Data(repeating: 0xff, count: 128)
            if failNextSelection {
                failNextSelection = false
                throw QKError("模拟设备擦除后收不到选择回执")
            }
            pendingAck = select.expectedAck
        case 0x02:
            let sum = writeSelection == 0x28 ? 0 : PagedRead.byteSum(bytes.prefix(64))
            pendingAck = FF13WriteReport.control(0x02, sum: sum).expectedAck
        default:
            Issue.record("Unexpected write command: \(page[1])")
        }
    }
}

private func lightingPilotBackup(_ lighting: Data) throws -> Data {
    let regions = ConfigurationBackup.requests.map { name, address, selector in
        let pageCount = selector.pages + (selector == .macros ? 0 : 1)
        let bytes = selector == .lightingProfile ? lighting : Data(count: pageCount * 64)
        return BackedUpRegion(name: name, flashAddress: address, page: .init(bytes: bytes, accumulator: PagedRead.byteSum(bytes)))
    }
    let backup = ConfigurationBackup(formatVersion: 3, product: "QK65V2", usbRelease: 0x0116,
        descriptorFingerprint: HIDTransport.ansi116DescriptorFingerprint, complete: false, regions: regions)
    return try JSONEncoder().encode(backup)
}

@Test(arguments: [false, true], [Optional<UInt8>.none, .some(1)])
func lightingBrightnessPilotRestoresTheCapturedPage(failAfterErase: Bool, targetBrightness: UInt8?) async throws {
    var baseline = Data(repeating: 0x42, count: 64) + Data(repeating: 0xff, count: 64)
    baseline[0] = 1
    baseline[9] = 5
    baseline.replaceSubrange(14..<16, with: [0xaa, 0x55])
    var temporary = baseline
    temporary[9] = targetBrightness ?? 4

    let backup = try lightingPilotBackup(baseline)
    let pilot = try LightingBrightnessPilot(backupData: backup, targetBrightness: targetBrightness)
    for firmware in StockWiredFirmware.allCases {
        #expect(!FF13Access.lightingBrightnessPilot(pilot).permits(firmware))
    }
    #expect(throws: QKError.self) { try LightingBrightnessPilot(backupData: backup, targetBrightness: 5) }
    #expect(throws: QKError.self) { try LightingBrightnessPilot(backupData: backup, targetBrightness: 6) }
    let channel = MemorySettingsChannel(baseline, failAfterErase: failAfterErase)
    #expect(!pilot.permitsWrite(FF13WriteReport.control(0x17, pages: 1).bytes, id: 4))
    #expect(!pilot.permitsWrite(FF13WriteReport.control(0x13, pages: 2).bytes, id: 4))
    #expect(!pilot.permitsWrite(Data(repeating: 0xff, count: 64), id: 0))

    if failAfterErase {
        await #expect(throws: QKError.self) {
            try await pilot.run(via: channel, waitForIdle: {}, observe: {
                Issue.record("The observation window must begin after verified write readback")
            }, log: { _ in })
        }
        #expect(await channel.writtenPages == [baseline.prefix(64)])
    } else {
        let result = try await pilot.run(via: channel, waitForIdle: {}, observe: {
            #expect(await channel.snapshot == temporary)
        }, log: { _ in })
        #expect(result.originalBrightness == 5 && result.temporaryBrightness == temporary[9] && result.restoredBrightness == 5)
        #expect(result.verifiedReadbackBytes == 128 && result.restoredReadbackSHA256 == result.originalReadbackSHA256)
        #expect(await channel.writtenPages == [temporary.prefix(64), baseline.prefix(64)])
    }
    #expect(await channel.snapshot == baseline)
}

@Test(arguments: [false, true])
func lightingStartsWithStockPrepareAndChainsVerifiedPages(earlyPage: Bool) async throws {
    var page = Data(count: 64)
    page[0] = 3
    page[9] = 2
    page[10] = 1
    page[14] = 0xaa
    page[15] = 0x55
    page[31] = 0x72
    let bytes = page + Data(repeating: 0xff, count: 64)
    let channel = MemorySettingsChannel(bytes, readBytes: 64, earlyPage: earlyPage)
    let pages = SavedStatusPages(lighting: .init(bytes: page, accumulator: PagedRead.byteSum(bytes)),
                                 settings: .init(bytes: Data(count: 64), accumulator: 0))
    let json = try JSONEncoder().encode(pages)
    #expect(!String(decoding: json, as: UTF8.self).contains("lightingSnapshot"))
    var current = try #require(pages.lightingReadback)
    for edit in [LightingEdit(brightness: 3), LightingEdit(speed: 4)] {
        let write = try LightingWrite(edit, baseline: current)
        current = try await write.apply(via: channel, send: channel.sendMacroReport, waitForIdle: {
            Issue.record("Normal writes should not enter recovery")
        })
    }
    let sequence: [UInt8] = [0x18, 0x13, 0, 0x02, 0x12, 0x02]
    #expect(await channel.operations == sequence + sequence)
    page[9] = 3
    page[10] = 4
    #expect(current.page.bytes == page)
    #expect(await channel.snapshot == page + Data(repeating: 0xff, count: 64))
}

@Test(arguments: [false, true])
func earlyLightingPageRejectsDifferentBytesOrInvalidSum(badSum: Bool) async throws {
    var page = Data(count: 64)
    page[0] = 3
    page[9] = 2
    page[10] = 1
    page.replaceSubrange(14..<16, with: [0xaa, 0x55])
    let channel = MemorySettingsChannel(page + Data(repeating: 0xff, count: 64), readBytes: 64, earlyPage: true)
    if badSum {
        await channel.corruptReadSum()
    } else {
        page[9] = 3
    }
    await #expect(throws: QKError.self) {
        try await PagedRead.fetch(.lightingProfile, via: channel, expectedLightingPage: page)
    }
    #expect(await channel.operations == (badSum ? [0x12, 0x02] : [0x12]))
}

@Test(arguments: [false, true])
func liveLightingRetriesOnlyPreparationBeforeErase(repeatedMismatch: Bool) async throws {
    var page = Data(count: 64)
    page[0] = 3
    page[9] = 2
    page[10] = 1
    page.replaceSubrange(14..<16, with: [0xaa, 0x55])
    let baseline = page + Data(repeating: 0xff, count: 64)
    var rejected = FF13WriteReport.control(0x18).bytes
    rejected[3] = 0xff
    let stale = try #require(FF13WriteReport.control(0x12, pages: 1).expectedAck)
    let channel = MemorySettingsChannel(baseline, readBytes: 64,
                                        prepareReplies: repeatedMismatch ? [rejected, stale] : [rejected])
    let observed = PagedRead(bytes: page, accumulator: PagedRead.byteSum(baseline))
    let write = try LightingWrite(.init(brightness: 3), observed: observed, expectedPageSHA256: SHA256.hash(data: page).hex)
    let unexpectedRecovery: @Sendable () async throws -> Void = {
        Issue.record("A prepare mismatch precedes erase and must not start recovery")
    }
    if repeatedMismatch {
        await #expect(throws: QKError.self) {
            try await write.apply(via: channel, send: channel.sendMacroReport, waitForIdle: unexpectedRecovery)
        }
        #expect(await channel.featureCommands == [0x18, 0x18])
        #expect(await channel.snapshot == baseline)
        #expect(await channel.writtenPages.isEmpty)
    } else {
        let result = try await write.apply(via: channel, send: channel.sendMacroReport, waitForIdle: unexpectedRecovery)
        #expect(result.profile.brightnessCode == 3)
        #expect(await channel.featureCommands == [0x18, 0x18, 0x13, 0x02])
        #expect(await channel.writtenPages.count == 1)
    }
}

@Test(arguments: [false, true])
func liveLightingVerifiesTheNewPageOrRecoversAfterErase(failAfterErase: Bool) async throws {
    var page = Data(repeating: 0x36, count: 64)
    page[0] = 1
    page[8] = 1
    page[9] = 5
    page[10] = 1
    page.replaceSubrange(14..<16, with: [0xaa, 0x55])
    let tail = Data(repeating: 0xff, count: 64)
    let baseline = page + tail
    let digest = SHA256.hash(data: page).hex
    let observed = PagedRead(bytes: page, accumulator: PagedRead.byteSum(baseline))
    let channel = MemorySettingsChannel(baseline, failAfterErase: failAfterErase, readBytes: 64)

    let write = try LightingWrite(.init(mode: 4, rgb: "17436A", colorful: false, brightness: 1),
                                  observed: observed, expectedPageSHA256: digest)
    if failAfterErase {
        await #expect(throws: QKError.self) {
            try await write.apply(via: channel, send: channel.sendMacroReport, waitForIdle: {})
        }
        #expect(await channel.writtenPages == [page])
        #expect(await channel.snapshot == baseline)
    } else {
        let result = try await write.apply(via: channel, send: channel.sendMacroReport, waitForIdle: {})
        var expected = page
        expected.replaceSubrange(0..<4, with: [4, 0x17, 0x43, 0x6a])
        expected[8] = 0
        expected[9] = 1
        #expect(await channel.writtenPages == [expected])
        #expect(await channel.snapshot == expected + tail)
        #expect(result.profile.modeCode == 4 && result.profile.brightnessCode == 1)
        #expect(result.pageSHA256 == SHA256.hash(data: expected).hex)

        let edits: [LightingEdit] = [.init(mode: 1), .init(rgb: "363636"), .init(colorful: true), .init(brightness: 5)]
        var current = result
        for edit in edits {
            let refreshed = try await PagedRead.fetch(.lightingProfile, via: channel)
            let revert = try LightingWrite(edit, observed: refreshed, expectedPageSHA256: current.pageSHA256)
            current = try await revert.apply(via: channel, send: channel.sendMacroReport, waitForIdle: {})
        }
        #expect(current.pageSHA256 == digest)
        #expect(await channel.snapshot == baseline)
        #expect(await channel.writtenPages.count == 1 + edits.count)
    }
}

@Test(arguments: [false, true])
func liveLightingRecoversCancellationButLeavesUnknownReadbackUntouched(cancel: Bool) async throws {
    var page = Data(count: 64)
    page[0] = 2
    page[9] = 5
    page[10] = 1
    page.replaceSubrange(14..<16, with: [0xaa, 0x55])
    let tail = Data(repeating: 0xff, count: 64)
    let channel = MemorySettingsChannel(page + tail, readBytes: 64)
    let observed = try await PagedRead.fetch(.lightingProfile, via: channel)
    let write = try LightingWrite(.init(speed: 3), observed: observed, expectedPageSHA256: SHA256.hash(data: page).hex)
    var target = page
    target[10] = 3

    let operation = Task {
        try await write.apply(via: channel, send: { bytes, id in
            try await channel.sendMacroReport(bytes, id: id)
            if id == 0 && bytes[10] == 3 {
                if cancel {
                    withUnsafeCurrentTask { $0?.cancel() }
                } else {
                    // A different page with the same checksum must not be overwritten by recovery.
                    await channel.swapStoredBytes(9, 10)
                }
            }
        }, waitForIdle: { try Task.checkCancellation() })
    }
    await #expect(throws: QKError.self) { try await operation.value }
    if cancel {
        #expect(await channel.snapshot == page + tail)
        #expect(await channel.writtenPages == [target, page])
    } else {
        var unexpected = target
        unexpected[9] = 3
        unexpected[10] = 5
        #expect(await channel.snapshot == unexpected + tail)
        #expect(await channel.writtenPages == [target])
    }
}

@Test func liveLightingRejectsStaleOrUnrestorableInputAndSkipsUnchangedWrites() async throws {
    var page = Data(count: 64)
    page[0] = 4
    page[9] = 5
    page.replaceSubrange(14..<16, with: [0xaa, 0x55])
    let baseline = page + Data(repeating: 0xff, count: 64)
    let digest = SHA256.hash(data: page).hex
    let observed = PagedRead(bytes: page, accumulator: PagedRead.byteSum(baseline))
    #expect(throws: QKError.self) {
        try LightingWrite(.init(brightness: 1), observed: observed, expectedPageSHA256: "stale")
    }
    #expect(throws: QKError.self) {
        try LightingWrite(.init(brightness: 1),
                          observed: .init(bytes: page, accumulator: observed.accumulator - 1), expectedPageSHA256: digest)
    }
    for offset in [0, 14] {
        var invalid = page
        invalid[offset] = 0xff
        let live = PagedRead(bytes: invalid, accumulator: PagedRead.byteSum(invalid) + 64 * 255)
        #expect(throws: QKError.self) {
            try LightingWrite(.init(mode: 1), observed: live, expectedPageSHA256: SHA256.hash(data: invalid).hex)
        }
    }
    let channel = MemorySettingsChannel(baseline, readBytes: 64)
    let noop = try LightingWrite(.init(brightness: 5), observed: observed, expectedPageSHA256: digest)
    let result = try await noop.apply(via: channel, send: channel.sendMacroReport, waitForIdle: {})
    #expect(result.pageSHA256 == digest)
    #expect(await channel.writtenPages.isEmpty)
    #expect(await channel.snapshot == baseline)
}

private func clockSettingsPage() -> Data {
    var page = Data(count: 64)
    page[6] = 2
    page[8] = 3
    page[12] = 1
    page.replaceSubrange(62..<64, with: [0xaa, 0x55])
    return page
}

@Test(arguments: [ScreenClockIntent.syncOnly, .syncAndApply(hours: 24, dateOrder: "month/day"),
                  .syncAndApply(hours: 12, dateOrder: "month/day"), .syncAndApply(hours: 24, dateOrder: "day/month"),
                  .syncAndApply(hours: 12, dateOrder: "day/month")])
func nativeClockReadbackWritesOnlyChangedFormatsAfterClockSync(intent: ScreenClockIntent) async throws {
    let folder = try recoveryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    var page = clockSettingsPage()
    let prefetch = Data(repeating: 0xff, count: 64)
    let original = page + prefetch
    let baseline = PagedRead(bytes: page, accumulator: PagedRead.byteSum(original))
    let channel = MemorySettingsChannel(original, selector: .generalSettings, readBytes: 64)
    let clock = try ClockSyncDraft.prepare(localDateTime: "2028-02-29T23:58:59")
    let formats = DisplayFormats(timeCode: 0, dateCode: 0)
    let write = try ScreenClockWrite(clock: clock, intent: intent, expectedFormats: formats, observed: baseline)
    if case .syncAndApply(let hours, let order) = intent {
        page[9] = hours == 12 ? 1 : 0
        page[10] = order == "day/month" ? 1 : 0
    }
    let changed = page != baseline.bytes
    if changed {
        let unknown = PagedRead(bytes: baseline.bytes, accumulator: baseline.accumulator - 1)
        #expect(throws: QKError.self) {
            try ScreenClockWrite(clock: clock, intent: intent, expectedFormats: formats, observed: unknown)
        }
    }

    let destination = changed ? folder : folder.appendingPathComponent("missing")
    let receipt = try await write.apply(via: channel, device: recoveryUSB(), recoveryDirectory: destination,
                                        send: channel.sendMacroReport, waitForIdle: {})
    #expect(await channel.clockPages == [clock.reports[2].bytes])
    #expect(await channel.featureCommands == (changed ? [0x18, 0x28, 0x02, 0x18, 0x17, 0x02] : [0x18, 0x28, 0x02]))
    #expect(await channel.snapshot == page + prefetch)
    #expect(await channel.writtenPages == (changed ? [page] : []))
    #expect(receipt.localDateTime == "2028-02-29T23:58:59")
    #expect(receipt.verifiedSettings.bytes == page)
    #expect(receipt.displayFormats == DisplayFormats(timeCode: page[9], dateCode: page[10]))
    #expect(try WriteRecoveryRecord.pending(in: folder).isEmpty)
}

@Test(arguments: [false, true])
func clockFormatFailureRestoresErasureButLeavesConcurrentChangesAlone(failAfterErase: Bool) async throws {
    let folder = try recoveryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let page = clockSettingsPage()
    let original = page + Data(repeating: 0xff, count: 64)
    let channel = MemorySettingsChannel(original, selector: .generalSettings, failAfterErase: failAfterErase, readBytes: 64)
    let observed = try await PagedRead.fetch(.generalSettings, via: channel)
    let write = try ScreenClockWrite(clock: .prepare(), intent: .syncAndApply(hours: 12, dateOrder: "month/day"),
                                     expectedFormats: .init(timeCode: 0, dateCode: 0), observed: observed)
    await #expect(throws: QKError.self) {
        try await write.apply(via: channel, device: recoveryUSB(), recoveryDirectory: folder, send: { bytes, id in
            try await channel.sendMacroReport(bytes, id: id)
            if !failAfterErase, id == 0 { await channel.swapStoredBytes(6, 8) }
        }, waitForIdle: {})
    }
    #expect(await channel.clockPages.count == 1)
    if failAfterErase {
        #expect(await channel.writtenPages == [page])
        #expect(await channel.snapshot == original)
    } else {
        var concurrent = original
        concurrent.swapAt(6, 8)
        #expect(await channel.featureCommands == [0x18, 0x28, 0x02])
        #expect(await channel.snapshot == concurrent)
    }
    #expect(try WriteRecoveryRecord.pending(in: folder).isEmpty)
}

@Test func transientExclusiveAccessRetriesOnlyOpeningTheInterface() async throws {
    var attempts = 0
    let session = try await HIDTransport.openWhenAvailable {
        attempts += 1
        if attempts == 1 { throw ConfigurationInterfaceBusy() }
        return "open"
    }
    #expect(session == "open" && attempts == 2)
    var failures = 0
    do {
        try await HIDTransport.openWhenAvailable {
            failures += 1
            throw QKError("disconnected")
        }
        Issue.record("Unexpected open")
    } catch is QKError {}
    #expect(failures == 1)
}
