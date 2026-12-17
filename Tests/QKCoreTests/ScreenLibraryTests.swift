import Foundation
import SQLite3
import Testing
@testable import QKCore

private let testGIF = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEFAAAALAAAAAABAAEAAAICRAEAOw==")!

private func temporaryLibrary(_ test: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try test(directory)
}

private func runSQL(_ sql: String, at location: URL) throws {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    try #require(sqlite3_open(location.path, &db) == SQLITE_OK)
    try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
}

@Test func screenLibraryKeepsGIFBytesAfterTheOriginalIsMovedAndPersistsSelection() throws {
    try temporaryLibrary { directory in
        let db = directory.appendingPathComponent("library.db")
        let source = directory.appendingPathComponent("素材.v2.GIF")
        let library = ScreenLibrary(at: db)
        let initial = try library.list()
        #expect(initial.selectedID == -1 && initial.assets.map(\.id) == [-1, -2])
        let first = try library.preview()
        #expect(first != (try library.preview(-2)))
        #expect(try ScreenAsset.packGIF(first, slot: .one).summary.frames == 5)
        #expect(!FileManager.default.fileExists(atPath: db.path))

        try testGIF.write(to: source)
        let direct = try ScreenAsset.packGIF(at: source, slot: .three)
        let imported = try library.importGIF(at: source)
        let again = try library.importGIF(at: source)
        #expect(imported.selectedID == 1 && again.selectedID == 2 && again.assets.count == 4)
        let entry = try #require(again.assets.last)
        #expect(entry.name == "素材.v2.GIF" && entry.origin == .imported)
        #expect(entry.width == 1 && entry.height == 1 && entry.frames == 1 && entry.byteCount == testGIF.count)
        try FileManager.default.moveItem(at: source, to: directory.appendingPathComponent("moved.gif"))
        let reopened = ScreenLibrary(at: db)
        #expect(try reopened.list().selectedID == 2 && reopened.preview() == testGIF)
        #expect(try ScreenAsset.packGIF(reopened.preview(), slot: .three).bytes == direct.bytes)
        #expect(try reopened.select(1).selectedID == 1 && library.list().selectedID == 1)
        #expect(try library.delete(1).selectedID == -1 && reopened.preview() == first)
        #expect(throws: QKError.self) { try reopened.preview(1) }
        #expect(try reopened.preview(2) == testGIF)
        #expect(throws: QKError.self) { try reopened.delete(-1) }
        #expect(try reopened.list().assets.map(\.id) == [-1, -2, 2])
    }
}

@Test func reopenedAnimationEncodesForAllFourSlotsAndDeletionPreservesSource() throws {
    try temporaryLibrary { directory in
        let db = directory.appendingPathComponent("library.db")
        let source = directory.appendingPathComponent("animation.gif")
        let library = ScreenLibrary(at: db)
        let animation = try library.preview(-1)
        try animation.write(to: source)
        let imported = try library.importGIF(at: source)
        let reopened = ScreenLibrary(at: db)
        #expect(try reopened.list().selectedID == imported.selectedID)
        let preview = try reopened.preview()
        #expect(preview == animation)
        for slot in [ScreenSlot.one, .two, .three, .four] {
            let encoded = try ScreenAsset.packGIF(preview, slot: slot)
            #expect(encoded.summary.destination?.displaySlot == slot.rawValue)
            #expect(encoded.summary.frames == 5)
            #expect(encoded.bytes.first == 5)
        }

        _ = try reopened.delete(imported.selectedID)
        let afterDeletion = ScreenLibrary(at: db)
        #expect(try afterDeletion.list().assets.map(\.id) == [-1, -2])
        #expect(try afterDeletion.list().selectedID == -1)
        #expect(throws: QKError.self) { try afterDeletion.preview(imported.selectedID) }
        #expect(try Data(contentsOf: source) == animation)
    }
}

@Test func screenLibraryRejectsInvalidGIFBeforeCreationAndRefusesForeignDatabases() throws {
    try temporaryLibrary { directory in
        let db = directory.appendingPathComponent("library.db")
        let source = directory.appendingPathComponent("fixture.gif")
        let library = ScreenLibrary(at: db)
        try Data("garbage".utf8).write(to: source)
        #expect(throws: QKError.self) { try library.importGIF(at: source) }
        try testGIF.dropLast(8).write(to: source)
        #expect(throws: QKError.self) { try library.importGIF(at: source) }
        #expect(!FileManager.default.fileExists(atPath: db.path))

        try runSQL("CREATE TABLE t_ledlayer_data (led_id INTEGER PRIMARY KEY, profile INTEGER); INSERT INTO t_ledlayer_data VALUES (1, 1);", at: db)
        let initial = try Data(contentsOf: db)
        try testGIF.write(to: source)
        #expect(throws: QKError.self) { try library.importGIF(at: source) }
        #expect(throws: QKError.self) { try library.list() }
        #expect(try Data(contentsOf: db) == initial)
    }
}

@Test func screenLibraryChecksStoredBytesAndLeavesSelectionWhenAnEditFails() throws {
    try temporaryLibrary { directory in
        let db = directory.appendingPathComponent("library.db")
        let source = directory.appendingPathComponent("fixture.gif")
        let library = ScreenLibrary(at: db)
        try testGIF.write(to: source)
        let added = try library.importGIF(at: source)
        #expect(throws: QKError.self) { try library.select(2) }
        #expect(throws: QKError.self) { try library.delete(2) }
        #expect(try library.list().selectedID == added.selectedID)
        try runSQL("UPDATE assets SET gif = X'010203' WHERE id = 1;", at: db)
        #expect(throws: QKError.self) { try library.preview() }
    }
}

@Test func generatedGIFsReuseExistingSelectionWithoutChangingImportedAssets() throws {
    try temporaryLibrary { directory in
        let location = directory.appendingPathComponent("library.db")
        let source = directory.appendingPathComponent("local.gif")
        let original = ScreenLibrary(at: location)
        try testGIF.write(to: source)
        _ = try original.importGIF(at: source)
        _ = try original.select(-2)

        let app = ScreenLibrary(at: location)
        let snapshot = try app.list()
        #expect(snapshot.selectedID == -2)
        #expect(snapshot.assets.map(\.name) == ["轨道", "电平", "local.gif"])
        #expect(try app.preview() == original.preview(-2))
        #expect(try app.preview(1) == testGIF)
    }
}
