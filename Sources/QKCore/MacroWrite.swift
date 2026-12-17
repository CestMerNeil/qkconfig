import CryptoKit
import Foundation

package struct MacroWritePlan: Encodable {
    private static let pageSize = MacroBankFormat.pageBytes
    private static let sectorSize = 1024
    private static let bankSize = MacroBankFormat.bankBytes

    let originalBank: Data
    let writePayload: Data
    let originalSHA256: String
    let expectedSHA256: String
    let writePages: Int
    let affectedSectors: Int
    let changed: Bool
    let editedSlots: [UInt8]?

    package static func prepare(layout: Data, backup: Data) throws -> Self {
        let snapshot = try ConfigurationBackup.validated(backup)
        guard let bank = snapshot.regions.first(where: { $0.name == "macros" }) else {
            throw QKError("配置备份缺少宏区")
        }
        let entries = try OfficialLayout.inspect(layout).macros
        return try make(payload: encode(entries), over: bank)
    }

    package static func prepareEdits(layout: Data, backup: Data) throws -> Self {
        let snapshot = try ConfigurationBackup.validated(backup)
        guard let bank = snapshot.regions.first(where: { $0.name == "macros" }) else {
            throw QKError("配置备份缺少宏区")
        }
        return try edit(OfficialLayout.inspect(layout).macros, in: bank)
    }

    static func edit(_ entries: [OfficialLayoutMacro], in bank: BackedUpRegion) throws -> Self {
        try editRecords(entries.map { (slot: $0.id, records: try encodeRecords(for: $0)) }, in: bank)
    }

    static func editRecords(_ entries: [(slot: UInt8, records: [Data])], in bank: BackedUpRegion) throws -> Self {
        var blocks = try MacroBankFormat.storedBlocks(in: bank.bytes)
        var editedSlots: [UInt8] = []
        for (slot, records) in entries {
            let old = blocks[slot]
            let replacement = try records.isEmpty ? nil : block(for: records, withHeaderFrom: old)
            if old != replacement {
                blocks[slot] = replacement
                editedSlots.append(slot)
            }
        }
        let payload = try editedSlots.isEmpty ? Data() : pack(blocks)
        return try make(payload: payload, over: bank, editedSlots: editedSlots.sorted())
    }

    // Build a complete replacement for the macro directory from the supplied layout.
    static func encode(_ entries: [OfficialLayoutMacro]) throws -> Data {
        var blocks: [UInt8: Data] = [:]
        for macro in entries where !macro.records.isEmpty {
            blocks[macro.id] = try block(for: encodeRecords(for: macro))
        }
        return try pack(blocks)
    }

    private static func make(payload: Data, over bank: BackedUpRegion, editedSlots: [UInt8]? = nil) throws -> Self {
        let expected = try payload.isEmpty ? bank.bytes : expectedBank(afterWriting: payload, over: bank.bytes)
        return Self(originalBank: bank.bytes, writePayload: payload, originalSHA256: bank.sha256,
                    expectedSHA256: SHA256.hash(data: expected).hex, writePages: payload.count / pageSize,
                    affectedSectors: (payload.count + sectorSize - 1) / sectorSize, changed: expected != bank.bytes,
                    editedSlots: editedSlots)
    }

    private static func encodeRecords(for macro: OfficialLayoutMacro) throws -> [Data] {
        switch MacroRecordEncoding.encode(macro.records) {
        case .records(let values): return values
        case .unsupported(let index): throw QKError("宏槽 \(macro.id) 第 \(index) 条记录尚无可用编码")
        }
    }

    private static func block(for records: [Data], withHeaderFrom old: Data? = nil) throws -> Data {
        let headerLength = MacroBankFormat.headerBytes
        guard records.count <= (bankSize - MacroBankFormat.directoryBytes - headerLength) / 4 else {
            throw QKError("宏记录超出 3072 字节宏区")
        }
        guard records.allSatisfy({ $0.count == 4 }) else { throw QKError("宏记录须为 4 字节") }
        var bytes = old.map { Data($0.prefix(headerLength)) } ?? Data(count: headerLength)
        bytes[0] = UInt8(truncatingIfNeeded: records.count)
        bytes[1] = UInt8(records.count >> 8)
        for record in records { bytes.append(record) }
        return bytes
    }

    private static func pack(_ blocks: [UInt8: Data]) throws -> Data {
        var bytes = Data(count: MacroBankFormat.directoryBytes)
        for (slot, data) in blocks.sorted(by: { $0.key < $1.key }) {
            let offset = bytes.count
            guard (1...MacroBankFormat.directoryEntries).contains(Int(slot)), offset + data.count <= bankSize else {
                throw QKError("宏目录或记录超出可恢复的宏区")
            }
            let entry = (Int(slot) - 1) * 4
            bytes[entry] = UInt8(truncatingIfNeeded: offset)
            bytes[entry + 1] = UInt8(offset >> 8)
            bytes.append(data)
        }
        // The Mac client rounds up to a page and then adds one page containing the final marker.
        let pages = (bytes.count + pageSize - 1) / pageSize + 1
        let length = pages * pageSize
        guard length <= bankSize else { throw QKError("原厂宏记录及填充超过 48 页宏区") }
        bytes.append(Data(count: length - bytes.count))
        bytes[length - 2] = 0xaa
        bytes[length - 1] = 0x55
        return bytes
    }

    static func expectedBank(afterWriting payload: Data, over bank: Data) throws -> Data {
        guard bank.count == bankSize, !payload.isEmpty, payload.count <= bankSize, payload.count.isMultiple(of: pageSize) else {
            throw QKError("宏区恢复需要完整备份及 1 到 48 个 64 字节页")
        }
        let affectedBytes = (payload.count + sectorSize - 1) / sectorSize * sectorSize
        var expected = Data(bank)
        expected.replaceSubrange(0..<affectedBytes,
                                 with: payload + Data(repeating: 0xff, count: affectedBytes - payload.count))
        return expected
    }
}

protocol MacroWriteChannel: ReadChannel {
    func sendMacroReport(_ bytes: Data, id: Int) async throws
}

struct MacroWriteTransaction {
    static func transfer(_ bytes: Data, via channel: some MacroWriteChannel,
                         beforeFirstData: () -> Void = {}) async throws {
        let payload = Data(bytes)
        let pages = payload.count / 64
        guard (1...ReadSelector.macros.pages).contains(pages), payload.count == pages * 64 else {
            throw QKError("宏写入需要 1 到 48 个 64 字节页")
        }

        try await control(0x19, pages: 0, accumulator: 0, via: channel)
        try await control(0x15, pages: UInt16(pages), accumulator: 0, via: channel)
        try await Task.sleep(for: .milliseconds(10))
        for offset in stride(from: 0, to: payload.count, by: 64) {
            try await Task.sleep(for: .milliseconds(6))
            if offset == 0 { beforeFirstData() }
            try await channel.sendMacroReport(Data(payload[offset..<(offset + 64)]), id: 0)
        }
        try await Task.sleep(for: .milliseconds(10))
        try await control(0x02, pages: 0, accumulator: PagedRead.byteSum(payload), via: channel)
    }

    private static func control(_ command: UInt8, pages: UInt16, accumulator: UInt32,
                                via channel: some MacroWriteChannel) async throws {
        let report = FF13WriteReport.control(command, pages: pages, sum: accumulator)
        try await report.exchange(send: channel.sendMacroReport, get: channel.get)
    }
}
