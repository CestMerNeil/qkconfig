import Foundation

/// A physical-layout preview over a validated configuration of the original QK65 V2.
package struct PhysicalKeyLayout: Encodable {
    enum OptionSource: String, Encodable { case firmwareDefault, supplied }
    package enum Spacebar: String, Encodable {
        case standard = "6.25u"
        case sevenUnit = "7u"
    }

    enum BindingEvidence: String, Encodable, Sendable { case stockClient, inferredFromBoardDiagram }

    package struct Rect: Encodable, Equatable, Sendable {
        package let x: Double
        package let y: Int
        package let width: Double
        package let height = 1
    }

    package struct Assignment: Encodable, Sendable {
        package let layer: UInt8
        let storedByte: UInt8
        package let code: UInt8
        let source: KeymapCodeSource
        let action: KeyAction

        package var actionName: String { action.name }
    }

    package struct Key: Encodable, Sendable {
        package let positionCode: UInt8
        package let position: String
        let scan: UInt8
        package let index: Int
        package let rects: [Rect]
        let bindingEvidence: BindingEvidence
        package let assignments: [Assignment]
    }

    let usbRelease: Int
    package let layoutValue: Int32
    let optionSource: OptionSource
    let enterMatchesFirmwareDefault: Bool
    let spacebar: Spacebar
    package let keys: [Key]
    let hiddenIndices: [Int]

    package static func prepare(backup: Data, layoutValue: Int32? = nil, spacebar: Spacebar = .standard) throws -> Self {
        let snapshot = try ConfigurationBackup.validated(backup, onlyFirmware: nil)
        guard let firmware = StockWiredFirmware(rawValue: snapshot.usbRelease) else {
            throw QKError("备份的固件版本未经过物理布局核对")
        }
        let layers = try KeymapBank.allCases.map { try snapshot.keymapLayer($0).layer }
        return try make(firmware: firmware, layers: layers, layoutValue: layoutValue, spacebar: spacebar)
    }

    package static func prepare(configuration: WiredConfiguration, layoutValue: Int32? = nil) throws -> Self {
        guard let firmware = StockWiredFirmware(rawValue: configuration.device.bcdDevice) else {
            throw QKError("板端固件版本未经过物理布局核对")
        }
        return try make(firmware: firmware, layers: configuration.layers, layoutValue: layoutValue, spacebar: .standard)
    }

    package static func factory(layoutValue: Int32? = nil) throws -> Self {
        let emptyBank = Data(repeating: 0, count: 192)
        let layers = try KeymapBank.allCases.map { try KeymapLayer(bank: $0, data: emptyBank, accumulator: 0) }
        return try make(firmware: .ansi116, layers: layers, layoutValue: layoutValue, spacebar: .standard)
    }

    static func make(firmware: StockWiredFirmware, layers: [KeymapLayer],
                             layoutValue: Int32?, spacebar: Spacebar) throws -> Self {
        let defaultUsesISOEnter = firmware == .iso125
        let value = layoutValue ?? (defaultUsesISOEnter ? 0x02 : 0)
        guard value & ~0x0e == 0 else {
            throw QKError("布局值仅支持 ISO Enter、分裂退格和分裂左 Shift 的 0x02、0x04、0x08 位")
        }
        let isoEnter = value & 0x02 != 0
        let splitBackspace = value & 0x04 != 0
        let splitLeftShift = value & 0x08 != 0
        let positions = KeymapPosition.positions(for: firmware)
        let byPositionCode = Dictionary(uniqueKeysWithValues: positions.map { ($0.base, $0) })
        let layerEntries = layers.map { layer in
            (selector: layer.selector, entries: Dictionary(uniqueKeysWithValues: layer.keys.map { ($0.index, $0) }))
        }
        let keys = try footprints(isoEnter: isoEnter, splitBackspace: splitBackspace,
                                  splitLeftShift: splitLeftShift, spacebar: spacebar)
            .map { footprint in
                guard let position = byPositionCode[footprint.code] else {
                    throw QKError("物理布局位置未找到对应的固件索引")
                }
                let assignments = try layerEntries.map { layer in
                    guard let entry = layer.entries[position.index] else { throw QKError("键位层缺少固件索引") }
                    return Assignment(layer: layer.selector, storedByte: entry.storedByte, code: entry.layerCode,
                                      source: entry.codeSource, action: entry.action)
                }
                return Key(positionCode: position.base, position: position.name, scan: position.scan,
                           index: position.index, rects: footprint.rects, bindingEvidence: footprint.bindingEvidence,
                           assignments: assignments)
            }
        let visibleIndices = Set(keys.map(\.index))
        return Self(usbRelease: firmware.rawValue, layoutValue: value,
                    optionSource: layoutValue == nil ? .firmwareDefault : .supplied,
                    enterMatchesFirmwareDefault: isoEnter == defaultUsesISOEnter, spacebar: spacebar, keys: keys,
                    hiddenIndices: positions.map(\.index).filter { !visibleIndices.contains($0) }.sorted())
    }

    private struct Footprint {
        let code: UInt8
        let rects: [Rect]
        let bindingEvidence: BindingEvidence

        init(_ code: UInt8, x: Double, y: Int, width: Double = 1, bindingEvidence: BindingEvidence = .stockClient) {
            self.init(code, rects: [Rect(x: x, y: y, width: width)], bindingEvidence: bindingEvidence)
        }

        init(_ code: UInt8, rects: [Rect], bindingEvidence: BindingEvidence = .stockClient) {
            self.code = code
            self.rects = rects
            self.bindingEvidence = bindingEvidence
        }

        static func unitKeys(_ codes: [UInt8], x: Double, y: Int) -> [Self] {
            codes.enumerated().map { offset, code in Self(code, x: x + Double(offset), y: y) }
        }
    }

    // Coordinates are standard key units measured from the top-left key.
    private static func footprints(isoEnter: Bool, splitBackspace: Bool, splitLeftShift: Bool,
                                   spacebar: Spacebar) -> [Footprint] {
        var keys = Footprint.unitKeys([0x29, 0x1e, 0x1f, 0x20, 0x21, 0x22, 0x23, 0x24,
                                      0x25, 0x26, 0x27, 0x2d, 0x2e], x: 0, y: 0)
        if splitBackspace {
            keys += [Footprint(0x89, x: 13, y: 0), Footprint(0x2a, x: 14, y: 0)]
        } else {
            keys.append(Footprint(0x2a, x: 13, y: 0, width: 2))
        }
        keys.append(Footprint(0x4a, x: 15, y: 0))

        keys.append(Footprint(0x2b, x: 0, y: 1, width: 1.5))
        keys += Footprint.unitKeys([0x14, 0x1a, 0x08, 0x15, 0x17, 0x1c, 0x18, 0x0c, 0x12, 0x13, 0x2f, 0x30], x: 1.5, y: 1)
        if isoEnter {
            keys.append(Footprint(0x28, rects: [Rect(x: 13.5, y: 1, width: 1.5), Rect(x: 13.75, y: 2, width: 1.25)]))
        } else {
            keys.append(Footprint(0x31, x: 13.5, y: 1, width: 1.5))
        }
        keys.append(Footprint(0x4c, x: 15, y: 1))

        keys.append(Footprint(0x39, x: 0, y: 2, width: 1.75))
        keys += Footprint.unitKeys([0x04, 0x16, 0x07, 0x09, 0x0a, 0x0b, 0x0d, 0x0e, 0x0f, 0x33, 0x34], x: 1.75, y: 2)
        if isoEnter {
            keys.append(Footprint(0x32, x: 12.75, y: 2))
        } else {
            keys.append(Footprint(0x28, x: 12.75, y: 2, width: 2.25))
        }

        if splitLeftShift {
            keys += [Footprint(0xa1, x: 0, y: 3, width: 1.25), Footprint(0x64, x: 1.25, y: 3)]
        } else {
            keys.append(Footprint(0xa1, x: 0, y: 3, width: 2.25))
        }
        keys += Footprint.unitKeys([0x1d, 0x1b, 0x06, 0x19, 0x05, 0x11, 0x10, 0x36, 0x37, 0x38], x: 2.25, y: 3)
        keys += [Footprint(0xa5, x: 12.25, y: 3, width: 1.75), Footprint(0x52, x: 14, y: 3)]

        if spacebar == .sevenUnit {
            let inferred = BindingEvidence.inferredFromBoardDiagram
            keys += [Footprint(0xa0, x: 0, y: 4, width: 1.5, bindingEvidence: inferred),
                     Footprint(0xa3, x: 1.5, y: 4, bindingEvidence: inferred),
                     Footprint(0xa2, x: 2.5, y: 4, width: 1.5, bindingEvidence: inferred),
                     Footprint(0x2c, x: 4, y: 4, width: 7, bindingEvidence: inferred),
                     Footprint(0xe6, x: 11, y: 4, width: 1.5, bindingEvidence: inferred)]
        } else {
            keys += [Footprint(0xa0, x: 0, y: 4, width: 1.25), Footprint(0xa3, x: 1.25, y: 4, width: 1.25),
                     Footprint(0xa2, x: 2.5, y: 4, width: 1.25), Footprint(0x2c, x: 3.75, y: 4, width: 6.25),
                     Footprint(0xa6, x: 10, y: 4, width: 1.25), Footprint(0xe6, x: 11.25, y: 4, width: 1.25)]
        }
        keys += Footprint.unitKeys([0x50, 0x51, 0x4f], x: 13, y: 4)
        return keys
    }
}
