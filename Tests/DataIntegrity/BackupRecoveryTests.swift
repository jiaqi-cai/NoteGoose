// SPDX-License-Identifier: MPL-2.0
import CSQLite
import CoreGraphics
import DocumentCore
import Foundation
import InkEngine
import NativeDocumentIO
import PDFEngine
@testable import Persistence
import XCTest

final class BackupRecoveryTests: XCTestCase {
    private let fm = FileManager.default

    private func pen() throws -> Stroke {
        try NativePenModel().stroke([Sample(Point(20,30),0),Sample(Point(40,45),0.12)],brush:Brush())
    }

    private func version(_ url: URL) throws -> Int32 {
        let database = try Database(url,readOnly:true)
        return try XCTUnwrap(database.query("PRAGMA user_version") { sqlite3_column_int($0,0) }.first)
    }

    // Recompute each digest so restore has to validate the content behind a valid envelope.
    private func repack(_ entries:[LibraryArchive.Entry],from directory:URL,to file:URL) throws {
        let files = try entries.map { entry -> (LibraryArchive.Entry,URL) in
            let url = directory.appendingPathComponent(entry.path)
            return (try LibraryArchive.Entry(entry.kind,hash:NotebookStore.hash(url),file:url),url)
        }
        try LibraryArchive.write(files,to:file,progress:nil)
    }

