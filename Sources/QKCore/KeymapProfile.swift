import Foundation

package struct KeymapDraft: Equatable {
    struct Address: Hashable {
        let layer: UInt8
        let index: Int
    }

    private(set) var changes: [Address: UInt8] = [:]
    private var history: [[Address: UInt8]] = []

    package init() {}

    package static func == (lhs: Self, rhs: Self) -> Bool { lhs.changes == rhs.changes }

    package var count: Int { changes.count }
    package var canUndo: Bool { !history.isEmpty }

    package func code(for key: PhysicalKeyLayout.Key, assignment: PhysicalKeyLayout.Assignment) -> UInt8 {
        changes[Address(layer: assignment.layer, index: key.index)] ?? assignment.code
    }

    package mutating func assign(_ code: UInt8, to key: PhysicalKeyLayout.Key, assignment: PhysicalKeyLayout.Assignment) {
        guard code != self.code(for: key, assignment: assignment) else { return }
        history.append(changes)
        changes[Address(layer: assignment.layer, index: key.index)] = code == assignment.code ? nil : code
    }

    package mutating func undo() {
        if let previous = history.popLast() { changes = previous }
    }

    package mutating func reset() {
        guard !changes.isEmpty else { return }
        history.append(changes)
        changes.removeAll()
    }
}

package struct KeymapProfile {
    private let firmware: StockWiredFirmware
    private let layers: [KeymapLayer]
    private let document: OfficialLayout
    package let layoutValue: Int32?

    package init(xml data: Data, overlaying configuration: WiredConfiguration? = nil) throws {
        let document = try OfficialLayout.inspect(data)
        let value = document.layoutValue.flatMap { Int32($0) }
        guard document.layoutValue == nil || value.map({ $0 & ~0x0e == 0 }) == true else {
            throw QKError("布局值须为 0、ISO 回车、分裂退格和分裂左 Shift 的有效组合")
        }

        let byLayer = Dictionary(grouping: document.keys, by: \.layer)
        let positionCodes = Set(byLayer[0, default: []].map(\.keyValue))
        let preferred: [StockWiredFirmware] = (value ?? 0) & 2 == 0 ? [.ansi116, .iso125] : [.iso125, .ansi116]
        let targetFirmware = configuration.flatMap { StockWiredFirmware(rawValue: $0.device.bcdDevice) }
        guard let firmware = targetFirmware ?? preferred.first(where: {
            Set(KeymapPosition.positions(for: $0).map { UInt32($0.base) }) == positionCodes
        }) else {
            throw QKError("部分布局需要先连接原版 QK65 V2，用板上键位补全预览")
        }

        self.firmware = firmware
        layoutValue = value
        self.document = document
        layers = try KeymapBank.allCases.map { bank in
            let rows = byLayer[bank.rawValue, default: []]
            let existing = configuration?.layers.first { $0.selector == bank.rawValue }
            guard existing != nil || Set(rows.map(\.keyValue)) == positionCodes else {
                throw QKError("第 \(bank.rawValue) 层缺少键位或包含额外位置")
            }
            let byPosition = Dictionary(uniqueKeysWithValues: rows.map { ($0.keyValue, $0) })
            let fallback = Dictionary(uniqueKeysWithValues: (existing?.keys ?? []).map { ($0.index, $0.layerCode) })
            var bytes = Data(repeating: 0x03, count: 192)
            for position in KeymapPosition.positions(for: firmware) {
                guard let code = try byPosition[UInt32(position.base)]?.deviceCode() ?? fallback[position.index] else {
                    throw QKError("第 \(bank.rawValue) 层缺少键位")
                }
                bytes[position.index] = code
            }
            bytes[191] = 0xa5
            return try KeymapLayer(bank: bank, data: bytes, accumulator: PagedRead.byteSum(bytes), firmware: firmware)
        }
    }

    package func physicalLayout(layoutValue: Int32?) throws -> PhysicalKeyLayout {
        try PhysicalKeyLayout.make(firmware: firmware, layers: layers, layoutValue: layoutValue, spacebar: .standard)
    }

    package func xml(layoutValue: Int32?, draft: KeymapDraft) throws -> Data {
        let positions = KeymapPosition.positions(for: firmware)
        let indexByPosition = Dictionary(uniqueKeysWithValues: positions.map { (UInt32($0.base), $0.index) })
        var pending = draft.changes
        var editedKeys = document.keys.map { key in
            guard let index = indexByPosition[key.keyValue],
                  let code = pending.removeValue(forKey: .init(layer: key.layer, index: index)) else { return key }
            return OfficialLayoutKey(keyValue: key.keyValue, layer: key.layer, layoutKeyValue: Int32(code),
                                     layoutKeyDescription: KeyAction(code).name)
        }
        for bank in KeymapBank.allCases {
            for position in positions {
                guard let code = pending[.init(layer: bank.rawValue, index: position.index)] else { continue }
                editedKeys.append(OfficialLayoutKey(keyValue: UInt32(position.base), layer: bank.rawValue,
                    layoutKeyValue: Int32(code), layoutKeyDescription: KeyAction(code).name))
            }
        }
        return try OfficialLayout(layoutValue: layoutValue.map(String.init), keys: editedKeys, macros: document.macros).xmlData()
    }
}
