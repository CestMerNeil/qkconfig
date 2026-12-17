import CryptoKit
import Foundation

enum KeymapBank: UInt8, CaseIterable, Sendable {
    case zero, one, two, three
}

struct KeymapPosition {
    let scan: UInt8
    let index: Int
    let base: UInt8
    var fn: UInt8? = nil

    var name: String { base == 0xe6 ? "Fn" : KeyAction(base).name }

    func factoryCode(in bank: KeymapBank) -> UInt8 { bank == .one ? fn ?? base : base }

    // Nonzero entries shared by both ANSI releases (1.16 index at 0x11568).
    // Selectors 2 and 3 have the same factory bytes as selector 0. All 68 positions are listed,
    // including positions reserved for physical layout options.
    static let all: [Self] = [
        .init(scan: 0x01, index: 0x01, base: 0x29, fn: 0x35),
        .init(scan: 0x02, index: 0x25, base: 0x2b, fn: 0xf0),
        .init(scan: 0x03, index: 0x37, base: 0x39),
        .init(scan: 0x04, index: 0x49, base: 0xa1),
        .init(scan: 0x05, index: 0x5b, base: 0xa0),
        .init(scan: 0x09, index: 0x14, base: 0x1e, fn: 0x3a),
        .init(scan: 0x0a, index: 0x26, base: 0x14, fn: 0xf4),
        .init(scan: 0x0b, index: 0x38, base: 0x04),
        .init(scan: 0x0c, index: 0x6f, base: 0x64),
        .init(scan: 0x0d, index: 0x5c, base: 0xa3, fn: 0xfb),
        .init(scan: 0x11, index: 0x15, base: 0x1f, fn: 0x3b),
        .init(scan: 0x12, index: 0x27, base: 0x1a, fn: 0xf5),
        .init(scan: 0x13, index: 0x39, base: 0x16),
        .init(scan: 0x14, index: 0x4a, base: 0x1d, fn: 0x9d),
        .init(scan: 0x15, index: 0x5d, base: 0xa2),
        .init(scan: 0x19, index: 0x16, base: 0x20, fn: 0x3c),
        .init(scan: 0x1a, index: 0x28, base: 0x08, fn: 0xf6),
        .init(scan: 0x1b, index: 0x3a, base: 0x07),
        .init(scan: 0x1c, index: 0x4b, base: 0x1b, fn: 0x93),
        .init(scan: 0x21, index: 0x17, base: 0x21, fn: 0x3d),
        .init(scan: 0x22, index: 0x29, base: 0x15, fn: 0xf7),
        .init(scan: 0x23, index: 0x3b, base: 0x09),
        .init(scan: 0x24, index: 0x4c, base: 0x06, fn: 0x94),
        .init(scan: 0x29, index: 0x18, base: 0x22, fn: 0x3e),
        .init(scan: 0x2a, index: 0x2a, base: 0x17),
        .init(scan: 0x2b, index: 0x3c, base: 0x0a),
        .init(scan: 0x2c, index: 0x4d, base: 0x19, fn: 0x99),
        .init(scan: 0x31, index: 0x19, base: 0x23, fn: 0x3f),
        .init(scan: 0x32, index: 0x2b, base: 0x1c),
        .init(scan: 0x33, index: 0x3d, base: 0x0b),
        .init(scan: 0x34, index: 0x4e, base: 0x05, fn: 0x9a),
        .init(scan: 0x35, index: 0x5e, base: 0x2c),
        .init(scan: 0x39, index: 0x1a, base: 0x24, fn: 0x40),
        .init(scan: 0x3a, index: 0x2c, base: 0x18),
        .init(scan: 0x3b, index: 0x3e, base: 0x0d),
        .init(scan: 0x3c, index: 0x4f, base: 0x11, fn: 0x97),
        .init(scan: 0x41, index: 0x1b, base: 0x25, fn: 0x41),
        .init(scan: 0x42, index: 0x2d, base: 0x0c),
        .init(scan: 0x43, index: 0x3f, base: 0x0e),
        .init(scan: 0x44, index: 0x50, base: 0x10, fn: 0x98),
        .init(scan: 0x49, index: 0x1c, base: 0x26, fn: 0x42),
        .init(scan: 0x4a, index: 0x2e, base: 0x12),
        .init(scan: 0x4b, index: 0x40, base: 0x0f),
        .init(scan: 0x4c, index: 0x51, base: 0x36, fn: 0x96),
        .init(scan: 0x51, index: 0x1d, base: 0x27, fn: 0x43),
        .init(scan: 0x52, index: 0x2f, base: 0x13),
        .init(scan: 0x53, index: 0x41, base: 0x33),
        .init(scan: 0x54, index: 0x52, base: 0x37, fn: 0x95),
        .init(scan: 0x55, index: 0x5f, base: 0xa6),
        .init(scan: 0x59, index: 0x1e, base: 0x2d, fn: 0x44),
        .init(scan: 0x5a, index: 0x30, base: 0x2f),
        .init(scan: 0x5b, index: 0x42, base: 0x34),
        .init(scan: 0x5c, index: 0x53, base: 0x38),
        .init(scan: 0x5d, index: 0x60, base: 0xe6),
        .init(scan: 0x61, index: 0x1f, base: 0x2e, fn: 0x45),
        .init(scan: 0x62, index: 0x31, base: 0x30),
        .init(scan: 0x63, index: 0x43, base: 0x31, fn: 0xaf),
        .init(scan: 0x64, index: 0x81, base: 0x89),
        .init(scan: 0x65, index: 0x63, base: 0x50, fn: 0xab),
        .init(scan: 0x69, index: 0x67, base: 0x2a, fn: 0xae),
        .init(scan: 0x6a, index: 0x6e, base: 0x32, fn: 0xaf),
        .init(scan: 0x6b, index: 0x55, base: 0x28),
        .init(scan: 0x6c, index: 0x54, base: 0xa5),
        .init(scan: 0x6d, index: 0x64, base: 0x51, fn: 0xfd),
        .init(scan: 0x71, index: 0x75, base: 0x4a),
        .init(scan: 0x72, index: 0x77, base: 0x4c, fn: 0xf8),
        .init(scan: 0x74, index: 0x65, base: 0x52, fn: 0xfe),
        .init(scan: 0x75, index: 0x66, base: 0x4f, fn: 0xac),
    ]

