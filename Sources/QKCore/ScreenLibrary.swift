import CryptoKit
import Foundation
import SQLite3

package struct ScreenLibrary: Sendable {
    package struct Entry: Encodable, Equatable, Sendable {
        package enum Origin: String, Encodable, Sendable { case builtIn, imported }

        package let id: Int64
        package let name: String
        package let origin: Origin
        package let width: Int
        package let height: Int
        package let frames: Int
        package let byteCount: Int
        package let sha256: String
    }

    package struct Snapshot: Encodable, Sendable {
        package let selectedID: Int64
        package let assets: [Entry]
    }

    private struct Asset: Sendable {
        let entry: Entry
        let bytes: Data
    }

    private static let firstBuiltInID: Int64 = -1
    private static let applicationID: Int64 = 0x514b3653 // QK6S
    private static let schemaVersion: Int64 = 1
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let builtIns = Result { try makeBuiltIns() }
    private let url: URL

    package init(at url: URL) {
        self.url = url
    }

    package func list() throws -> Snapshot {
        try transaction(writing: false, snapshot)
    }

    package func importGIF(at source: URL) throws -> Snapshot {
        let bytes = try Data(contentsOf: source)
        let gif = try ScreenAsset.localGIFInfo(bytes)
        let digest = SHA256.hash(data: bytes).hex
        return try transaction(writing: true) { db in
            try statement(db, """
                INSERT INTO assets(name, width, height, frames, sha256, gif)
                VALUES (?, ?, ?, ?, ?, ?)
                """) { row in
                try check(sqlite3_bind_text(row, 1, source.lastPathComponent, -1, Self.sqliteTransient), db)
                try check(sqlite3_bind_int64(row, 2, Int64(gif.width)), db)
                try check(sqlite3_bind_int64(row, 3, Int64(gif.height)), db)
                try check(sqlite3_bind_int64(row, 4, Int64(gif.frames)), db)
                try check(sqlite3_bind_text(row, 5, digest, -1, Self.sqliteTransient), db)
                try bytes.withUnsafeBytes { buffer in
                    try check(sqlite3_bind_blob64(row, 6, buffer.baseAddress, UInt64(buffer.count), Self.sqliteTransient), db)
                }
                try stepDone(row, db)
            }
            try updateSelection(sqlite3_last_insert_rowid(db), in: db)
            return try snapshot(db)
        }
    }

    package func select(_ id: Int64) throws -> Snapshot {
        try transaction(writing: true) { db in
            guard try snapshot(db).assets.contains(where: { $0.id == id }) else { throw missing(id) }
            try updateSelection(id, in: db)
            return try snapshot(db)
        }
    }

    package func preview(_ id: Int64? = nil) throws -> Data {
        try transaction(writing: false) { db in
            let assetID = try id ?? snapshot(db).selectedID
            if assetID < 0, let sample = try builtInAssets().first(where: { $0.entry.id == assetID }) { return sample.bytes }
            guard db != nil else { throw missing(assetID) }
            return try statement(db, "SELECT sha256, gif FROM assets WHERE id = ?") { row in
                try check(sqlite3_bind_int64(row, 1, assetID), db)
                guard try hasRow(row, db) else { throw missing(assetID) }
                let count = Int(sqlite3_column_bytes(row, 1))
                guard sqlite3_column_type(row, 1) == SQLITE_BLOB, count > 0,
                      let data = sqlite3_column_blob(row, 1), let digest = sqlite3_column_text(row, 0) else {
                    throw QKError("素材 \(assetID) 的库内数据无法读取")
                }
                let bytes = Data(bytes: data, count: count)
                guard SHA256.hash(data: bytes).hex == String(cString: digest) else {
                    throw QKError("素材 \(assetID) 的 SHA-256 不匹配")
                }
                return bytes
            }
        }
    }

    package func delete(_ id: Int64) throws -> Snapshot {
        guard id > 0 else { throw QKError("内置素材不能删除") }
        return try transaction(writing: true) { db in
            try statement(db, "DELETE FROM assets WHERE id = ?") { row in
                try check(sqlite3_bind_int64(row, 1, id), db)
                try stepDone(row, db)
                guard sqlite3_changes(db) == 1 else { throw missing(id) }
            }
            try updateSelection(Self.firstBuiltInID, in: db)
            return try snapshot(db)
        }
    }

    private func snapshot(_ db: OpaquePointer?) throws -> Snapshot {
        let samples = try builtInAssets().map(\.entry)
        let selection = try selected(in: db)
        guard db != nil else { return Snapshot(selectedID: samples.first?.id ?? 0, assets: samples) }
        let entries = try statement(db, "SELECT id, name, width, height, frames, length(gif), sha256 FROM assets ORDER BY id") { row in
            var entries: [Entry] = []
            while try hasRow(row, db) {
                guard let name = sqlite3_column_text(row, 1), let sha256 = sqlite3_column_text(row, 6) else {
                    throw QKError("素材库缺少名称或 GIF 摘要")
                }
                entries.append(.init(id: sqlite3_column_int64(row, 0), name: String(cString: name), origin: .imported,
                    width: Int(sqlite3_column_int64(row, 2)), height: Int(sqlite3_column_int64(row, 3)),
                    frames: Int(sqlite3_column_int64(row, 4)), byteCount: Int(sqlite3_column_int64(row, 5)),
                    sha256: String(cString: sha256)))
            }
            return entries
        }
        let assets = samples + entries
        if assets.contains(where: { $0.id == selection }) {
            return Snapshot(selectedID: selection, assets: assets)
        }
        guard selection < 0 else { throw QKError("素材库的选中记录不存在") }
        return Snapshot(selectedID: assets.first?.id ?? 0, assets: assets)
    }

    private func selected(in db: OpaquePointer?) throws -> Int64 {
        guard db != nil else { return Self.firstBuiltInID }
        return try scalar(db, "SELECT asset_id FROM selection WHERE singleton = 1")
    }

    private func updateSelection(_ id: Int64, in db: OpaquePointer?) throws {
        try statement(db, "UPDATE selection SET asset_id = ? WHERE singleton = 1") { row in
            try check(sqlite3_bind_int64(row, 1, id), db)
            try stepDone(row, db)
            guard sqlite3_changes(db) == 1 else { throw QKError("素材库缺少选中记录") }
        }
    }

    private func transaction<T>(writing: Bool, _ work: (OpaquePointer?) throws -> T) throws -> T {
        if !writing, !FileManager.default.fileExists(atPath: url.path) { return try work(nil) }
        var handle: OpaquePointer?
        let flags = writing ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READONLY
        let status = sqlite3_open_v2(url.path, &handle, flags, nil)
        defer { if let handle { sqlite3_close(handle) } }
        try check(status, handle)
        guard let db = handle else { throw QKError("无法打开屏幕素材库") }
        try check(sqlite3_busy_timeout(db, 5000), db)
        try execute(writing ? "BEGIN IMMEDIATE" : "BEGIN", db)
        let id = try scalar(db, "PRAGMA application_id")
        let databaseForWork: OpaquePointer?
        if id == Self.applicationID {
            guard try scalar(db, "PRAGMA user_version") == Self.schemaVersion else {
                throw QKError("屏幕素材库版本不受支持")
            }
            databaseForWork = db
        } else {
            guard id == 0, try scalar(db, "PRAGMA user_version") == 0,
                  try scalar(db, "SELECT count(*) FROM sqlite_schema") == 0 else {
                throw QKError("该文件是另一个应用的数据库")
            }
            if writing {
                try execute("""
                    PRAGMA application_id = \(Self.applicationID);
                    PRAGMA user_version = \(Self.schemaVersion);
                    CREATE TABLE assets (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        name TEXT NOT NULL, width INTEGER NOT NULL, height INTEGER NOT NULL,
                        frames INTEGER NOT NULL, sha256 TEXT NOT NULL, gif BLOB NOT NULL
                    );
                    CREATE TABLE selection (singleton INTEGER PRIMARY KEY CHECK (singleton = 1), asset_id INTEGER NOT NULL);
                    INSERT INTO selection VALUES (1, \(Self.firstBuiltInID));
                    """, db)
            }
            databaseForWork = writing ? db : nil
        }
        let result = try work(databaseForWork)
        try execute("COMMIT", db)
        return result
    }

    private func execute(_ sql: String, _ db: OpaquePointer?) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil), db)
    }

    private func statement<T>(_ db: OpaquePointer?, _ sql: String, _ work: (OpaquePointer) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &prepared, nil), db)
        guard let prepared else { throw QKError("无法建立素材库查询") }
        defer { sqlite3_finalize(prepared) }
        return try work(prepared)
    }

    private func hasRow(_ statement: OpaquePointer, _ db: OpaquePointer?) throws -> Bool {
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return false }
        if status == SQLITE_ROW { return true }
        try check(status, db)
        return false
    }

    private func stepDone(_ statement: OpaquePointer, _ db: OpaquePointer?) throws {
        let status = sqlite3_step(statement)
        if status != SQLITE_DONE { try check(status, db) }
    }

    private func scalar(_ db: OpaquePointer?, _ sql: String) throws -> Int64 {
        try statement(db, sql) { row in
            guard try hasRow(row, db) else { throw QKError("素材库缺少必要字段") }
            return sqlite3_column_int64(row, 0)
        }
    }

    private func check(_ status: Int32, _ db: OpaquePointer?) throws {
        guard status == SQLITE_OK else {
            let detail = db.flatMap { sqlite3_errmsg($0) } ?? sqlite3_errstr(status)
            throw QKError("无法操作屏幕素材库（SQLite \(status) \(detail.map { String(cString: $0) } ?? "")）")
        }
    }

    private func missing(_ id: Int64) -> QKError { QKError("素材库没有编号 \(id) 的 GIF") }

    private func builtInAssets() throws -> [Asset] {
        try Self.builtIns.get()
    }

    private static func makeBuiltIns() throws -> [Asset] {
        try [(firstBuiltInID, "轨道"), (-2, "电平")].map { id, name in
            let points = [(62, 22), (100, 49), (85, 94), (39, 94), (24, 49)]
            let frames = points.count
            let layout = try ScreenAsset.Layout(frameCount: frames, slot: nil)
            var bytes = Data(repeating: 0xff, count: layout.paddedBytes)
            bytes[0] = UInt8(frames)
            for frame in 0..<frames {
                bytes[frame + 1] = 65
                let point = points[frame]
                for y in 0..<ScreenAsset.side {
                    for x in 0..<ScreenAsset.side {
                        let dx = x - 62, dy = y - 62
                        let radius = dx * dx + dy * dy
                        let dot = (x - point.0) * (x - point.0) + (y - point.1) * (y - point.1) <= 36
                        let bar = (x - 19) / 18
                        let level = (24..<102).contains(x) && (x - 19) % 18 < 10 &&
                            (96 - 14 * ((frame + bar) % 5 + 1)..<96).contains(y)
                        let color: UInt16 = id == firstBuiltInID ? (dot ? 0xff14 : (1450...1770).contains(radius) ? 0x2536 : 0x0825) :
                            (level ? 0x879b : 0x10a5)
                        let offset = ScreenAsset.headerSize + frame * ScreenAsset.frameBytes + (y * ScreenAsset.side + x) * 2
                        bytes[offset] = UInt8(truncatingIfNeeded: color)
                        bytes[offset + 1] = UInt8(color >> 8)
                    }
                }
            }
            let gif = try ScreenAsset.exportGIF(bytes)
            let entry = Entry(id: id, name: name, origin: .builtIn, width: ScreenAsset.side, height: ScreenAsset.side,
                              frames: frames, byteCount: gif.bytes.count, sha256: gif.summary.gifSHA256)
            return Asset(entry: entry, bytes: gif.bytes)
        }
    }
}
