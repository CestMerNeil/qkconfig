import Foundation
import SQLite3

package enum OfficialLayoutCache {
    package struct Profile: Encodable {
        let id: Int64
        let name: String?
        let keyRows: Int64
    }

    struct MacroSettings: Encodable, Equatable, Sendable {
        var name: String?
        var playTimes: Int32?
        var delayType: Int32?
        var delayTime: Int32?
    }

    package struct MacroProfile: Encodable {
        let slot: UInt8
        let settings: MacroSettings?
        let records: [OfficialLayoutMacro.Record]
    }

    struct ImportBaseline {
        struct Key {
            let keyValue: UInt32
            let layer: UInt8
            let type: Int32
            let value: Int32
        }

        let layoutValue: String?
        let keys: [Key]
        let macros: [OfficialLayoutMacro]?
    }

    struct ResetBaseline {
        let activeKeyRows: Int64
        let otherKeyRows: Int64
        let tables: [String: Int64]
    }

    static func validateResetSnapshot(at url: URL) throws {
        try withSnapshot(at: url) { database in
            let results = try rows(database, "PRAGMA quick_check") { try text($0, column: 0) }
            guard results == ["ok"] else { throw QKError("QK Config 缓存副本未通过 SQLite 完整性检查") }
            let tables = try rows(database, "SELECT name FROM sqlite_schema WHERE type = 'table'") { try text($0, column: 0) }
            let required = ["t_keyprofile", "t_configdata", "t_key_data", "t_macro_data", "t_macrorecord"]
            guard required.allSatisfy({ tables.contains($0) }) else { throw QKError("不是支持的 QK Config 缓存结构") }
            let queries = [
                "SELECT profile_id, name FROM t_keyprofile LIMIT 0",
                "SELECT profile, key, value FROM t_configdata LIMIT 0",
                "SELECT profile, keyvalue, fnlayer, macrovalue, macrodesc FROM t_key_data LIMIT 0",
                "SELECT macro_id, name, play_times, delay_type, delay_time FROM t_macro_data LIMIT 0",
                "SELECT macro_id, record_index, type, desc, value FROM t_macrorecord LIMIT 0"
            ]
            for query in queries {
                let _: [Void] = try rows(database, query) { _ in }
            }
        }
    }

    static func resetBaseline(at url: URL, tables: [String]) throws -> ResetBaseline {
        try withSnapshot(at: url) { database in
            let existing: [String] = try rows(database, "SELECT name FROM sqlite_schema WHERE type = 'table'") { row in
                try text(row, column: 0) ?? ""
            }
            guard existing.contains("t_key_data") else { throw QKError("QK Config 缓存缺少键位表") }
            let active: [Int64] = try rows(database, "SELECT COUNT(*) FROM t_key_data WHERE profile = ?", profileID: 1) { row in
                try integer(row, column: 0, name: "active key count")
            }
            var counts: [String: Int64] = [:]
            for table in tables where existing.contains(table) {
                let count: [Int64] = try rows(database, "SELECT COUNT(*) FROM \"\(table)\"") { row in
                    try integer(row, column: 0, name: table)
                }
                counts[table] = count.first
            }
            guard let active = active.first, let total = counts["t_key_data"] else { throw QKError("无法统计当前键位档") }
            return ResetBaseline(activeKeyRows: active, otherKeyRows: total - active, tables: counts)
        }
    }

    package static func profiles(at url: URL) throws -> [Profile] {
        try withSnapshot(at: url) { try profiles(in: $0) }
    }

    package static func macroProfiles(at url: URL) throws -> [MacroProfile] {
        try withSnapshot(at: url) { database in
            let bySlot = try macroSettings(in: database)
            return try macros(in: database).map { macro in
                MacroProfile(slot: macro.id, settings: bySlot[macro.id], records: macro.records)
            }
        }
    }

    static func macroSettings(at url: URL) throws -> [UInt8: MacroSettings] {
        try withSnapshot(at: url, read: macroSettings(in:))
    }

    private static func macroSettings(in database: OpaquePointer) throws -> [UInt8: MacroSettings] {
        let settings: [(UInt8, MacroSettings)] = try rows(database, """
            SELECT macro_id, name, play_times, delay_type, delay_time
            FROM t_macro_data WHERE macro_id BETWEEN 1 AND 16
            """) { row in
            (try integer(row, column: 0, name: "macro_id"),
             MacroSettings(name: try text(row, column: 1),
                playTimes: try optionalInteger(row, column: 2, name: "play_times"),
                delayType: try optionalInteger(row, column: 3, name: "delay_type"),
                delayTime: try optionalInteger(row, column: 4, name: "delay_time")))
        }
        return try Dictionary(settings, uniquingKeysWith: { _, _ in
            throw QKError("QK Config 缓存的宏设置有重复编号")
        })
    }

    package static func exportXML(at url: URL, profileID: Int64) throws -> Data {
        let layout = try withSnapshot(at: url) { database in
            guard try profiles(in: database).contains(where: { $0.id == profileID }) else {
                throw QKError("QK Config 缓存中没有配置档 \(profileID)")
            }
            let keys = try rows(database, """
                SELECT keyvalue, fnlayer, macrovalue, macrodesc FROM t_key_data
                WHERE profile = ? ORDER BY fnlayer, key_id
                """, profileID: profileID) { row in
                OfficialLayoutKey(keyValue: try integer(row, column: 0, name: "keyvalue"),
                    layer: try integer(row, column: 1, name: "fnlayer"),
                    layoutKeyValue: try integer(row, column: 2, name: "macrovalue"),
                    layoutKeyDescription: try text(row, column: 3) ?? "")
            }

            return OfficialLayout(layoutValue: try layoutValue(in: database, profileID: profileID),
                                  keys: keys, macros: try macros(in: database))
        }
        return try layout.xmlData()
    }

    static func importBaseline(at url: URL) throws -> ImportBaseline {
        try withSnapshot(at: url) { database in
            let keys = try rows(database, """
                SELECT keyvalue, fnlayer, macrotype, macrovalue FROM t_key_data
                WHERE profile = ? ORDER BY fnlayer, key_id
                """, profileID: 1) { row in
                ImportBaseline.Key(keyValue: try integer(row, column: 0, name: "keyvalue"),
                    layer: try integer(row, column: 1, name: "fnlayer"),
                    type: try integer(row, column: 2, name: "macrotype"),
                    value: try integer(row, column: 3, name: "macrovalue"))
            }
            let directory: [Int64] = try rows(database, "SELECT macro_id FROM t_macro_data ORDER BY macro_id") {
                try integer($0, column: 0, name: "macro_id")
            }
            let records = directory == Array(1...16) ? try macros(in: database) : nil
            return ImportBaseline(layoutValue: try layoutValue(in: database, profileID: 1), keys: keys, macros: records)
        }
    }

    private static func layoutValue(in database: OpaquePointer, profileID: Int64) throws -> String? {
        let settings = try rows(database, """
            SELECT DISTINCT value FROM t_configdata WHERE profile = ? AND key = 'keyboard_layout'
            """, profileID: profileID) { try text($0, column: 0) }
        guard settings.count <= 1 else { throw QKError("配置档 \(profileID) 有不同的 keyboard_layout 值") }
        return settings.first ?? nil
    }

    private static func macros(in database: OpaquePointer) throws -> [OfficialLayoutMacro] {
        let records: [(slot: UInt8, record: OfficialLayoutMacro.Record)] = try rows(database, """
            SELECT macro_id, desc, type, value FROM t_macrorecord WHERE macro_id BETWEEN 1 AND 16
            ORDER BY macro_id, record_index, record_id
            """) { row in
            (try integer(row, column: 0, name: "macro_id"),
                OfficialLayoutMacro.Record(description: try text(row, column: 1) ?? "",
                    type: try integer(row, column: 2, name: "type"),
                    value: try integer(row, column: 3, name: "value")))
        }
        let bySlot = Dictionary(grouping: records, by: \.slot)
        return (UInt8(1)...16).map { slot in
            OfficialLayoutMacro(id: slot, records: bySlot[slot, default: []].map(\.record))
        }
    }

    private static func profiles(in database: OpaquePointer) throws -> [Profile] {
        // The client can store a default profile without a row in t_keyprofile.
        try rows(database, """
            WITH profile_ids(id) AS (
                SELECT profile_id FROM t_keyprofile
                UNION SELECT profile FROM t_key_data
                UNION SELECT profile FROM t_configdata WHERE key = 'keyboard_layout'
            ), key_counts(profile, key_rows) AS (
                SELECT profile, COUNT(*) FROM t_key_data GROUP BY profile
            )
            SELECT ids.id, p.name, COALESCE(k.key_rows, 0) FROM profile_ids AS ids
            LEFT JOIN t_keyprofile AS p ON p.profile_id = ids.id
            LEFT JOIN key_counts AS k ON k.profile = ids.id
            WHERE ids.id IS NOT NULL ORDER BY ids.id
            """) { row in
            Profile(id: try integer(row, column: 0, name: "profile"), name: try text(row, column: 1),
                    keyRows: try integer(row, column: 2, name: "keyRows"))
        }
    }

    private static func withSnapshot<T>(at url: URL, read: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil)
        defer { if let handle { sqlite3_close(handle) } }
        guard status == SQLITE_OK, let database = handle else { throw sqliteError(handle, status) }
        // A read transaction keeps the settings, keys and macro records in one snapshot.
        let begin = sqlite3_exec(database, "BEGIN", nil, nil, nil)
        guard begin == SQLITE_OK else { throw sqliteError(database, begin) }
        return try read(database)
    }

    private static func rows<T>(_ database: OpaquePointer, _ sql: String, profileID: Int64? = nil,
                                transform: (OpaquePointer) throws -> T) throws -> [T] {
        var prepared: OpaquePointer?
        let status = sqlite3_prepare_v2(database, sql, -1, &prepared, nil)
        guard status == SQLITE_OK, let statement = prepared else { throw sqliteError(database, status) }
        defer { sqlite3_finalize(statement) }
        if let profileID {
            let binding = sqlite3_bind_int64(statement, 1, profileID)
            guard binding == SQLITE_OK else { throw sqliteError(database, binding) }
        }
        var result: [T] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw sqliteError(database, step) }
            result.append(try transform(statement))
        }
    }

    private static func integer<T: FixedWidthInteger>(_ row: OpaquePointer, column: Int32, name: String) throws -> T {
        guard sqlite3_column_type(row, column) == SQLITE_INTEGER,
              let value = T(exactly: sqlite3_column_int64(row, column)) else {
            throw QKError("QK Config 缓存的 \(name) 不是支持范围内的整数")
        }
        return value
    }

    private static func optionalInteger(_ row: OpaquePointer, column: Int32, name: String) throws -> Int32? {
        if sqlite3_column_type(row, column) == SQLITE_NULL { return nil }
        return try integer(row, column: column, name: name)
    }

    private static func text(_ row: OpaquePointer, column: Int32) throws -> String? {
        let type = sqlite3_column_type(row, column)
        if type == SQLITE_NULL { return nil }
        guard type == SQLITE_TEXT, let data = sqlite3_column_text(row, column),
              let value = String(bytes: UnsafeBufferPointer(start: data, count: Int(sqlite3_column_bytes(row, column))),
                                 encoding: .utf8) else { throw QKError("QK Config 缓存含无效文本") }
        return value
    }

    private static func sqliteError(_ database: OpaquePointer?, _ status: Int32) -> QKError {
        let detail: UnsafePointer<CChar>? = database.flatMap { sqlite3_errmsg($0) } ?? sqlite3_errstr(status)
        let message = detail.map { String(cString: $0) } ?? "未知错误"
        return QKError("无法读取 QK Config 缓存（SQLite \(status) \(message)）")
    }
}
