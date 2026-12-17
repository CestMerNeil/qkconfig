import Foundation

private func macroBank(in backup: ConfigurationBackup) throws -> BackedUpRegion {
    guard let bank = backup.regions.first(where: { $0.name == "macros" }) else { throw QKError("配置备份缺少宏区") }
    return bank
}

package enum DeviceLayoutExport {
    package static func xml(backup data: Data, layoutValue: Int32? = nil) throws -> Data {
        let backup = try ConfigurationBackup.validated(data, onlyFirmware: nil)
        let layers = try KeymapBank.allCases.map { try backup.keymapLayer($0).layer }
        return try xml(layers: layers, macros: exportMacros(macroBank(in: backup).bytes), layoutValue: layoutValue, draft: .init())
    }

    package static func verify(_ exported: Data, against backup: Data) throws {
        let layout = try OfficialLayout.inspect(exported)
        let layoutValue = try layout.layoutValue.map { value in
            guard let number = Int32(value) else { throw QKError("布局值须为有符号 32 位十进制整数") }
            return number
        }
        guard try xml(backup: backup, layoutValue: layoutValue) == exported else {
            throw QKError("布局 XML 与独立备份生成的导出文件不一致")
        }
    }

    package static func xml(configuration: WiredConfiguration, layoutValue: Int32? = nil,
                            draft: KeymapDraft = .init(), includingMacros: Bool = true) throws -> Data {
        let macros = includingMacros ? try exportMacros(configuration.macroBankData) : []
        return try xml(layers: configuration.layers, macros: macros,
                layoutValue: layoutValue, draft: draft)
    }

    static func xml(layers: [KeymapLayer], macros: [OfficialLayoutMacro], layoutValue: Int32?,
                    draft: KeymapDraft) throws -> Data {
        let keys = layers.flatMap { layer in
            zip(layer.positions, layer.keys).map { position, key in
                let address = KeymapDraft.Address(layer: layer.selector, index: key.index)
                let code = draft.changes[address] ?? key.layerCode
                return OfficialLayoutKey(keyValue: UInt32(position.base), layer: layer.selector,
                    layoutKeyValue: Int32(code), layoutKeyDescription: code == key.layerCode ? key.action.name : KeyAction(code).name)
            }
        }
        return try OfficialLayout(layoutValue: layoutValue.map(String.init), keys: keys, macros: macros).xmlData()
    }

    private static func exportMacros(_ bank: Data) throws -> [OfficialLayoutMacro] {
        let blocks = try MacroBankFormat.storedBlocks(in: bank)
        return try (UInt8(1)...UInt8(MacroBankFormat.assignableSlots)).map { slot in
            guard let block = blocks[slot] else { return OfficialLayoutMacro(id: slot, records: []) }
            let bytes = Array(block.dropFirst(MacroBankFormat.headerBytes))
            let records = try stride(from: 0, to: bytes.count, by: 4).map { offset in
                let record = MacroRecord(bytes[offset..<(offset + 4)])
                guard let exported = xmlRecord(record) else {
                    throw QKError("宏槽 \(slot) 第 \(offset / 4 + 1) 条记录无法写入 QK Layout XML")
                }
                return exported
            }
            // This also checks exact action flags and the stock encoder's automatic waits.
            guard case .records(let decoded) = MacroRecordEncoding.encode(records),
                  decoded.reduce(into: Data(), { $0.append($1) }) == Data(bytes) else {
                throw QKError("宏槽 \(slot) 无法经 QK Layout XML 逐字节重建")
            }
            return OfficialLayoutMacro(id: slot, records: records)
        }
    }

    private static func xmlRecord(_ record: MacroRecord) -> OfficialLayoutMacro.Record? {
        switch record.action {
        case .delay(let ticks):
            guard ticks <= UInt16.max else { return nil }
            return .init(description: String(ticks), type: 1, value: Int32(ticks))
        case .key(let code, let pressed):
            return .init(description: KeyAction(code).name, type: pressed ? 2 : 3, value: Int32(code))
        case .mouseButton(let mask, let pressed):
            guard let ordinal = MacroRecordEncoding.buttonMasks.first(where: { $0.value == mask })?.key else { return nil }
            return .init(description: ["Left", "Middle", "Right"][Int(ordinal) - 1], type: pressed ? 4 : 5, value: ordinal)
        case .mouseWheel, .unknown:
            return nil
        }
    }
}

