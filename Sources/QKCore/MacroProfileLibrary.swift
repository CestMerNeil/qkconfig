import Foundation
import SQLite3

package enum MacroRecordingMode: String, Codable, Sendable {
    case recorded, fixed
    case noDelay = "none"

    init?(delayCode: Int32) {
        switch delayCode {
        case 1: self = .recorded
        case 2: self = .noDelay
        case 3: self = .fixed
        default: return nil
        }
    }

    var delayCode: Int32 {
        switch self {
        case .recorded: 1
        case .noDelay: 2
        case .fixed: 3
        }
    }
}

struct MacroRecordingTiming: Encodable, Equatable, Sendable {
    let mode: MacroRecordingMode
    let milliseconds: UInt16?

    init(_ mode: MacroRecordingMode, milliseconds: UInt16?) throws {
        guard mode != .fixed || milliseconds != nil else { throw QKError("固定间隔需要 milliseconds") }
        self.mode = mode
        self.milliseconds = mode == .fixed ? milliseconds : nil
    }

    func delay(elapsed: UInt64) -> UInt16? {
        switch mode {
        case .recorded: UInt16(min(elapsed, 31_000))
        case .noDelay: nil
        case .fixed: milliseconds
        }
    }
}

package struct MacroProfileLibrary: Sendable {
    package struct Slot: Encodable, Equatable, Sendable {
        package let slot: UInt8
        let settings: OfficialLayoutCache.MacroSettings
        let recording: MacroRecordingTiming?

        package var displayName: String? { settings.name }
        package var timingMode: MacroRecordingMode? { recording?.mode }
        package var intervalMilliseconds: UInt16? { recording?.milliseconds }

        init(slot: UInt8, settings: OfficialLayoutCache.MacroSettings) {
            self.slot = slot
            self.settings = settings
            let milliseconds = settings.delayTime.flatMap { UInt16(exactly: $0) }
            recording = settings.delayType.flatMap(MacroRecordingMode.init(delayCode:)).flatMap {
                try? MacroRecordingTiming($0, milliseconds: milliseconds)
            }
        }
    }

    private typealias Settings = OfficialLayoutCache.MacroSettings
    private enum ReadSnapshot<Value> {
        case value(Value)
        case needsRollback
    }

    private static let defaults = Settings(name: nil, playTimes: 1, delayType: 1, delayTime: 0)
    private static let applicationID = 0x514b364d // QK6M
    private static let schemaVersion = 1
    private static let rollbackRequired = SQLITE_READONLY | (3 << 8) // SQLITE_READONLY_ROLLBACK
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let url: URL

    package init(at url: URL) { self.url = url }

    package func list() throws -> [Slot] {
        guard FileManager.default.fileExists(atPath: url.path) else { return snapshot([:]) }
        switch try readOnlySnapshot(readSlots) {
        case .value(let slots): return slots
        case .needsRollback:
            return try withConnection(flags: SQLITE_OPEN_READWRITE, requiringOwnedHeader: true) { db in
                try readTransaction(db, readSlots)
            }
        }
    }

    package func importQKConfig(at source: URL) throws -> [Slot] {
        let imported = try OfficialLayoutCache.macroSettings(at: source)
        return try write { db in
            for (slot, value) in imported.sorted(by: { $0.key < $1.key }) {
                try save(value, for: slot, in: db)
            }
            return try snapshot(settings(in: db))
        }
    }

    package func rename(slot: UInt8, to name: String) throws -> Slot {
        try update(slot) { $0.name = name }
    }

    package func setTiming(slot: UInt8, mode: MacroRecordingMode, milliseconds: UInt16?) throws -> Slot {
        guard mode == .fixed || milliseconds == nil else { throw QKError("只有固定间隔接受毫秒值") }
        let timing = try MacroRecordingTiming(mode, milliseconds: milliseconds)
        return try update(slot) { settings in
            settings.playTimes = 1
            settings.delayType = timing.mode.delayCode
            settings.delayTime = Int32(timing.milliseconds ?? 10)
        }
    }

    func recordingTiming(for slot: UInt8) throws -> MacroRecordingTiming? {
        try list().first { $0.slot == slot }?.recording
    }

    private func snapshot(_ values: [UInt8: Settings]) -> [Slot] {
        (1...UInt8(MacroBankFormat.assignableSlots)).map { Slot(slot: $0, settings: values[$0] ?? Self.defaults) }
    }

    private func readSlots(_ db: OpaquePointer, initialized: Bool) throws -> [Slot] {
        let values = initialized ? try settings(in: db) : [:]
        return snapshot(values)
    }

    private func update(_ slot: UInt8, _ change: (inout Settings) -> Void) throws -> Slot {
        guard (1...MacroBankFormat.assignableSlots).contains(Int(slot)) else { throw QKError("宏槽须为 1 到 16") }
        return try write { db in
            var value = try settings(in: db)[slot] ?? Self.defaults
            change(&value)
            try save(value, for: slot, in: db)
            return Slot(slot: slot, settings: value)
        }
    }

    private func settings(in db: OpaquePointer) throws -> [UInt8: Settings] {
        try statement(db, "SELECT slot, name, play_times, delay_type, delay_time FROM macro_profiles") { row in
            var values: [UInt8: Settings] = [:]
            while try hasRow(row, db) {
                guard let slot = UInt8(exactly: sqlite3_column_int64(row, 0)),
                      (1...MacroBankFormat.assignableSlots).contains(Int(slot)), values[slot] == nil else {
                    throw QKError("宏档案包含无效或重复的槽号")
                }
                let name: String?
                if sqlite3_column_type(row, 1) == SQLITE_NULL {
                    name = nil
                } else {
                    let count = Int(sqlite3_column_bytes(row, 1))
                    guard sqlite3_column_type(row, 1) == SQLITE_TEXT, let data = sqlite3_column_text(row, 1),
                          let decoded = String(bytes: UnsafeBufferPointer(start: data, count: count), encoding: .utf8) else {
                        throw QKError("宏档案包含无效名称")
                    }
                    name = decoded
                }
                func integer(_ column: Int32) throws -> Int32? {
                    if sqlite3_column_type(row, column) == SQLITE_NULL { return nil }
                    guard sqlite3_column_type(row, column) == SQLITE_INTEGER,
                          let value = Int32(exactly: sqlite3_column_int64(row, column)) else {
                        throw QKError("宏档案包含无效的录制设置")
                    }
                    return value
                }
                values[slot] = try Settings(name: name, playTimes: integer(2), delayType: integer(3), delayTime: integer(4))
            }
            return values
        }
    }

    private func save(_ value: Settings, for slot: UInt8, in db: OpaquePointer) throws {
        try statement(db, """
            INSERT INTO macro_profiles (slot, name, play_times, delay_type, delay_time) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(slot) DO UPDATE SET name = excluded.name, play_times = excluded.play_times,
                delay_type = excluded.delay_type, delay_time = excluded.delay_time
            """) { row in
            try check(sqlite3_bind_int(row, 1, Int32(slot)), db)
            if let name = value.name {
                let status = name.withCString {
                    sqlite3_bind_text64(row, 2, $0, UInt64(name.utf8.count), Self.transient, UInt8(SQLITE_UTF8))
                }
                try check(status, db)
            } else {
                try check(sqlite3_bind_null(row, 2), db)
            }
            for (index, optional) in [value.playTimes, value.delayType, value.delayTime].enumerated() {
                let column = Int32(index + 3)
                let status = optional.map { sqlite3_bind_int(row, column, $0) } ?? sqlite3_bind_null(row, column)
                try check(status, db)
            }
            let status = sqlite3_step(row)
            if status != SQLITE_DONE { try check(status, db) }
        }
    }

    private func write<T>(_ work: (OpaquePointer) throws -> T) throws -> T {
        var needsRollback = false
        if FileManager.default.fileExists(atPath: url.path) {
            // Reject an official cache or another application's database through a read-only handle.
            if case .needsRollback = try readOnlySnapshot({ _, _ in () }) { needsRollback = true }
        }
        let flags = needsRollback ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        return try withConnection(flags: flags, requiringOwnedHeader: needsRollback) { db in
            try execute("BEGIN IMMEDIATE", db)
            if !(try isInitialized(db)) {
                try execute("""
                    PRAGMA application_id = \(Self.applicationID);
                    PRAGMA user_version = \(Self.schemaVersion);
                    CREATE TABLE macro_profiles (
                        slot INTEGER PRIMARY KEY CHECK (slot BETWEEN 1 AND 16), name TEXT,
                        play_times INTEGER, delay_type INTEGER, delay_time INTEGER
                    ) STRICT;
                    """, db)
            }
            let result = try work(db)
            try execute("COMMIT", db)
            return result
        }
    }

    private func readOnlySnapshot<T>(_ work: (OpaquePointer, Bool) throws -> T) throws -> ReadSnapshot<T> {
        try withConnection(flags: SQLITE_OPEN_READONLY) { db in
            do { return .value(try readTransaction(db, work)) }
            catch {
                guard sqlite3_extended_errcode(db) == Self.rollbackRequired, hasOwnedHeader(db) else { throw error }
                return .needsRollback
            }
        }
    }

    private func readTransaction<T>(_ db: OpaquePointer, _ work: (OpaquePointer, Bool) throws -> T) throws -> T {
        try execute("BEGIN", db)
        return try work(db, isInitialized(db))
    }

    private func withConnection<T>(flags: Int32, requiringOwnedHeader: Bool = false,
                                   _ work: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &db, flags, nil)
        defer { if let db { sqlite3_close(db) } }
        try check(status, db)
        guard let db else { throw QKError("无法打开本机宏档案") }
        try check(sqlite3_busy_timeout(db, 5000), db)
        if requiringOwnedHeader, !hasOwnedHeader(db) { throw QKError("宏档案标识在恢复前发生变化") }
        return try work(db)
    }

    private func hasOwnedHeader(_ db: OpaquePointer) -> Bool {
        // Read from SQLite's existing file handle. Closing a separate descriptor
        // for the same file could release SQLite's POSIX locks in this process.
        var file: UnsafeMutablePointer<sqlite3_file>?
        guard sqlite3_file_control(db, "main", SQLITE_FCNTL_FILE_POINTER, &file) == SQLITE_OK,
              let file, let read = file.pointee.pMethods?.pointee.xRead else { return false }
        var header = [UInt8](repeating: 0, count: 100)
        let status = header.withUnsafeMutableBytes { read(file, $0.baseAddress, Int32($0.count), 0) }
        guard status == SQLITE_OK, header.starts(with: "SQLite format 3\0".utf8) else { return false }
        func bigEndianWord(at offset: Int) -> Int {
            header[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        return bigEndianWord(at: 68) == Self.applicationID && bigEndianWord(at: 60) == Self.schemaVersion
    }

    private func isInitialized(_ db: OpaquePointer) throws -> Bool {
        let id = try scalar("PRAGMA application_id", db)
        let version = try scalar("PRAGMA user_version", db)
        if id == Self.applicationID {
            guard version == Self.schemaVersion else { throw QKError("本机宏档案版本不受支持") }
            return true
        }
        guard id == 0, version == 0, try scalar("SELECT count(*) FROM sqlite_schema", db) == 0 else {
            throw QKError("该文件属于其他应用，不能用作本机宏档案")
        }
        return false
    }

    private func scalar(_ sql: String, _ db: OpaquePointer) throws -> Int {
        try statement(db, sql) { row in
            guard try hasRow(row, db) else { throw QKError("本机宏档案缺少必要字段") }
            return Int(sqlite3_column_int64(row, 0))
        }
    }

    private func statement<T>(_ db: OpaquePointer, _ sql: String, _ work: (OpaquePointer) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &prepared, nil), db)
        guard let prepared else { throw QKError("无法建立本机宏档案查询") }
        defer { sqlite3_finalize(prepared) }
        return try work(prepared)
    }

    private func hasRow(_ row: OpaquePointer, _ db: OpaquePointer) throws -> Bool {
        let status = sqlite3_step(row)
        if status == SQLITE_ROW { return true }
        if status != SQLITE_DONE { try check(status, db) }
        return false
    }

    private func execute(_ sql: String, _ db: OpaquePointer) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil), db)
    }

    private func check(_ status: Int32, _ db: OpaquePointer?) throws {
        guard status == SQLITE_OK else {
            let detail = db.flatMap { sqlite3_errmsg($0) } ?? sqlite3_errstr(status)
            throw QKError("无法操作本机宏档案（SQLite \(status) \(detail.map { String(cString: $0) } ?? "")）")
        }
    }
}
