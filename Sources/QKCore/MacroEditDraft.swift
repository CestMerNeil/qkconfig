import Foundation

package enum MacroSlotEdit: Sendable {
    package enum MouseButton: String, Decodable, Sendable {
        case left, middle, right

        fileprivate var ordinal: Int32 {
            switch self {
            case .left: return 1
            case .middle: return 2
            case .right: return 3
            }
        }
    }

    package enum Event: Sendable {
        case key(code: UInt8, pressed: Bool)
        case mouseButton(button: MouseButton, pressed: Bool)
        case delay(milliseconds: UInt16)
    }

    case saved(MacroEditDraft.Editor)
    case recording(Data)
    case insert(slot: UInt8, before: Int?, event: Event)
    case clear(slot: UInt8)
    case remove(slot: UInt8, row: Int)
    case moveUp(slot: UInt8, row: Int)
    case moveDown(slot: UInt8, row: Int)
    case changeDelay(slot: UInt8, row: Int, milliseconds: UInt16)
}

/// Edits a copy of one slot, then uses the same bank writer as XML edits.
package struct MacroEditDraft: Encodable {
    let slot: UInt8
    let rows: [MacroRecord]
    let deviceRecordCount: Int
    let insertedDefaultDelays: Int
    let plan: MacroWritePlan

    fileprivate struct Recipe: Decodable {
        let slot: UInt8
        let edits: [Edit]
    }

    fileprivate struct Edit: Decodable {
        enum Operation: String, Decodable {
            case insert, delete, clear, record
            case moveUp = "move-up"
            case moveDown = "move-down"
            case setDelay = "set-delay"
        }

        let op: Operation
        let row: Int?
        let before: Int?
        let milliseconds: UInt16?
        let event: Event?
        let recording: Recording?
    }

    fileprivate struct Event: Decodable {
        enum Kind: String, Decodable { case key, button, delay }

        let type: Kind
        let code: UInt8?
        let pressed: Bool?
        let button: MacroSlotEdit.MouseButton?
        let milliseconds: UInt16?

        init(_ event: MacroSlotEdit.Event) {
            switch event {
            case .key(let code, let pressed):
                (type, self.code, self.pressed, button, milliseconds) = (.key, code, pressed, nil, nil)
            case .mouseButton(let button, let pressed):
                (type, code, self.pressed, self.button, milliseconds) = (.button, nil, pressed, button, nil)
            case .delay(let milliseconds):
                (type, code, pressed, button, self.milliseconds) = (.delay, nil, nil, nil, milliseconds)
            }
        }

        func row() throws -> Row {
            switch type {
            case .key:
                guard let code, let pressed else { throw QKError("键事件需要 code 和 pressed") }
                return Row(MacroRecordEncoding.key(code, pressed: pressed))
            case .button:
                guard let button, let pressed,
                      let bytes = MacroRecordEncoding.event(type: pressed ? 4 : 5, value: button.ordinal) else {
                    throw QKError("鼠标事件需要 left、middle 或 right 及 pressed")
                }
                return Row(bytes)
            case .delay:
                guard let milliseconds else { throw QKError("延时需要 milliseconds") }
                return Row(MacroRecordEncoding.delay(milliseconds))
            }
        }
    }

    struct RecordedKey: Codable, Sendable {
        let atMilliseconds: UInt64
        let code: UInt8
        let pressed: Bool
    }

    fileprivate struct Recording: Decodable {
        let timing: MacroRecordingMode?
        let milliseconds: UInt16?
        let events: [RecordedKey]

        func rows(using savedTiming: MacroRecordingTiming?) throws -> [Row] {
            let policy: MacroRecordingTiming
            if let timing {
                policy = try MacroRecordingTiming(timing, milliseconds: milliseconds)
            } else {
                guard milliseconds == nil, let savedTiming else {
                    throw QKError("录制需要明确的 timing 或该槽已保存的录制间隔设置")
                }
                policy = savedTiming
            }
            var rows: [Row] = []
            var previous: UInt64?
            for event in events {
                if let previous {
                    guard previous <= event.atMilliseconds else { throw QKError("录制事件的时间必须按先后顺序排列") }
                    if let delay = policy.delay(elapsed: event.atMilliseconds - previous) {
                        rows.append(Row(MacroRecordEncoding.delay(delay)))
                    }
                }
                rows.append(Row(MacroRecordEncoding.key(event.code, pressed: event.pressed)))
                previous = event.atMilliseconds
            }
            return rows
        }
    }

    fileprivate struct Row: Sendable {
        let bytes: Data
        let record: MacroRecord
        let sourceIndex: Int?

        init(_ bytes: Data, sourceIndex: Int? = nil) {
            self.bytes = bytes
            record = MacroRecord(Array(bytes)[...])
            self.sourceIndex = sourceIndex
        }

        var edge: (pressed: Bool, opposite: MacroRecord.Action)? {
            switch record.action {
            case .key(let code, let pressed): return (pressed, .key(code: code, pressed: !pressed))
            case .mouseButton(let mask, let pressed): return (pressed, .mouseButton(mask: mask, pressed: !pressed))
            default: return nil
            }
        }

        // The Mac editor compares the neighboring row's value even if its type differs.
        var editorValue: UInt32? {
            switch record.action {
            case .key(let code, _): return UInt32(code)
            case .mouseButton(let mask, _): return MacroRecordEncoding.buttonMasks.first { $0.value == mask }.map { UInt32($0.key) }
            case .delay(let ticks): return ticks
            default: return nil
            }
        }

        var isAction: Bool {
            switch record.action {
            case .key, .mouseButton, .mouseWheel: return true
            case .delay, .unknown: return false
            }
        }
    }

    package static func prepare(backup: Data, edits: Data, profiles: MacroProfileLibrary? = nil) throws -> Self {
        try prepare(bank: macroBank(in: backup), edits: edits, profiles: profiles)
    }

    static func prepare(backup: Data, slot: UInt8, recordedKeys: [RecordedKey], timing: MacroRecordingMode?,
                        milliseconds: UInt16?, profiles: MacroProfileLibrary?) throws -> Self {
        let recording = Recording(timing: timing, milliseconds: milliseconds, events: recordedKeys)
        let edit = Edit(op: .record, row: nil, before: nil, milliseconds: nil, event: nil, recording: recording)
        return try prepare(bank: macroBank(in: backup), recipe: Recipe(slot: slot, edits: [edit]), profiles: profiles)
    }

    private static func macroBank(in backup: Data) throws -> BackedUpRegion {
        let snapshot = try ConfigurationBackup.validated(backup)
        guard let bank = snapshot.regions.first(where: { $0.name == "macros" }) else { throw QKError("配置备份缺少宏区") }
        return bank
    }

    static func prepare(bank: BackedUpRegion, edits: Data, profiles: MacroProfileLibrary? = nil) throws -> Self {
        let recipe: Recipe
        do { recipe = try JSONDecoder().decode(Recipe.self, from: edits) }
        catch { throw QKError("无法解析宏编辑 JSON，需要 slot 及 edits，新增键码和延时须在设备编码范围内") }
        return try prepare(bank: bank, recipe: recipe, profiles: profiles)
    }

    static func prepare(bank: BackedUpRegion, edit: MacroSlotEdit) throws -> Self {
        if case .saved(let editor) = edit { return try editor.prepare(bank: bank) }
        return try prepare(bank: bank, recipe: recipe(for: edit), profiles: nil, matchNearestPress: true)
    }

    private static func recipe(for edit: MacroSlotEdit) throws -> Recipe {
        let slot: UInt8
        let operation: Edit.Operation
        let row: Int?
        let milliseconds: UInt16?
        switch edit {
        case .saved: throw QKError("不能把已完成的宏作为单行动作插入")
        case .recording(let recipe): return try JSONDecoder().decode(Recipe.self, from: recipe)
        case .insert(let target, let before, let event):
            let change = Edit(op: .insert, row: nil, before: before, milliseconds: nil, event: Event(event), recording: nil)
            return Recipe(slot: target, edits: [change])
        case .clear(let target): (slot, operation, row, milliseconds) = (target, .clear, nil, nil)
        case .remove(let target, let position): (slot, operation, row, milliseconds) = (target, .delete, position, nil)
        case .moveUp(let target, let position): (slot, operation, row, milliseconds) = (target, .moveUp, position, nil)
        case .moveDown(let target, let position): (slot, operation, row, milliseconds) = (target, .moveDown, position, nil)
        case .changeDelay(let target, let position, let delay): (slot, operation, row, milliseconds) = (target, .setDelay, position, delay)
        }
        let change = Edit(op: operation, row: row, before: nil, milliseconds: milliseconds, event: nil, recording: nil)
        return Recipe(slot: slot, edits: [change])
    }

    private static func prepare(bank: BackedUpRegion, recipe: Recipe, profiles: MacroProfileLibrary?,
                                matchNearestPress: Bool = false) throws -> Self {
        var editor = try Editor(bank: bank.bytes, slot: recipe.slot)
        try editor.append(recipe, savedTiming: profiles?.recordingTiming(for: recipe.slot), matchNearestPress: matchNearestPress)
        return try editor.prepare(bank: bank)
    }

    package struct Editor: Sendable {
        private let bankBytes: Data
        private let slot: UInt8
        private let original: [Row]
        private var rows: [Row]

        package init(configuration: WiredConfiguration, slot: UInt8) throws {
            try self.init(bank: configuration.macroBankData, slot: slot)
        }

        init(bank: Data, slot: UInt8) throws {
            guard (1...MacroBankFormat.assignableSlots).contains(Int(slot)) else { throw QKError("宏槽须为 1 到 16") }
            self.slot = slot
            bankBytes = bank
            let block = try MacroBankFormat.storedBlocks(in: bank)[slot]
            let raw = Data(block?.dropFirst(MacroBankFormat.headerBytes) ?? Data())
            original = stride(from: 0, to: raw.count, by: 4).enumerated().map { index, offset in
                Row(Data(raw[offset..<(offset + 4)]), sourceIndex: index)
            }
            rows = original
        }

        package func matches(_ configuration: WiredConfiguration) -> Bool {
            bankBytes == configuration.macroBankData
        }

        package var preview: MacroSlot {
            MacroSlot(slot: Int(slot), state: rows.isEmpty ? .empty : .hasRecords,
                      recordCount: rows.count, records: rows.map(\.record))
        }

        package var changed: Bool { !rows.elementsEqual(original) { $0.bytes == $1.bytes } }

        package mutating func append(_ edit: MacroSlotEdit) throws {
            try append(recipe(for: edit), savedTiming: nil, matchNearestPress: true)
        }

        fileprivate mutating func append(_ recipe: Recipe, savedTiming: MacroRecordingTiming?, matchNearestPress: Bool) throws {
            guard slot == recipe.slot else { throw QKError("不能同时编辑多个宏槽") }
            var edited = rows
            for (index, edit) in recipe.edits.enumerated() {
                do { try apply(edit, to: &edited, savedTiming: savedTiming, matchNearestPress: matchNearestPress) }
                catch { throw QKError("宏编辑第 \(index + 1) 步（\(edit.op.rawValue)）失败，\(error)") }
            }
            rows = edited
        }

        fileprivate func prepare(bank: BackedUpRegion) throws -> MacroEditDraft {
            guard bank.bytes == bankBytes else { throw QKError("板上宏已改变，请重新读取键盘") }
            let records = changed ? addDefaultDelays(between: rows) : original.map(\.bytes)
            return MacroEditDraft(slot: slot, rows: rows.map(\.record), deviceRecordCount: records.count,
                insertedDefaultDelays: records.count - rows.count,
                plan: try MacroWritePlan.editRecords([(slot, records)], in: bank))
        }
    }

    private static func apply(_ edit: Edit, to rows: inout [Row], savedTiming: MacroRecordingTiming?, matchNearestPress: Bool) throws {
        func index(_ position: Int?, maximum: Int) throws -> Int {
            guard let position, position >= 1, position <= maximum else { throw QKError("行号超出当前记录范围") }
            return position - 1
        }

        switch edit.op {
        case .insert:
            let insertion = try index(edit.before ?? rows.count + 1, maximum: rows.count + 1)
            guard let event = edit.event else { throw QKError("插入操作需要 event") }
            rows.insert(try event.row(), at: insertion)
        case .setDelay:
            let row = try index(edit.row, maximum: rows.count)
            guard case .delay = rows[row].record.action, let delay = edit.milliseconds else {
                throw QKError("修改延时需要指定已有延时行及 milliseconds")
            }
            rows[row] = Row(MacroRecordEncoding.delay(delay))
        case .delete:
            let row = try index(edit.row, maximum: rows.count)
            delete(row, from: &rows, matchNearestPress: matchNearestPress)
        case .moveUp, .moveDown:
            let row = try index(edit.row, maximum: rows.count)
            let offset = edit.op == .moveUp ? -1 : 1
            let neighboring = row + offset
            guard rows.indices.contains(neighboring) else { return }
            if rows[row].edge?.pressed == (offset > 0), let value = rows[row].editorValue,
               value == rows[neighboring].editorValue { return }
            rows.swapAt(row, neighboring)
        case .clear:
            rows.removeAll()
        case .record:
            guard let recording = edit.recording else { throw QKError("录制转换需要 recording") }
            rows = try recording.rows(using: savedTiming)
        }
    }

    private static func delete(_ index: Int, from rows: inout [Row], matchNearestPress: Bool) {
        if let edge = rows[index].edge {
            let candidates = edge.pressed ? (index + 1)..<rows.count : 0..<index
            let matches: (Int) -> Bool = { rows[$0].record.action == edge.opposite }
            let partner = matchNearestPress && !edge.pressed ? candidates.last(where: matches) : candidates.first(where: matches)
            if let partner {
                rows.remove(at: max(index, partner))
                rows.remove(at: min(index, partner))
                return
            }
        }
        rows.remove(at: index)
    }

    private static func addDefaultDelays(between rows: [Row]) -> [Data] {
        var records: [Data] = []
        var previous: Row?
        for row in rows {
            if let previous, previous.isAction && row.isAction {
                // Keep any originally contiguous records verbatim, including nonstandard slots.
                let originallyAdjacent = previous.sourceIndex.map { row.sourceIndex == $0 + 1 } ?? false
                if !originallyAdjacent { records.append(MacroRecordEncoding.defaultDelay) }
            }
            records.append(row.bytes)
            previous = row
        }
        return records
    }
}