package struct LayoutRestoreDraft: Encodable {
    struct Layer: Encodable {
        struct Change: Encodable {
            let keyValue: UInt32
            let firmwareIndex: Int
            let previousCode: UInt8
            let proposedCode: UInt8
        }

        let layer: UInt8
        let originalMarker: UInt8
        let activatedFactoryLayer: Bool
        let preservedPlaceholderPositions: Int
        let preservedMissingPositions: Int
        let unmappedXMLRows: Int
        let changes: [Change]
        let logicalBank: Data?
    }

    let layoutValue: String?
    let layers: [Layer]
    let macroPlan: MacroWritePlan?

    package static func prepare(layout data: Data, backup backupData: Data) throws -> Self {
        try prepare(layout: data, backup: ConfigurationBackup.validated(backupData, onlyFirmware: nil))
    }

    static func prepare(layout data: Data, backup: ConfigurationBackup, preservingPlaceholders: Bool = true) throws -> Self {
        let layout = try OfficialLayout.inspect(data)
        let imported = Dictionary(grouping: layout.keys, by: \.layer)
        let layers = try KeymapBank.allCases.map { bank in
            try proposeLayer(bank, rows: imported[bank.rawValue, default: []], in: backup,
                             preservingPlaceholders: preservingPlaceholders)
        }
        try validateMacros(layout.macros)
        let plan = try layout.macros.isEmpty ? nil : MacroWritePlan.edit(layout.macros, in: macroBank(in: backup))
        return Self(layoutValue: layout.layoutValue, layers: layers, macroPlan: plan)
    }

    private static func validateMacros(_ macros: [OfficialLayoutMacro]) throws {
        for macro in macros {
            for (index, record) in macro.records.enumerated() {
                let valid = switch record.type {
                case 1: UInt16(exactly: record.value) != nil
                case 2, 3: UInt8(exactly: record.value) != nil
                case 4, 5: MacroRecordEncoding.buttonMasks[record.value] != nil
                default: false
                }
                guard valid else { throw QKError("宏槽 \(macro.id) 第 \(index + 1) 条记录的类型或数值超出范围") }
            }
        }
    }

    private static func proposeLayer(_ bank: KeymapBank, rows: [OfficialLayoutKey], in backup: ConfigurationBackup,
                                     preservingPlaceholders: Bool) throws -> Layer {
        let (bytes, current) = try backup.keymapLayer(bank)
        let byPosition = Dictionary(uniqueKeysWithValues: rows.map { ($0.keyValue, $0) })
        var missing = 0
        var placeholders = 0
        var changes: [Layer.Change] = []
        for (position, key) in zip(current.positions, current.keys) {
            let id = UInt32(position.base)
            guard let row = byPosition[id] else {
                missing += 1
                continue
            }
            if preservingPlaceholders && row.layoutKeyValue == 256 {
                placeholders += 1
                continue
            }
            let code = try row.deviceCode()
            if code != key.layerCode {
                changes.append(.init(keyValue: id, firmwareIndex: key.index, previousCode: key.layerCode, proposedCode: code))
            }
        }
        let replacements = Dictionary(uniqueKeysWithValues: changes.map { ($0.firmwareIndex, $0.proposedCode) })
        let edited = current.applyingChanges(replacements, to: bytes)
        return Layer(layer: bank.rawValue, originalMarker: current.validityMarker,
            activatedFactoryLayer: edited != nil && !current.storedBankSelected, preservedPlaceholderPositions: placeholders,
            preservedMissingPositions: missing, unmappedXMLRows: rows.count - (current.keys.count - missing),
            changes: changes, logicalBank: edited)
    }
}