    static func positions(for firmware: StockWiredFirmware) -> [Self] {
        firmware == .iso125 ? iso125 : all
    }

    private static let iso125 = all.map { position in
        switch position.scan {
        case 0x63: Self(scan: 0x63, index: 0x6e, base: 0x32, fn: position.fn)
        case 0x6a: Self(scan: 0x6a, index: 0x43, base: 0x31, fn: position.fn)
        default: position
        }
    }
}

enum KeymapCodeSource: String, Encodable, Sendable {
    case storedBank, ansi115FactoryReference, ansi116FactoryReference, iso125FactoryReference

    init(factory firmware: StockWiredFirmware) {
        switch firmware {
        case .ansi115: self = .ansi115FactoryReference
        case .ansi116: self = .ansi116FactoryReference
        case .iso125: self = .iso125FactoryReference
        }
    }
}

struct KeymapEntry: Encodable {
    let scan: UInt8
    let position: String
    let index: Int
    let storedByte: UInt8
    let layerCode: UInt8
    let codeSource: KeymapCodeSource
    let action: KeyAction
}

package struct KeymapAnchor: Encodable, Equatable {
    let key: String
    let index: Int
    let storedByte: UInt8
    let layerCode: UInt8
    let codeSource: String
    let mediaAction: String?
}

package struct KeymapLayer: Encodable {
    let selector: UInt8
    let validityMarker: UInt8
    let storedBankSelected: Bool
    let storedBankHex: String
    let sha256: String
    let endAccumulator: UInt32
    let keys: [KeymapEntry]
    let anchors: [KeymapAnchor]
    let firmware: StockWiredFirmware

    var positions: [KeymapPosition] { KeymapPosition.positions(for: firmware) }
    var codeSource: KeymapCodeSource { storedBankSelected ? .storedBank : .init(factory: firmware) }

    enum CodingKeys: String, CodingKey {
        case selector, validityMarker, storedBankSelected, storedBankHex, sha256, endAccumulator, keys, anchors
    }

    init(bank: KeymapBank, data: Data, accumulator: UInt32, firmware: StockWiredFirmware = .ansi116) throws {
        guard data.count == 192 else { throw QKError("键位区应为 192 字节") }
        // The firmware prefetches a fourth page before replying to the close frame.
        guard PagedRead.acceptsAccumulator(accumulator, for: data) else { throw QKError("收尾累计和超出四页可能范围") }
        selector = bank.rawValue
        self.firmware = firmware
        validityMarker = data[data.startIndex + 191]
        let active = validityMarker == 0xa5
        storedBankSelected = active
        storedBankHex = data.hex
        sha256 = SHA256.hash(data: data).hex
        endAccumulator = accumulator
        let codeSource: KeymapCodeSource = active ? .storedBank : .init(factory: firmware)
        let decoded = KeymapPosition.positions(for: firmware).map { position in
            let stored = data[data.startIndex + position.index]
            let code = active ? stored : position.factoryCode(in: bank)
            return KeymapEntry(scan: position.scan, position: position.name, index: position.index,
                               storedByte: stored, layerCode: code,
                               codeSource: codeSource, action: KeyAction(code))
        }
        keys = decoded
        // Preserve the compact set used by earlier CLI output and experiment records.
        let anchorIndices = [0x01, 0x38, 0x39, 0x3a, 0x55, 0x5e, 0x75, 0x77]
        let byIndex = Dictionary(uniqueKeysWithValues: decoded.map { ($0.index, $0) })
        anchors = anchorIndices.compactMap { index in
            guard let entry = byIndex[index] else { return nil }
            let volume = entry.layerCode == 0xb9 || entry.layerCode == 0xba
            return KeymapAnchor(key: entry.position, index: index, storedByte: entry.storedByte, layerCode: entry.layerCode,
                                codeSource: entry.codeSource.rawValue, mediaAction: volume ? entry.action.name : nil)
        }
    }

    func applyingChanges(_ changes: [Int: UInt8], to original: Data) -> Data? {
        guard !changes.isEmpty else { return nil }
        var bytes = original
        if !storedBankSelected {
            bytes = Data(repeating: 0x03, count: original.count)
            for position in keys { bytes[position.index] = position.layerCode }
            bytes[191] = 0xa5
        }
        for (index, code) in changes { bytes[index] = code }
        return bytes
    }
}

