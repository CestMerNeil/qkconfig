import Foundation

package struct OfficialMacroComparison: Encodable {
    enum Result: String, Encodable {
        case matching, different, absentFromLayout, unsupportedLayoutRecord, unrecognizedDeviceSlot
    }

    let slot: Int
    let result: Result
    let layoutRecordCount: Int?
    let expectedDeviceRecordCount: Int?
    let deviceRecordCount: Int?
    let firstDifferentDeviceRecord: Int?
    let unsupportedLayoutRecord: Int?

    package static func compare(_ layoutData: Data, with backupData: Data) throws -> [OfficialMacroComparison] {
        let layout = try OfficialLayout.inspect(layoutData)
        let backup = try ConfigurationBackup.validated(backupData, onlyFirmware: nil)
        guard let bank = backup.regions.first(where: { $0.name == "macros" }) else {
            throw QKError("配置备份缺少宏区")
        }
        let macros = Dictionary(uniqueKeysWithValues: layout.macros.map { (Int($0.id), $0.records) })
        return try MacroSummary(bank.bytes, includeRecords: true).slots.map { saved in
            compareSlot(layout: macros[saved.slot], saved: saved)
        }
    }

    static func compareSlot(layout: [OfficialLayoutMacro.Record]?, saved: MacroSlot) -> OfficialMacroComparison {
        let actual = saved.records?.map(\.hex) ?? []
        let result: Result
        var expectedCount: Int?
        var firstDifference: Int?
        var unsupportedRecord: Int?
        switch (layout, saved.state) {
        case (nil, _):
            result = .absentFromLayout
        case (_, .unrecognized):
            result = .unrecognizedDeviceSlot
        case (let records?, _):
            switch MacroRecordEncoding.encode(records) {
            case .unsupported(let index):
                result = .unsupportedLayoutRecord
                unsupportedRecord = index
            case .records(let encoded):
                let expected = encoded.map(\.hex)
                expectedCount = expected.count
                let shared = min(expected.count, actual.count)
                if let index = (0..<shared).first(where: { expected[$0] != actual[$0] }) {
                    firstDifference = index + 1
                } else if expected.count != actual.count {
                    firstDifference = shared + 1
                }
                result = firstDifference == nil ? .matching : .different
            }
        }
        return OfficialMacroComparison(slot: saved.slot, result: result, layoutRecordCount: layout?.count,
            expectedDeviceRecordCount: expectedCount, deviceRecordCount: saved.state == .empty ? 0 : saved.recordCount,
            firstDifferentDeviceRecord: firstDifference, unsupportedLayoutRecord: unsupportedRecord)
    }
}

enum MacroRecordEncoding {
    enum Result {
        case records([Data])
        case unsupported(Int)
    }

    // The original Mac client reads an unsigned byte for keys and a low word for delays.
    // Its button ordinals 1, 2, 3 encode the firmware masks 1, 4, 2.
    static let buttonMasks: [Int32: UInt8] = [1: 1, 2: 4, 3: 2]
    static let defaultDelay = delay(10)

    static func delay(_ milliseconds: UInt16) -> Data {
        Data([UInt8(truncatingIfNeeded: milliseconds), UInt8(milliseconds >> 8), 0, 0x50])
    }

    static func key(_ code: UInt8, pressed: Bool) -> Data {
        Data([0, 0, code, pressed ? 0xb0 : 0x30])
    }

    static func event(type: Int32, value: Int32) -> Data? {
        switch type {
        case 1:
            return delay(UInt16(truncatingIfNeeded: value))
        case 2, 3:
            return key(UInt8(truncatingIfNeeded: value), pressed: type == 2)
        case 4, 5:
            guard let mask = buttonMasks[value] else { return nil }
            return Data([0, 0, mask, type == 4 ? 0x90 : 0x10])
        default:
            return nil
        }
    }

    static func encode(_ records: [OfficialLayoutMacro.Record]) -> Result {
        var output: [Data] = []
        var previousWasAction = false
        for (index, record) in records.enumerated() {
            guard let encoded = event(type: record.type, value: record.value) else { return .unsupported(index + 1) }
            let isAction = record.type != 1
            if previousWasAction && isAction { output.append(defaultDelay) }
            output.append(encoded)
            previousWasAction = isAction
        }
        return .records(output)
    }
}
