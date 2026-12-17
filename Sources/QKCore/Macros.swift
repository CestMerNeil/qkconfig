import CryptoKit
import Foundation

package struct MacroRecord: Encodable, Equatable {
    package enum Action: Encodable, Equatable {
        case key(code: UInt8, pressed: Bool)
        case mouseButton(mask: UInt8, pressed: Bool)
        case mouseWheel(delta: Int8)
        case delay(ticks: UInt32)
        case unknown(tag: UInt8)
    }

    let hex: String
    package let action: Action
    let key: KeyAction?
    package var keyName: String? { key?.name }

    init(_ bytes: ArraySlice<UInt8>) {
        let start = bytes.startIndex
        let tag = bytes[start + 3]
        let value = bytes[start + 2]
        let pressed = (tag & 0x80) != 0
        hex = Data(bytes).hex
        var decodedKey: KeyAction?
        switch tag & 0x70 {
        case 0x10: action = .mouseButton(mask: value, pressed: pressed)
        case 0x20: action = .mouseWheel(delta: Int8(bitPattern: value))
        case 0x30:
            action = .key(code: value, pressed: pressed)
            let candidate = KeyAction(value)
            switch candidate.kind {
            case .keyboard, .modifier, .consumer: decodedKey = candidate
            default: break
            }
        case 0x50:
            let ticks = UInt32(bytes[start]) | (UInt32(bytes[start + 1]) << 8) |
                (UInt32(value) << 16) | (UInt32(tag & 0x0f) << 24)
            action = .delay(ticks: ticks)
        default: action = .unknown(tag: tag)
        }
        key = decodedKey
    }
}

package struct MacroSlot: Encodable, Equatable {
    package enum State: String, Encodable {
        case empty, hasRecords, unrecognized
    }

    package let slot: Int
    package let state: State
    package let recordCount: Int?
    package let records: [MacroRecord]?

    init(slot: Int, state: State, recordCount: Int?, records: [MacroRecord]? = nil) {
        self.slot = slot
        self.state = state
        self.recordCount = recordCount
        self.records = records
    }
}

enum MacroBankFormat {
    static let assignableSlots = 16
    static let directoryEntries = 100
    static let directoryBytes = directoryEntries * 4
    static let headerBytes = 8
    static let pageBytes = 64
    static let bankBytes = ReadSelector.macros.pages * pageBytes

    static func offset(of slot: Int, in bytes: [UInt8]) -> Int {
        let entry = (slot - 1) * 4
        return Int(bytes[entry]) | Int(bytes[entry + 1]) << 8 |
            Int(bytes[entry + 2]) << 16 | Int(bytes[entry + 3]) << 24
    }

    static func recordCount(at offset: Int, in bytes: [UInt8]) -> Int? {
        guard offset >= directoryBytes, offset <= bytes.count - headerBytes, offset.isMultiple(of: 4) else { return nil }
        let count = Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        guard count > 0, count <= (bytes.count - offset - headerBytes) / 4 else { return nil }
        return count
    }

    static func storedBlocks(in data: Data) throws -> [UInt8: Data] {
        guard data.count == bankBytes else { throw QKError("宏区应为 3072 字节") }
        let bytes = Array(data)
        var blocks: [UInt8: Data] = [:]
        var occupied: [Range<Int>] = []
        for slot in 1...directoryEntries {
            let start = offset(of: slot, in: bytes)
            if start == 0 { continue }
            guard let count = recordCount(at: start, in: bytes) else { throw QKError("宏目录第 \(slot) 项无法定位") }
            let range = start..<(start + headerBytes + count * 4)
            guard !occupied.contains(where: { $0.overlaps(range) }) else {
                throw QKError("宏目录第 \(slot) 项与其他数据块重叠")
            }
            occupied.append(range)
            blocks[UInt8(slot)] = Data(bytes[range])
        }
        return blocks
    }
}

package struct MacroSummary: Encodable {
    let bankByteCount: Int
    let sha256: String
    package let slots: [MacroSlot]

    init(_ data: Data, includeRecords: Bool = false) throws {
        guard data.count == MacroBankFormat.bankBytes else { throw QKError("宏区应为 3072 字节") }
        let bytes = Array(data)
        bankByteCount = bytes.count
        sha256 = SHA256.hash(data: data).hex
        slots = (1...MacroBankFormat.assignableSlots).map { slot in
            let offset = MacroBankFormat.offset(of: slot, in: bytes)
            if offset == 0 { return MacroSlot(slot: slot, state: .empty, recordCount: nil) }
            guard let count = MacroBankFormat.recordCount(at: offset, in: bytes) else {
                return MacroSlot(slot: slot, state: .unrecognized, recordCount: nil)
            }
            let recordsOffset = offset + MacroBankFormat.headerBytes
            let records = includeRecords ? (0..<count).map { index in
                let start = recordsOffset + index * 4
                return MacroRecord(bytes[start..<(start + 4)])
            } : nil
            return MacroSlot(slot: slot, state: .hasRecords, recordCount: count, records: records)
        }
    }
}
