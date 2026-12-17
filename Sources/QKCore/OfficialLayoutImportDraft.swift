import Foundation

/// Predicts the installed Mac client's import on the known ANSI 1.16 scan positions.
package struct OfficialLayoutImportDraft: Encodable {
    struct DisplayLayout: Encodable {
        enum Source: String, Encodable { case xml, cache, clientDefault, requiresCache }

        let source: Source
        let value: String?
        let isoEnter: Bool?
        let splitBackspace: Bool?
        let splitLeftShift: Bool?
        let otherBits: UInt32?

        init(value: String?, source: Source) {
            self.value = value
            self.source = source
            let bits = value.map { UInt32(bitPattern: Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) }
            isoEnter = bits.map { $0 & 2 != 0 }
            splitBackspace = bits.map { $0 & 4 != 0 }
            splitLeftShift = bits.map { $0 & 8 != 0 }
            otherBits = bits.map { $0 & ~UInt32(0x0e) }
        }
    }

    struct Position: Encodable {
        enum Source: String, Encodable { case xml, cache, writerFill, requiresCache }

        let keyValue: UInt32
        let firmwareIndex: Int
        let currentCode: UInt8
        let predictedCode: UInt8?
        let inputValue: Int32?
        let source: Source
    }

    struct Layer: Encodable {
        let layer: UInt8
        let currentSource: KeymapCodeSource
        let referenceMarker: UInt8
        let changedKnownPositions: Int
        let unknownPositions: Int
        let unmappedXMLRows: Int
        let positions: [Position]
    }

    struct MacroImport: Encodable {
        struct FileSlot: Encodable {
            let requestedSlot: UInt8
            let recordCount: Int
        }

        let referenceCacheDestinationID = 0
        let fileSlots: [FileSlot]
        let referenceCacheComparedToDevice: [OfficialMacroComparison]?
    }

    let displayLayout: DisplayLayout
    let layers: [Layer]
    let macros: MacroImport
    let referenceBoardSettingsSaves = 4

    package static func prepare(layout: Data, backup: Data, cacheURL: URL? = nil) throws -> Self {
        let file = try OfficialLayout.inspect(layout)
        let saved = try ConfigurationBackup.validated(backup)
        let cache = try cacheURL.map { try OfficialLayoutCache.importBaseline(at: $0) }
        return try Self(layout: file, backup: saved, cache: cache)
    }

    init(layout: OfficialLayout, backup: ConfigurationBackup, cache: OfficialLayoutCache.ImportBaseline?) throws {
        if let value = layout.layoutValue {
            displayLayout = DisplayLayout(value: value, source: .xml)
        } else if let value = cache?.layoutValue {
            displayLayout = DisplayLayout(value: value, source: .cache)
        } else {
            displayLayout = cache == nil ? DisplayLayout(value: nil, source: .requiresCache) :
                DisplayLayout(value: "0", source: .clientDefault)
        }

        let mapped = Set(KeymapPosition.all.map { UInt32($0.base) })
        let subsets = Dictionary(grouping: layout.keys, by: \.layer)
        let cachedSubsets = Dictionary(grouping: cache?.keys ?? [], by: \.layer)
        layers = try KeymapBank.allCases.map { bank in
            guard let region = backup.regions.first(where: { $0.name == "keymap\(bank.rawValue)" }) else {
                throw QKError("配置备份缺少第 \(bank.rawValue) 层")
            }
            let raw = region.bytes.prefix(192)
            let current = try KeymapLayer(bank: bank, data: raw, accumulator: PagedRead.byteSum(raw))
            let imported = subsets[bank.rawValue, default: []]
            let fromXML = Dictionary(uniqueKeysWithValues: imported.map { ($0.keyValue, $0.layoutKeyValue) })
            var fromCache: [UInt32: Int32] = [:]
            for row in cachedSubsets[bank.rawValue, default: []] where row.type == 2 {
                // Imported rows replace existing ones. The cache only supplies rows absent from the XML.
                fromCache[row.keyValue] = row.value
            }
            let positions = zip(KeymapPosition.all, current.keys).map { position, existing in
                let key = UInt32(position.base)
                let value: Int32?
                let proposed: UInt8?
                let source: Position.Source
                if let encoded = fromXML[key] {
                    value = encoded
                    proposed = UInt8(truncatingIfNeeded: max(0, encoded)) // QString::toUInt followed by low byte.
                    source = .xml
                } else if let encoded = fromCache[key] {
                    value = encoded
                    proposed = UInt8(truncatingIfNeeded: encoded)
                    source = .cache
                } else {
                    value = nil
                    proposed = cache == nil ? nil : 0x03
                    source = cache == nil ? .requiresCache : .writerFill
                }
                return Position(keyValue: key, firmwareIndex: position.index, currentCode: existing.layerCode,
                                predictedCode: proposed, inputValue: value, source: source)
            }
            return Layer(layer: bank.rawValue, currentSource: current.storedBankSelected ? .storedBank : .ansi116FactoryReference,
                         referenceMarker: 0xa5,
                         changedKnownPositions: positions.filter { position in
                             position.predictedCode.map { $0 != position.currentCode } ?? false
                         }.count,
                         unknownPositions: positions.filter { $0.predictedCode == nil }.count,
                         unmappedXMLRows: imported.filter { !mapped.contains($0.keyValue) }.count, positions: positions)
        }

        // The stock importer gets macroid from the root, which is absent in a valid exported layout.
        // The writer then rebuilds the device directory from the original metadata and its existing records.
        let projectedMacros = try (cache?.macros).map { records in
            guard let bank = backup.regions.first(where: { $0.name == "macros" }) else {
                throw QKError("配置备份缺少宏区")
            }
            let bySlot = Dictionary(uniqueKeysWithValues: records.map { (Int($0.id), $0.records) })
            return try MacroSummary(bank.bytes, includeRecords: true).slots.map { slot in
                OfficialMacroComparison.compareSlot(layout: bySlot[slot.slot], saved: slot)
            }
        }
        macros = MacroImport(fileSlots: layout.macros.map { .init(requestedSlot: $0.id, recordCount: $0.records.count) },
                             referenceCacheComparedToDevice: projectedMacros)
    }
}
