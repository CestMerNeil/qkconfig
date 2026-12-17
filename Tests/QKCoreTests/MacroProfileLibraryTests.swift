import Foundation
import SQLite3
import Testing
@testable import QKCore

private func profileTestDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qk-macro-profiles-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    return dir
}

private func createMetadataCache(at url: URL) throws {
    var handle: OpaquePointer?
    let open = sqlite3_open(url.path, &handle)
    defer { if let handle { sqlite3_close(handle) } }
    guard open == SQLITE_OK, let db = handle else { throw QKError("无法创建测试缓存") }
    let result = sqlite3_exec(db, """
        CREATE TABLE t_macro_data (macro_id INTEGER, name TEXT, play_times INTEGER, delay_type INTEGER, delay_time INTEGER);
        INSERT INTO t_macro_data VALUES (1, '例子''🌙', 4, 3, 17), (2, NULL, NULL, 99, -1), (3, '', 1, 3, 65536);
        """, nil, nil, nil)
    guard result == SQLITE_OK else { throw QKError("无法写入测试缓存") }
}

private func copyInterruptedTransaction(from source: URL, to interrupted: URL, update: String) throws {
    var handle: OpaquePointer?
    let open = sqlite3_open_v2(source.path, &handle, SQLITE_OPEN_READWRITE, nil)
    defer { if let handle { sqlite3_close(handle) } }
    guard open == SQLITE_OK, let db = handle else { throw QKError("无法打开中断测试档案") }
    let result = sqlite3_exec(db, """
        PRAGMA journal_mode = DELETE;
        PRAGMA synchronous = FULL;
        PRAGMA cache_size = 2;
        BEGIN IMMEDIATE;
        \(update)
        """, nil, nil, nil)
    guard result == SQLITE_OK, sqlite3_changes(db) == 1, sqlite3_db_cacheflush(db) == SQLITE_OK else {
        throw QKError("无法在测试档案中留下未提交的页")
    }
    // Copy in another process so its file descriptors cannot release SQLite's locks here.
    for suffix in ["", "-journal"] {
        let copy = Process()
        copy.executableURL = URL(fileURLWithPath: "/bin/cp")
        copy.arguments = [source.path + suffix, interrupted.path + suffix]
        try copy.run()
        copy.waitUntilExit()
        guard copy.terminationStatus == 0 else { throw QKError("无法复制未提交测试档案") }
    }
}

private func makeInterruptedLocalProfile(at url: URL) throws {
    let source = url.deletingLastPathComponent().appendingPathComponent("reference.db")
    let completed = MacroProfileLibrary(at: source)
    _ = try completed.rename(slot: 1, to: "已保存名称")
    _ = try completed.setTiming(slot: 1, mode: .fixed, milliseconds: 25)
    try copyInterruptedTransaction(from: source, to: url, update: """
        UPDATE macro_profiles SET name = hex(zeroblob(65536)), delay_time = 999 WHERE slot = 1;
        """)
}

@Test func macroProfilesPersistNameAndTimingIndependently() throws {
    let dir = try profileTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("macros.db")
    let library = MacroProfileLibrary(at: file)
    let defaults = try library.list()
    #expect(defaults.map(\.slot) == Array(1...16))
    #expect(defaults.allSatisfy { $0.settings.name == nil && $0.recording?.mode == .recorded })
    #expect(!FileManager.default.fileExists(atPath: file.path))

    let name = "备份'🌙\u{0}结尾"
    #expect(try library.rename(slot: 16, to: name).settings.name == name)
    let reopened = MacroProfileLibrary(at: file)
    let fixed = try reopened.setTiming(slot: 16, mode: .fixed, milliseconds: 0)
    #expect(fixed.settings.name == name)
    #expect(fixed.settings.delayType == 3 && fixed.settings.delayTime == 0 && fixed.settings.playTimes == 1)
    #expect(fixed.recording?.milliseconds == 0)
    let none = try library.setTiming(slot: 16, mode: .noDelay, milliseconds: nil)
    #expect(none.recording?.mode == .noDelay && none.settings.delayTime == 10)
    #expect(try reopened.list().dropLast() == defaults.dropLast())

    #expect(throws: QKError.self) { try reopened.setTiming(slot: 16, mode: .fixed, milliseconds: nil) }
    #expect(throws: QKError.self) { try reopened.setTiming(slot: 16, mode: .recorded, milliseconds: 7) }
    #expect(throws: QKError.self) { try reopened.rename(slot: 0, to: "invalid") }
    #expect(try reopened.list().last == none)
}

