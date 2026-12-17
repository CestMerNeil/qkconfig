import Foundation

package struct QKError: Error, CustomStringConvertible {
    package let description: String
    package init(_ description: String) { self.description = description }
}

package extension Sequence where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

package struct Usage: Codable, Equatable, Sendable {
    package let page: UInt32
    package let usage: UInt32
}

package enum ReportKind: String, Codable, Sendable, CaseIterable {
    case input, output, feature
}

package struct Field: Encodable, Sendable {
    let bitOffset: Int
    let bitSize: Int
    let count: Int
    let flags: UInt32
    let usagePage: UInt32
    let usages: [Usage]
    let usageMinimum: Usage?
    let usageMaximum: Usage?
    let logicalMinimum: Int64
    let logicalMaximum: Int64
}

package struct Report: Encodable, Sendable {
    let kind: ReportKind
    // nil means the descriptor declares no ID. An unnumbered report has no prefix.
    let id: UInt8?
    var payloadBits = 0
    var fields: [Field] = []
    var byteLength: Int { (payloadBits + 7) / 8 + (id == nil ? 0 : 1) }

    enum CodingKeys: String, CodingKey { case kind, id, payloadBits, byteLength, fields }
    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(id, forKey: .id)
        try c.encode(payloadBits, forKey: .payloadBits)
        try c.encode(byteLength, forKey: .byteLength)
        try c.encode(fields, forKey: .fields)
    }
}

package struct Descriptor: Encodable, Sendable {
    let collections: [Usage]
    let reports: [Report]

    private struct Globals {
        var page: UInt32 = 0
        var size = 0, count = 0
        var id: UInt8?
        var minimum: Int64 = 0, maximum: Int64 = 0
    }

    package init(_ data: Data) throws {
        let bytes = Array(data)
        var globals = Globals(), stack: [Globals] = []
        var usages: [Usage] = [], minimum: Usage?, maximum: Usage?
        var reports: [Report] = [], collections: [Usage] = []
        var position = 0, depth = 0
        func invalid(_ reason: String) -> QKError {
            QKError("描述符偏移 \(position) 附近：\(reason)")
        }
        while position < bytes.count {
            let prefix = bytes[position]
            position += 1
            if prefix == 0xfe {
                guard position + 2 <= bytes.count else { throw invalid("长项目头截断") }
                let length = Int(bytes[position])
                guard position + 2 + length <= bytes.count else { throw invalid("长项目数据截断") }
                position += 2 + length
                continue
            }
            let sizeCode = Int(prefix & 3)
            let width = sizeCode == 3 ? 4 : sizeCode
            guard position + width <= bytes.count else { throw invalid("短项目数据截断") }
            var value: UInt32 = 0
            for index in 0..<width { value |= UInt32(bytes[position + index]) << (index * 8) }
            position += width
            let type = (prefix >> 2) & 3, tag = prefix >> 4
            let signed = width == 0 ? 0 : Int64(Int32(bitPattern: value << (32 - width * 8)) >> (32 - width * 8))
            let usage = width == 4 ? Usage(page: value >> 16, usage: value & 0xffff)
                                   : Usage(page: globals.page, usage: value)
            switch (type, tag) {
            case (1, 0): globals.page = value
            case (1, 1): globals.minimum = signed
            case (1, 2): globals.maximum = globals.minimum < 0 ? signed : Int64(value)
            case (1, 7): globals.size = Int(value)
            case (1, 8):
                guard (1...255).contains(value) else { throw invalid("无效的 Report ID") }
                globals.id = UInt8(value)
            case (1, 9): globals.count = Int(value)
            case (1, 10): stack.append(globals)
            case (1, 11):
                guard let previous = stack.popLast() else { throw invalid("Global Pop 下溢") }
                globals = previous
            case (2, 0): usages.append(usage)
            case (2, 1): minimum = usage
            case (2, 2): maximum = usage
            case (0, 10):
                if depth == 0, let first = usages.first { collections.append(first) }
                depth += 1
            case (0, 12):
                guard depth > 0 else { throw invalid("End Collection 下溢") }
                depth -= 1
            case (0, 8), (0, 9), (0, 11):
                let kind: ReportKind = tag == 8 ? .input : (tag == 9 ? .output : .feature)
                let (bits, overflow) = globals.size.multipliedReportingOverflow(by: globals.count)
                guard depth > 0, !overflow, bits > 0 else { throw invalid("无效的报告字段") }
                let i: Int
                if let existing = reports.firstIndex(where: { $0.id == globals.id && $0.kind == kind }) {
                    i = existing
                } else {
                    i = reports.count
                    reports.append(Report(kind: kind, id: globals.id))
                }
                let offset = reports[i].payloadBits
                guard bits <= Int.max - 7 - offset else { throw invalid("报告长度溢出") }
                reports[i].fields.append(Field(bitOffset: offset, bitSize: globals.size,
                    count: globals.count, flags: value, usagePage: globals.page, usages: usages,
                    usageMinimum: minimum, usageMaximum: maximum,
                    logicalMinimum: globals.minimum, logicalMaximum: globals.maximum))
                reports[i].payloadBits += bits
            default: break
            }
            if type == 0 {
                usages.removeAll(keepingCapacity: true)
                minimum = nil
                maximum = nil
            }
        }
        guard depth == 0, stack.isEmpty, !reports.isEmpty else { throw invalid("描述符未闭合或没有报告") }
        guard !reports.contains(where: { $0.id == nil }) || reports.allSatisfy({ $0.id == nil }) else {
            throw invalid("同时出现有编号和无编号的报告")
        }
        self.collections = collections
        self.reports = reports
    }
}