/// A local edit of the logical keymap, prepared from a validated device backup.
package struct KeymapEditDraft: Encodable {
    let layer: UInt8
    let index: Int
    let position: String
    let previousCode: UInt8
    let proposedCode: UInt8
    let previousAction: String
    let proposedAction: String
    let originalBankSHA256: String
    let activatedFactoryLayer: Bool
    let logicalBank: Data?

    package static func prepare(from backup: Data, layer: UInt8, index: UInt8, code: UInt8) throws -> Self {
        try prepare(from: ConfigurationBackup.validated(backup, onlyFirmware: nil), layer: layer, index: index, code: code)
    }

    static func prepare(from snapshot: ConfigurationBackup, layer: UInt8, index: UInt8, code: UInt8) throws -> Self {
        guard let bank = KeymapBank(rawValue: layer) else { throw QKError("层编号须在 0 到 3 之间") }
        let (original, decoded) = try snapshot.keymapLayer(bank)
        guard let key = decoded.keys.first(where: { $0.index == Int(index) }) else {
            throw QKError("第 \(Int(index)) 号存储索引没有已核实的键位")
        }

        let edited = key.layerCode == code ? nil : decoded.applyingChanges([key.index: code], to: original)
        return Self(layer: layer, index: key.index, position: key.position,
                    previousCode: key.layerCode, proposedCode: code,
                    previousAction: key.action.name, proposedAction: KeyAction(code).name,
                    originalBankSHA256: decoded.sha256, activatedFactoryLayer: edited != nil && !decoded.storedBankSelected,
                    logicalBank: edited)
    }
}

struct ResolvedKey: Encodable {
    let scan: UInt8
    let index: Int
    let position: String
    let sourceLayer: UInt8?
    let codeSource: KeymapCodeSource?
    let code: UInt8
    let action: KeyAction
}

package enum KeymapHostLayoutOption: String {
    case current, windows, mac
}

package struct KeymapHostObservation {
    let layout: HostLayout?
    let savedWindowsKeyLock: Bool?
    let savedMacGraveSwap: Bool?

    init(layout: HostLayout?, settingsPage: Data, firmware: StockWiredFirmware = .ansi116) {
        self.layout = layout
        // ANSI 1.16 reads this byte directly from Flash before emitting the key report.
        savedMacGraveSwap = firmware == .ansi116 && settingsPage.count == 64
            ? settingsPage[settingsPage.startIndex + 12] != 0 : nil
        if settingsPage.count == 64, settingsPage.suffix(2).elementsEqual([0xaa, 0x55]) {
            savedWindowsKeyLock = settingsPage[settingsPage.startIndex + 4] & 1 != 0
        } else {
            savedWindowsKeyLock = nil
        }
    }
}

struct KeymapHostEffect: Encodable {
    let scan: UInt8
    let codeWhenUnlocked: UInt8
    let actionWhenUnlocked: KeyAction
    let suppressedWhenLocked: Bool

    init?(scan: UInt8, code: UInt8, layout: HostLayout, firmware: StockWiredFirmware = .ansi116) {
        // The lock sees the original code. Only 1.16 restricts Mac substitutions to two physical keys.
        let suppressed = code == 0xa3 || code == 0xa7 || code == 0x65
        let unlockedCode: UInt8
        switch (layout, code) {
        case (.mac, 0xa3) where firmware != .ansi116 || scan == 0x0d: unlockedCode = 0xa2
        case (.mac, 0xa2) where firmware != .ansi116 || scan == 0x15: unlockedCode = 0xa3
        default: unlockedCode = code
        }
        guard suppressed || unlockedCode != code else { return nil }
        self.scan = scan
        codeWhenUnlocked = unlockedCode
        actionWhenUnlocked = KeyAction(unlockedCode)
        suppressedWhenLocked = suppressed
    }
}