@Test func macroProfileImportKeepsRawMetadataAndLeavesForeignDatabaseIntact() throws {
    let dir = try profileTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let source = dir.appendingPathComponent("qk65v2.db")
    try createMetadataCache(at: source)
    let sourceBytes = try Data(contentsOf: source)
    let library = MacroProfileLibrary(at: dir.appendingPathComponent("macros.db"))
    let existing = try library.rename(slot: 16, to: "本机记录")

    let merged = try library.importQKConfig(at: source)
    #expect(merged[0].settings.name == "例子'🌙" && merged[0].settings.playTimes == 4)
    #expect(merged[0].recording?.mode == .fixed && merged[0].recording?.milliseconds == 17)
    #expect(merged[1].recording == nil && merged[1].settings.delayType == 99 && merged[1].settings.delayTime == -1)
    #expect(merged[2].recording == nil && merged[2].settings.name == "" && merged[2].settings.delayTime == 65536)
    #expect(merged[15] == existing)
    #expect(try library.importQKConfig(at: source) == merged)

    let foreign = MacroProfileLibrary(at: source)
    #expect(throws: QKError.self) { try foreign.rename(slot: 1, to: "attempt") }
    #expect(throws: QKError.self) { try foreign.importQKConfig(at: source) }
    #expect(try Data(contentsOf: source) == sourceBytes)
}

@Test func macroProfilesReadTheLastCommittedValuesAfterAnInterruptedSave() throws {
    let dir = try profileTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("macros.db")
    try makeInterruptedLocalProfile(at: file)
    #expect(FileManager.default.fileExists(atPath: file.path + "-journal"))
    let library = MacroProfileLibrary(at: file)
    let first = try #require(library.list().first)
    #expect(first.settings.name == "已保存名称" && first.recording?.milliseconds == 25)
    #expect(try library.list().first == first)
    #expect(!FileManager.default.fileExists(atPath: file.path + "-journal"))
}

@Test func macroProfilesLeaveForeignDatabaseAndPendingJournalInPlace() throws {
    let dir = try profileTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let cache = dir.appendingPathComponent("cache.db")
    try createMetadataCache(at: cache)
    let file = dir.appendingPathComponent("foreign.db")
    try copyInterruptedTransaction(from: cache, to: file, update: """
        UPDATE t_macro_data SET name = hex(zeroblob(65536)), delay_time = 999 WHERE macro_id = 1;
        """)
    let journal = URL(fileURLWithPath: file.path + "-journal")
    let foreign = MacroProfileLibrary(at: file)
    let saved = try Data(contentsOf: file)
    let pending = try Data(contentsOf: journal)
    #expect(throws: QKError.self) { try foreign.list() }
    #expect(throws: QKError.self) { try foreign.rename(slot: 1, to: "本机名称") }
    #expect(try Data(contentsOf: file) == saved)
    #expect(try Data(contentsOf: journal) == pending)
}

@Test(arguments: [false, true])
func concurrentUpdatesKeepBothNameAndRecordingOfTheSameSlot(afterInterruption: Bool) async throws {
    let dir = try profileTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("macros.db")
    if afterInterruption { try makeInterruptedLocalProfile(at: file) }
    let library = MacroProfileLibrary(at: file)
    async let name = library.rename(slot: 1, to: "同槽编辑")
    async let timing = library.setTiming(slot: 1, mode: .fixed, milliseconds: 17)
    _ = try await (name, timing)
    let result = try #require(library.list().first)
    #expect(result.settings.name == "同槽编辑" && result.recording?.milliseconds == 17)
}

@Test func macroDraftUsesTheRecipeSlotsSavedTimingAndAllowsAnExplicitOverride() throws {
    let dir = try profileTestDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let library = MacroProfileLibrary(at: dir.appendingPathComponent("macros.db"))
    _ = try library.setTiming(slot: 1, mode: .noDelay, milliseconds: nil)
    _ = try library.setTiming(slot: 16, mode: .fixed, milliseconds: 77)
    let bytes = Data(count: MacroBankFormat.bankBytes)
    let region = BackedUpRegion(name: "macros", flashAddress: 0xa000, page: .init(bytes: bytes, accumulator: 0))
    let implicit = Data("""
        {"slot":16,"edits":[{"op":"record","recording":{"events":[
          {"atMilliseconds":100,"code":4,"pressed":true},{"atMilliseconds":137,"code":4,"pressed":false}
        ]}}]}
        """.utf8)
    let explicit = Data("""
        {"slot":16,"edits":[{"op":"record","recording":{"timing":"recorded","events":[
          {"atMilliseconds":100,"code":4,"pressed":true},{"atMilliseconds":137,"code":4,"pressed":false}
        ]}}]}
        """.utf8)
    let fixedDraft = try MacroEditDraft.prepare(bank: region, edits: implicit, profiles: library)
    let variableDraft = try MacroEditDraft.prepare(bank: region, edits: explicit, profiles: library)
    #expect(fixedDraft.rows.map(\.action) == [.key(code: 4, pressed: true), .delay(ticks: 77), .key(code: 4, pressed: false)])
    #expect(variableDraft.rows.map(\.action) == [.key(code: 4, pressed: true), .delay(ticks: 37), .key(code: 4, pressed: false)])
    #expect(throws: QKError.self) { try MacroEditDraft.prepare(bank: region, edits: implicit) }
}
