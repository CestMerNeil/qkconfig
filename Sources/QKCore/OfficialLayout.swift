import Foundation

struct OfficialLayoutKey: Encodable, Equatable {
    let keyValue: UInt32
    let layer: UInt8
    let layoutKeyValue: Int32
    let layoutKeyDescription: String

    func deviceCode() throws -> UInt8 {
        if layoutKeyValue == 256 { return 0 }
        guard let code = UInt8(exactly: layoutKeyValue) else {
            throw QKError("第 \(layer) 层键位 \(keyValue) 的值超出 QK 键码范围")
        }
        return code
    }
}

struct OfficialLayoutMacro: Encodable, Equatable {
    struct Record: Encodable, Equatable {
        let description: String
        let type: Int32
        let value: Int32
    }

    let id: UInt8
    let records: [Record]
}

package struct OfficialLayoutLayerComparison: Encodable {
    struct Difference: Encodable {
        let keyValue: UInt32
        let layoutCode: UInt8
        let deviceCode: UInt8
    }

    let layer: UInt8
    let deviceCodeSource: KeymapCodeSource
    let devicePositions: Int
    let matchingPositions: Int
    let differentPositions: [Difference]
    let missingPositions: Int
    let otherClientPositions: Int
    let clientCode256Positions: Int
    let nonBytePositions: Int
}