struct KeymapPunctuationSwap: Encodable {
    enum Trigger: String, Encodable { case shiftOrGUIHeld }

    let scan: UInt8
    let usageBeforeSwap: UInt16
    let usageAfterSwap: UInt16
    let modifierMask: UInt8?
    let trigger: Trigger?

    init?(key: ResolvedKey) {
        switch key.code {
        case 0x02, 0x35, 0xd0:
            usageBeforeSwap = 0x35
            usageAfterSwap = 0x64
        case 0x64:
            usageBeforeSwap = 0x64
            usageAfterSwap = 0x35
        default:
            return nil
        }
        scan = key.scan
        modifierMask = key.action.modifierMask
        trigger = key.code == 0x02 ? .shiftOrGUIHeld : nil
    }
}

struct KeymapHostPreview: Encodable {
    enum Source: String, Encodable {
        case boardNotification, selected, unavailable
    }

    let layout: HostLayout?
    let source: Source
    let savedWindowsKeyLock: Bool?
    let savedMacGraveSwap: Bool?
    let activeWinKeyLock = "unknown"
    let modifierAndLockEffects: [KeymapHostEffect]?
    let macPunctuationUsageChanges: [KeymapPunctuationSwap]?

    init(option: KeymapHostLayoutOption, observation: KeymapHostObservation?, keys: [ResolvedKey],
         firmware: StockWiredFirmware = .ansi116) {
        if option == .current {
            layout = observation?.layout
            source = layout == nil ? .unavailable : .boardNotification
            savedWindowsKeyLock = observation?.savedWindowsKeyLock
            savedMacGraveSwap = observation?.savedMacGraveSwap
        } else {
            layout = HostLayout(rawValue: option.rawValue)
            source = .selected
            savedWindowsKeyLock = nil
            savedMacGraveSwap = nil
        }
        modifierAndLockEffects = layout.map { value in
            keys.compactMap { KeymapHostEffect(scan: $0.scan, code: $0.code, layout: value, firmware: firmware) }
        }
        if layout == .mac, let savedMacGraveSwap {
            macPunctuationUsageChanges = savedMacGraveSwap ? keys.compactMap(KeymapPunctuationSwap.init(key:)) : []
        } else {
            macPunctuationUsageChanges = nil
        }
    }
}

package struct KeymapResolution: Encodable {
    let mask: UInt8
    let keys: [ResolvedKey]
    let hostLayoutPreview: KeymapHostPreview?

    package init(layers: [KeymapLayer], mask: UInt8, hostLayout: KeymapHostLayoutOption? = nil,
                 observation: KeymapHostObservation? = nil) throws {
        guard mask <= 0x0f else { throw QKError("层掩码须在 0 到 15 之间") }
        let ordered = layers.sorted { $0.selector < $1.selector }
        guard ordered.map(\.selector) == KeymapBank.allCases.map(\.rawValue) else {
            throw QKError("叠层需要四个键位区")
        }
        let firmware = ordered[0].firmware
        guard ordered.allSatisfy({ $0.firmware == firmware }) else {
            throw QKError("叠层需要同一原厂固件版本的键位区")
        }
        self.mask = mask
        let enabled = ordered.reversed().filter { mask & (1 << $0.selector) != 0 }
        let resolved = ordered[0].keys.enumerated().map { index, key in
            let layer = enabled.first { $0.keys[index].layerCode != 0x03 }
            let winner = layer?.keys[index]
            let code = winner?.layerCode ?? 0
            return ResolvedKey(scan: key.scan, index: key.index, position: key.position, sourceLayer: layer?.selector,
                               codeSource: winner?.codeSource, code: code, action: KeyAction(code))
        }
        keys = resolved
        hostLayoutPreview = hostLayout.map { KeymapHostPreview(option: $0, observation: observation, keys: resolved, firmware: firmware) }
    }
}

enum KeymapProtocol {
    static func read(_ bank: KeymapBank, via channel: some ReadChannel,
                     firmware: StockWiredFirmware = .ansi116) async throws -> KeymapLayer {
        let result = try await PagedRead.fetch(.keymap(bank), via: channel)
        return try KeymapLayer(bank: bank, data: result.bytes, accumulator: result.accumulator, firmware: firmware)
    }

    static func readAll(via channel: some ReadChannel, firmware: StockWiredFirmware, log: (String) -> Void) async throws -> [KeymapLayer] {
        var layers: [KeymapLayer] = []
        for bank in KeymapBank.allCases {
            let layer = try await read(bank, via: channel, firmware: firmware)
            log("RX keymap selector=\(bank.rawValue) bytes=192 marker=\(layer.validityMarker) sum=\(layer.endAccumulator) sha256=\(layer.sha256)")
            layers.append(layer)
        }
        return layers
    }
}