    func testV4FailureRollsBackAndCanBeRetriedWithoutDuplicateInk() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at:root) }
        let store = try NotebookStore(root:root)
        let book = try await store.createBlank(title:"Retry")
        let ink = try pen()
        try await store.append(ink,to:book.pages[0].id)
        let file = root.appendingPathComponent("notes.sqlite")
        let db = try Database(file)
        let original = try XCTUnwrap(db.query("SELECT metadata FROM docs") { Database.data($0) }.first)
        // Model the v4 catalog backfill in isolation. Keep the same malformed row for both attempts.
        try db.transaction {
            try db.run("DROP TABLE library")
            try db.run("DROP TABLE folders")
            try db.run("UPDATE docs SET metadata=x'00'")
            try db.run("PRAGMA user_version=4")
        }
        let before = root.appendingPathComponent("before-v33-from-v4.sqlite")
        for _ in 0..<2 {
            XCTAssertThrowsError(try NotebookStore(root:root))
            XCTAssertEqual(try version(file),4)
            XCTAssertEqual(try version(before),4)
            XCTAssertTrue(try db.query("SELECT 1 FROM sqlite_schema WHERE name IN ('library','folders')") { _ in true }.isEmpty)
        }
        try db.run("UPDATE docs SET metadata=?",[.blob(original)])
        let upgraded = try NotebookStore(root:root)
        XCTAssertEqual(try version(file),33)
        let catalog = try await upgraded.catalog()
        XCTAssertEqual(catalog.entries.map(\.id),[book.id])
        let reopened = try await NotebookStore(root:root).snapshot(book.id)
        XCTAssertEqual(reopened.document,book)
        XCTAssertEqual(reopened.pages[0].strokes,[ink])
        XCTAssertEqual(reopened.revision,1)
    }

    func testBackupRejectsWrongSignatureTruncationAndMissingOriginal() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at:root) }
        let source = try NotebookStore(root:root.appendingPathComponent("library"))
        let original = root.appendingPathComponent("Original.pdf")
        var media = CGRect(x:0,y:0,width:420,height:540)
        let pdf = try XCTUnwrap(CGContext(original as CFURL,mediaBox:&media,nil))
        pdf.beginPDFPage(nil)
        pdf.fill(CGRect(x:20,y:20,width:30,height:30))
        pdf.endPDFPage()
        pdf.closePDF()
        let book = try await source.importPDF(original) { try PDFSource.pages($0) }
        let ink = try pen()
        try await source.append(ink,to:book.pages[0].id)
        let hash = try XCTUnwrap(book.sourceHash)
        let good = root.appendingPathComponent("good.ngbackup")
        try await source.exportLibraryBackup(to:good)
        let bytes = try Data(contentsOf:good)
        let short = root.appendingPathComponent("truncated.ngbackup")
        try bytes.dropLast().write(to:short)
        let incompatible = root.appendingPathComponent("unsupported.ngbackup")
        var altered = bytes
        altered[0] ^= 1
        try altered.write(to:incompatible)
        let missing = root.appendingPathComponent("incomplete.ngbackup")
        let entries = try LibraryArchive.unpack(good,into:root,progress:nil)
        XCTAssertEqual(entries.filter { $0.kind == .pdf }.map(\.hash),[hash])
        try repack(entries.filter { $0.kind != .pdf },from:root,to:missing)
        let destination = root.appendingPathComponent("restored")
        for file in [short,incompatible,missing] {
            do {
                try await NotebookStore.restoreLibraryBackup(file,to:destination)
                XCTFail("Published a damaged library from \(file.lastPathComponent)")
            } catch let error as NoteError { XCTAssertFalse(error.localizedDescription.isEmpty) }
            XCTAssertFalse(fm.fileExists(atPath:destination.path))
        }
        try await NotebookStore.restoreLibraryBackup(good,to:destination)
        let restored = try NotebookStore(root:destination)
        let recovered = try await restored.snapshot(book.id)
        let unchanged = try await source.snapshot(book.id)
        XCTAssertEqual(recovered.document,book)
        XCTAssertEqual(recovered.revision,1)
        XCTAssertEqual(recovered.pages.first?.strokes,[ink])
        XCTAssertEqual(unchanged.document,book)
        XCTAssertEqual(unchanged.revision,1)
        XCTAssertEqual(unchanged.pages,recovered.pages)
        XCTAssertEqual(try NotebookStore.hash(original),hash)
        XCTAssertEqual(try NotebookStore.hash(restored.asset(hash)),hash)
        XCTAssertEqual(try NotebookStore.hash(source.asset(hash)),hash)
    }

    func testRestoreRejectsBrokenPageAndInkReferencesBeforePublishing() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at:root) }
        let source = try NotebookStore(root:root.appendingPathComponent("library"))
        let note = try await source.createBlank(title:"Keep this")
        let ink = try pen()
        try await source.append(ink,to:note.pages[0].id)
        _ = try await source.createBlank(title:"Other")
        let archive = root.appendingPathComponent("good.ngbackup")
        try await source.exportLibraryBackup(to:archive)
        let damaged = [
            "UPDATE pages SET doc=(SELECT id FROM docs WHERE id!=pages.doc LIMIT 1)",
            "DELETE FROM stroke_order",
            "DELETE FROM library",
            "UPDATE strokes SET payload=x'00'",
            "INSERT INTO notebook_versions(id,doc,label,created,revision,pageCount,digest,metadata) SELECT NULL,id,'x',0,0,1,'x',x'00' FROM docs LIMIT 1",
            "INSERT INTO visits(document,sequence) VALUES(NULL,-1)"
        ]
        for (i,sql) in damaged.enumerated() {
            let stage = root.appendingPathComponent("stage-\(i)")
            try fm.createDirectory(at:stage,withIntermediateDirectories:false)
            let entries = try LibraryArchive.unpack(archive,into:stage,progress:nil)
            do {
                let file = sql.contains("INTO visits") ? "reading.sqlite" : "notes.sqlite"
                let db = try Database(stage.appendingPathComponent(file))
                try db.run(sql)
                XCTAssertTrue(try db.query("PRAGMA foreign_key_check") { _ in true }.isEmpty)
            }
            let bad = root.appendingPathComponent("bad-\(i).ngbackup")
            try repack(entries,from:stage,to:bad)
            let destination = root.appendingPathComponent("failed-\(i)")
            do {
                try await NotebookStore.restoreLibraryBackup(bad,to:destination)
                XCTFail("Accepted inconsistent library for \(sql)")
            } catch NoteError.invalid(let reason) { XCTAssertFalse(reason.isEmpty) }
            XCTAssertFalse(fm.fileExists(atPath:destination.path))
        }
        let unchanged = try await source.snapshot(note.id)
        XCTAssertEqual(unchanged.pages[0].strokes,[ink])
        XCTAssertEqual(unchanged.revision,1)
    }

    func testBackupDuringWritesRestoresACommittedPrefix() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at:root) }
        let directory = root.appendingPathComponent("store")
        let store = try NotebookStore(root:directory), writer = try NotebookStore(root:directory)
        let note = try await writer.createBlank(title:"Concurrent edits"), page = note.pages[0].id
        let raw = (0..<128).map { Sample(Point(Double($0),40),Double($0)/100) }
        let template = try HardPen().stroke(raw,brush:Brush())
        try await writer.append(template,to:page)
        let batch = (0..<80).map { _ in template.duplicate() }
        let package = root.appendingPathComponent("live.ngbackup")
        async let backup:Void = store.exportLibraryBackup(to:package)
        for s in batch { try await writer.append(s,to:page) }
        try await backup
        let coldRoot = root.appendingPathComponent("cold")
        try await NotebookStore.restoreLibraryBackup(package,to:coldRoot)
        let state = try await NotebookStore(root:coldRoot).snapshot(note.id)
        // The backup may land at any commit boundary. No gaps, duplicates or partial revisions.
        XCTAssertEqual(state.document,note)
        let rows = try XCTUnwrap(state.pages.first).strokes
        XCTAssertFalse(rows.isEmpty)
        XCTAssertEqual(rows,Array(([template]+batch).prefix(rows.count)))
        XCTAssertEqual(state.revision,rows.count)
        let live = try await writer.snapshot(note.id)
        XCTAssertEqual(live.pages.first?.strokes,[template]+batch)
        XCTAssertEqual(live.revision,batch.count+1)
    }
}