package struct OfficialLayout: Encodable, Equatable {
    let layoutValue: String?
    let keys: [OfficialLayoutKey]
    let macros: [OfficialLayoutMacro]

    package func newDisablesFromCode256(in configuration: WiredConfiguration) -> Int {
        let disabled = Dictionary(grouping: keys.filter { $0.layoutKeyValue == 256 }, by: \.layer)
        var count = 0
        for layer in configuration.layers {
            guard let rows = disabled[layer.selector] else { continue }
            let positions = Set(rows.map(\.keyValue))
            for (position, key) in zip(layer.positions, layer.keys) {
                if key.layerCode != 0 && positions.contains(UInt32(position.base)) { count += 1 }
            }
        }
        return count
    }

    func xmlData() throws -> Data {
        let layoutAttribute = try layoutValue.map { " value=\"\(try Self.encodedAttribute($0))\"" } ?? ""
        var lines = [#"<?xml version="1.0" encoding="UTF-8"?>"#, "<layout\(layoutAttribute)>", "  <keyitems>"]
        for key in keys {
            let description = try Self.encodedAttribute(key.layoutKeyDescription)
            lines.append("    <item key_value=\"\(key.keyValue)\" fnlayer=\"\(key.layer)\" " +
                         "layoutkeyvalue=\"\(key.layoutKeyValue)\" layoutkeydesc=\"\(description)\"/>")
        }
        lines.append("  </keyitems>")
        for macro in macros {
            lines.append("  <macro macroid=\"\(macro.id)\">")
            for record in macro.records {
                let description = try Self.encodedAttribute(record.description)
                lines.append("    <item desc=\"\(description)\" type=\"\(record.type)\" value=\"\(record.value)\"/>")
            }
            lines.append("  </macro>")
        }
        lines.append("</layout>\n")
        let data = Data(lines.joined(separator: "\n").utf8)
        guard try Self.inspect(data) == self else { throw QKError("QK 布局 XML 往返时丢失了缓存内容") }
        return data
    }

    private static func encodedAttribute(_ value: String) throws -> String {
        var escaped = ""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            // XML attribute normalization would turn literal whitespace into spaces.
            case 0x09: escaped += "&#x9;"
            case 0x0a: escaped += "&#xA;"
            case 0x0d: escaped += "&#xD;"
            case 0x22: escaped += "&quot;"
            case 0x26: escaped += "&amp;"
            case 0x3c: escaped += "&lt;"
            case 0x3e: escaped += "&gt;"
            case 0x20...0xd7ff, 0xe000...0xfffd, 0x10000...0x10ffff: escaped.unicodeScalars.append(scalar)
            default: throw QKError("QK Config 缓存含 XML 1.0 不支持的字符")
            }
        }
        return escaped
    }

    package static func inspect(_ data: Data) throws -> OfficialLayout {
        guard let source = String(data: data, encoding: .utf8), !source.contains("<!DOCTYPE") else {
            throw QKError("QK 布局需要无 DTD 的 UTF-8 XML")
        }
        let document: XMLDocument
        do {
            document = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
        } catch {
            throw QKError("无法解析 QK 布局 XML")
        }
        guard let root = document.rootElement(), root.name == "layout", document.dtd == nil else {
            throw QKError("QK 布局根元素应为 layout")
        }
        try checkAttributes(of: root, allowed: ["value"])
        let groups = try elements(in: root)
        let keyGroups = groups.filter { $0.name == "keyitems" }
        guard keyGroups.count == 1, let keyGroup = keyGroups.first,
              groups.allSatisfy({ $0.name == "keyitems" || $0.name == "macro" }) else {
            throw QKError("QK 布局需要一个 keyitems 元素，其余元素应为 macro")
        }
        try checkAttributes(of: keyGroup, allowed: [])
        let keys = try elements(in: keyGroup).map(readKey)
        let macros = try groups.filter { $0.name == "macro" }.map(readMacro)
        for bank in KeymapBank.allCases {
            let rowIDs = keys.filter { $0.layer == bank.rawValue }.map(\.keyValue)
            guard rowIDs.count == Set(rowIDs).count else { throw QKError("布局 XML 第 \(bank.rawValue) 层有重复的键位") }
        }
        guard macros.count == Set(macros.map(\.id)).count else { throw QKError("布局 XML 有重复的宏编号") }
        return OfficialLayout(layoutValue: root.attribute(forName: "value")?.stringValue, keys: keys, macros: macros)
    }

    package static func compare(_ data: Data, with backupData: Data) throws -> [OfficialLayoutLayerComparison] {
        let layout = try inspect(data)
        let backup = try ConfigurationBackup.validated(backupData, onlyFirmware: nil)
        return try KeymapBank.allCases.map { bank in
            let device = try backup.keymapLayer(bank).layer
            let deviceCodes = Dictionary(uniqueKeysWithValues: zip(device.positions, device.keys).map { position, key in
                (UInt32(position.base), key.layerCode)
            })
            var matching = 0
            var differences: [OfficialLayoutLayerComparison.Difference] = []
            var otherPositions = 0
            var code256Positions = 0
            var nonBytePositions = 0
            let rows = layout.keys.filter { $0.layer == bank.rawValue }
            for row in rows {
                guard let deviceCode = deviceCodes[row.keyValue] else {
                    otherPositions += 1
                    continue
                }
                if row.layoutKeyValue == 256 {
                    code256Positions += 1
                } else if let code = UInt8(exactly: row.layoutKeyValue) {
                    if code == deviceCode {
                        matching += 1
                    } else {
                        differences.append(.init(keyValue: row.keyValue, layoutCode: code, deviceCode: deviceCode))
                    }
                } else {
                    nonBytePositions += 1
                }
            }
            return OfficialLayoutLayerComparison(layer: bank.rawValue,
                deviceCodeSource: device.codeSource,
                devicePositions: device.keys.count, matchingPositions: matching, differentPositions: differences,
                missingPositions: device.keys.count - (rows.count - otherPositions), otherClientPositions: otherPositions,
                clientCode256Positions: code256Positions, nonBytePositions: nonBytePositions)
        }
    }

    private static func readKey(_ element: XMLElement) throws -> OfficialLayoutKey {
        try checkItem(element, allowed: ["key_value", "fnlayer", "layoutkeyvalue", "layoutkeydesc"])
        let layer = try number("fnlayer", in: element, as: UInt8.self)
        guard KeymapBank(rawValue: layer) != nil else { throw QKError("布局 XML 的 fnlayer 应为 0 到 3") }
        return OfficialLayoutKey(keyValue: try number("key_value", in: element, as: UInt32.self), layer: layer,
            layoutKeyValue: try number("layoutkeyvalue", in: element, as: Int32.self),
            layoutKeyDescription: try attribute("layoutkeydesc", in: element))
    }

    private static func readMacro(_ element: XMLElement) throws -> OfficialLayoutMacro {
        try checkAttributes(of: element, allowed: ["macroid"])
        let id = try number("macroid", in: element, as: UInt8.self)
        guard (1...16).contains(id) else { throw QKError("布局 XML 的 macroid 应为 1 到 16") }
        let records = try elements(in: element).map { item in
            try checkItem(item, allowed: ["desc", "type", "value"])
            return OfficialLayoutMacro.Record(description: try attribute("desc", in: item),
                type: try number("type", in: item, as: Int32.self), value: try number("value", in: item, as: Int32.self))
        }
        return OfficialLayoutMacro(id: id, records: records)
    }

    private static func checkItem(_ element: XMLElement, allowed: Set<String>) throws {
        guard element.name == "item", try elements(in: element).isEmpty else {
            throw QKError("布局 XML 的 item 应仅包含属性")
        }
        try checkAttributes(of: element, allowed: allowed)
    }

    private static func elements(in element: XMLElement) throws -> [XMLElement] {
        try (element.children ?? []).compactMap { node in
            if let child = node as? XMLElement { return child }
            if node.kind == .comment { return nil }
            if node.kind == .text, node.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { return nil }
            throw QKError("布局 XML 中出现未识别的节点")
        }
    }

    private static func checkAttributes(of element: XMLElement, allowed: Set<String>) throws {
        guard (element.namespaces ?? []).isEmpty,
              (element.attributes ?? []).allSatisfy({ node in node.name.map(allowed.contains) ?? false }) else {
            throw QKError("布局 XML 含未识别的属性或命名空间")
        }
    }

    private static func attribute(_ name: String, in element: XMLElement) throws -> String {
        guard let value = element.attribute(forName: name)?.stringValue else {
            throw QKError("布局 XML 缺少 \(name)")
        }
        return value
    }

    private static func number<T: FixedWidthInteger>(_ name: String, in element: XMLElement, as: T.Type) throws -> T {
        guard let value = T(try attribute(name, in: element), radix: 10) else {
            throw QKError("布局 XML 的 \(name) 超出十进制整数范围")
        }
        return value
    }
}
