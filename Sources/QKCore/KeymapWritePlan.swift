import CryptoKit
import Foundation

package struct KeymapWritePlan: Encodable {
    static let pageBytes = 64
    static let sectorBytes = 1024
    private static let writePages = ReadSelector.keymapStorage(.zero).pages
    static let writableBytes = writePages * pageBytes

    let edit: KeymapEditDraft
    let flashAddress: UInt32
    let affectedSectorBytes: Int
    let capturedWritableBytes: Int
    let capturedBytesChangedByEraseOutsideWriteRange: Int
    let uncapturedBytesInAffectedSector: Int
    let expectedReadbackSHA256: String
    let reports: [FF13WriteReport]

    private let bank: KeymapBank
    private let original: Data
    private let expectedReadback: Data

    private enum CodingKeys: String, CodingKey {
        case edit, flashAddress, affectedSectorBytes, capturedWritableBytes, capturedBytesChangedByEraseOutsideWriteRange
        case uncapturedBytesInAffectedSector, expectedReadbackSHA256, reports
    }

    package static func prepare(from backup: Data, layer: UInt8, index: UInt8, code: UInt8) throws -> Self {
        let snapshot = try ConfigurationBackup.validated(backup)
        let edit = try KeymapEditDraft.prepare(from: snapshot, layer: layer, index: index, code: code)
        guard snapshot.formatVersion == 3, let bank = KeymapBank(rawValue: layer),
              let region = snapshot.regions.first(where: { $0.name == "keymap\(layer)" }),
              region.byteCount == writableBytes + pageBytes else {
            throw QKError("键位写入草稿需要使用 backup read --prefetch 生成的版本 3 备份")
        }

        var expected = region.bytes
        var frames: [FF13WriteReport] = []
        let changes = edit.logicalBank != nil
        if let logical = edit.logicalBank {
            let payload = Self.payload(original: region.bytes, logical: logical)
            frames = makeReports(for: payload, bank: bank)
            expected = readback(after: payload)
        }
        return Self(edit: edit, flashAddress: region.flashAddress, affectedSectorBytes: changes ? sectorBytes : 0,
                    capturedWritableBytes: writableBytes,
                    capturedBytesChangedByEraseOutsideWriteRange: changes ? region.bytes.suffix(pageBytes).filter { $0 != 0xff }.count : 0,
                    uncapturedBytesInAffectedSector: changes ? sectorBytes - region.byteCount : 0,
                    expectedReadbackSHA256: SHA256.hash(data: expected).hex, reports: frames, bank: bank,
                    original: region.bytes, expectedReadback: expected)
    }

    static func payload(original: Data, logical: Data) -> Data {
        var bytes = Data(original.prefix(writableBytes))
        bytes.replaceSubrange(0..<logical.count, with: logical)
        return bytes
    }

    static func readback(after payload: Data) -> Data { FF13WriteReport.readbackAfterEraseAndWrite(payload) }

    static func makeReports(for payload: Data, bank: KeymapBank) -> [FF13WriteReport] {
        FF13WriteReport.pagedWrite(payload, command: 0x11, selection: bank.rawValue)
    }

    // Only the isolated firmware probe supplies a write channel for this plan.
    func applyAndRead(via channel: some ReadChannel, send: (Data, Int) async throws -> Void,
                      waitForIdle: () async throws -> Void) async throws -> Data {
        try await waitForIdle()
        let before = try await observe(via: channel, waitForIdle: waitForIdle)
        guard before == original else { throw QKError("当前第 \(bank.rawValue) 层与键位草稿的备份不一致") }
        guard !reports.isEmpty else { return before }
        return try await transfer(reports, expected: expectedReadback, via: channel, send: send, waitForIdle: waitForIdle)
    }

    // Restore after a full edit or an interruption between complete pages.
    func restoreWritablePages(via channel: some ReadChannel, send: (Data, Int) async throws -> Void,
                              waitForIdle: () async throws -> Void) async throws -> Data {
        try await waitForIdle()
        let before = try await observe(via: channel, waitForIdle: waitForIdle)
        let payload = Data(original.prefix(Self.writableBytes))
        let restored = Self.readback(after: payload)
        if before == original || before == restored { return before }
        guard !reports.isEmpty, Self.matchesProgrammedPrefix(before, of: expectedReadback) ||
                Self.matchesProgrammedPrefix(before, of: restored) else {
            throw QKError("当前第 \(bank.rawValue) 层与草稿及可核对的中断状态不一致")
        }
        return try await transfer(Self.makeReports(for: payload, bank: bank), expected: restored, via: channel,
                                  send: send, waitForIdle: waitForIdle)
    }

    static func matchesProgrammedPrefix(_ observed: Data, of written: Data) -> Bool {
        // The first data frame erases the sector. Subsequent frames program sequential 64-byte pages.
        FF13WriteReport.matchesErasedPagePrefix(observed, of: written, writableBytes: writableBytes)
    }

    private func observe(via channel: some ReadChannel, waitForIdle: () async throws -> Void) async throws -> Data {
        let read = try await PagedRead.fetch(.keymapStorage(bank), via: channel, includePrefetchedPage: true)
        try await waitForIdle()
        return read.bytes
    }

    private func transfer(_ frames: [FF13WriteReport], expected: Data, via channel: some ReadChannel,
                          send: (Data, Int) async throws -> Void, waitForIdle: () async throws -> Void) async throws -> Data {
        for frame in frames { try await frame.exchange(send: send, get: channel.get) }
        let after = try await observe(via: channel, waitForIdle: waitForIdle)
        guard after == expected else { throw QKError("第 \(bank.rawValue) 层的 640 字节读回与键位草稿不一致") }
        return after
    }
}
