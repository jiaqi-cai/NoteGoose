// SPDX-License-Identifier: MPL-2.0
import CSQLite
import DocumentCore
import InkEngine
import NativeDocumentIO
@testable import Persistence
import XCTest

final class PageStructureMigrationTests: XCTestCase {
    private func pen(_ x: Double) throws -> Stroke {
        try NativePenModel().stroke([Sample(Point(x, 30), 0), Sample(Point(x + 20, 45), 0.12)], brush: Brush())
    }

    private func version(_ url: URL) throws -> Int32 {
        let database = try Database(url, readOnly: true)
        return try XCTUnwrap(database.query("PRAGMA user_version") { sqlite3_column_int($0, 0) }.first)
    }

    func testV32DatabaseWithPagesInkAndObjectMigratesAndNeverReusesClock() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let note: Notebook
        let original: DocumentSnapshot
        let firstInk = try pen(20)
        let shape = PageShape(kind: .line, start: Point(30, 30), end: Point(90, 60))

        do {
            let store = try NotebookStore(root: root)
            note = try await store.createBlank(title: "Existing v32")
            let page = note.pages[0]
            try await store.append(firstInk, to: page.id)
            let created = try await store.edit(note, .createShape(page: page.id, object: shape))
            original = try await store.snapshot(note.id)
            XCTAssertEqual(created.notebook.id, note.id)
            XCTAssertEqual(original.pages[0].strokes, [firstInk])
            XCTAssertEqual(original.pages[0].shapes, [shape])
        }

        let database = root.appendingPathComponent("notes.sqlite")
        let db = try Database(database)
        XCTAssertEqual(try version(database), 33)
        let oldStrokes = try db.query("SELECT payload FROM strokes ORDER BY id") { Database.data($0) }
        let oldShapes = try db.query("SELECT payload FROM page_shapes ORDER BY id") { Database.data($0) }
        try db.run("DROP TABLE page_sync")
        try db.run("DROP TABLE doc_sync")
        try db.run("PRAGMA user_version=32")
        XCTAssertEqual(try version(database), 32)

        let migrated: DocumentSnapshot
        let replica: String
        do {
            let store = try NotebookStore(root: root)
            XCTAssertEqual(try version(database), 33)
            migrated = try await store.snapshot(note.id)
            XCTAssertEqual(migrated.pages, original.pages)
            XCTAssertEqual(migrated.revision, original.revision)
            let migratedReplica = try await store.structureReplica(for: note.id)
            replica = try XCTUnwrap(migratedReplica)
            let clock = try await store.structureClock(for: note.id)
            XCTAssertTrue(clock.values.isEmpty)

            let counts = try Database(database, readOnly: true).query("""
                SELECT (SELECT count(*) FROM doc_sync),(SELECT count(*) FROM page_sync)
                """) { (Int(sqlite3_column_int64($0,0)), Int(sqlite3_column_int64($0,1))) }.first
            XCTAssertEqual(counts?.0, 1)
            XCTAssertEqual(counts?.1, note.pages.count)
            XCTAssertTrue(try Database(database, readOnly: true).query("SELECT 1 FROM page_sync WHERE page=?",
                                                                      [.text(note.pages[0].id.uuidString)]) { _ in true }.first == true)

            try await store.append(try pen(40), to: note.pages[0].id)
            let after = try await store.structureClock(for: note.id)
            XCTAssertEqual(after.values[replica], 1)
            let afterSnapshot = try await store.snapshot(note.id)
            XCTAssertEqual(afterSnapshot.pages[0].strokes.count, 2)
        }

        do {
            let cold = try NotebookStore(root: root)
            let coldReplica = try await cold.structureReplica(for: note.id)
            XCTAssertEqual(coldReplica, replica)
            let before = try await cold.structureClock(for: note.id)
            XCTAssertEqual(before.values[replica], 1)
            try await cold.append(try pen(60), to: note.pages[0].id)
            let after = try await cold.structureClock(for: note.id)
            XCTAssertEqual(after.values[replica], 2, "the reopened database must continue, not reuse, the clock")
            let final = try await cold.snapshot(note.id)
            XCTAssertEqual(final.pages[0].strokes.count, 3)
            XCTAssertEqual(final.pages[0].shapes, [shape])
        }

        let reopened = try Database(database, readOnly: true)
        let finalStrokes = try reopened.query("SELECT payload FROM strokes ORDER BY id") { Database.data($0) }
        let finalShapes = try reopened.query("SELECT payload FROM page_shapes ORDER BY id") { Database.data($0) }
        for payload in oldStrokes { XCTAssertTrue(finalStrokes.contains(payload)) }
        for payload in oldShapes { XCTAssertTrue(finalShapes.contains(payload)) }
        XCTAssertEqual(try reopened.query("SELECT count(*) FROM page_shapes") { Int(sqlite3_column_int64($0,0)) }.first, 1)
        XCTAssertEqual(try reopened.query("SELECT count(*) FROM strokes") { Int(sqlite3_column_int64($0,0)) }.first, 3)
    }

    func testV32BackupRestoresAfterStructureMigration() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root.appendingPathComponent("library"))
        let book = try await store.createBlank(title: "v32 backup")
        let ink = try pen(20)
        try await store.append(ink, to: book.pages[0].id)
        let archive = root.appendingPathComponent("current.ngbackup")
        try await store.exportLibraryBackup(to: archive)
        let stage = root.appendingPathComponent("stage")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let entries = try LibraryArchive.unpack(archive, into: stage, progress: nil)
        let sql = try Database(stage.appendingPathComponent("notes.sqlite"))
        try sql.run("DROP TABLE page_sync")
        try sql.run("DROP TABLE doc_sync")
        try sql.run("PRAGMA user_version=32")
        let files = try entries.map { entry -> (LibraryArchive.Entry, URL) in
            let url = stage.appendingPathComponent(entry.path)
            return (try LibraryArchive.Entry(entry.kind, hash: NotebookStore.hash(url), file: url), url)
        }
        let old = root.appendingPathComponent("v32.ngbackup")
        try LibraryArchive.write(files, to: old, progress: nil)
        let destination = root.appendingPathComponent("restored")
        try await NotebookStore.restoreLibraryBackup(old, to: destination)
        let reopened = try NotebookStore(root: destination)
        let restored = try await reopened.snapshot(book.id)
        XCTAssertEqual(restored.pages[0].strokes, [ink])
        let db = try Database(destination.appendingPathComponent("notes.sqlite"), readOnly: true)
        XCTAssertEqual(try db.query("PRAGMA user_version") { sqlite3_column_int($0,0) }.first, 33)
    }
}
