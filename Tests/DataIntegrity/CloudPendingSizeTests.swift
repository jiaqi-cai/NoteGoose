// SPDX-License-Identifier: MPL-2.0
import CSQLite
import DocumentCore
import Foundation
import InkEngine
import NativeDocumentIO
import NativeDocumentReader
@testable import Persistence
import XCTest

final class CloudPendingSizeTests: XCTestCase {
    // Keep several MiB of unique sample data in page objects, with no external
    // media. Bulk import keeps fixture creation independent of append cost.
    private func seed(_ store: NotebookStore, in root: URL) async throws -> (Notebook, URL) {
        let mapping = try PageMapping(crop: PageBox(width: 595, height: 842))
        let pages = (0..<24).map { _ in NotePage(mapping: mapping, sourceIndex: nil) }
        let note = Notebook(title: "Large", sourceHash: nil, pages: pages)
        let content = try pages.enumerated().map { index, page -> CommittedPage in
            let samples = (0..<1024).map { i -> Sample in
                let x = 30 + Double(i) / 2
                let y = 100 + Double(index) * 20 + 8 * sin(Double(i) / 36)
                return Sample(Point(x, y), Double(i) / 120)
            }
            let stroke = try NativePenModel().stroke(samples, brush: Brush(kind: .ballpoint))
            return CommittedPage(page: page, strokes: [stroke])
        }
        let input = root.appendingPathComponent("fixture.ngexport")
        try NativePackage.write(DocumentSnapshot(document: note, revision: 0, pages: content),
                                pdf: { _ in root }, image: { _ in root }, to: input)
        let imported = try await store.importNative(input) { _ in [] }
        let folder = root.appendingPathComponent("com~apple~CloudDocs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = try await store.createWorkingFile(imported.id, in: folder, external: true)
        // Establish page clocks before measuring a single-page incremental save.
        let first = try NativePenModel().stroke([Sample(Point(60, 70), 0)], brush: Brush())
        try await store.append(first, to: imported.pages[0].id)
        try await store.saveWorkingFile(imported.id)
        return (imported, file)
    }

    private func truncate(_ db: Database) throws {
        let busy = try db.query("PRAGMA wal_checkpoint(TRUNCATE)") { sqlite3_column_int($0, 0) }
        XCTAssertEqual(busy, [0])
    }

    private func walBytes(_ database: URL) throws -> Int {
        let wal = URL(fileURLWithPath: database.path + "-wal")
        return try XCTUnwrap(wal.resourceValues(forKeys: [.fileSizeKey]).fileSize)
    }

    func testSinglePageSaveKeepsWholeNotebookOutOfPendingAndWAL() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root.appendingPathComponent("Library"))
        let (note, file) = try await seed(store, in: root)
        let before = try NotebookFilePackage.read(file)
        XCTAssertEqual(before.manifest.version, 16)
        XCTAssertEqual(before.manifest.pageInkClocks?.count, note.pages.count)
        let stroke = try NativePenModel().stroke([Sample(Point(80, 80), 0)], brush: Brush())
        try await store.append(stroke, to: note.pages[1].id)

        let liveURL = store.root.appendingPathComponent("notes.sqlite")
        let live = try Database(liveURL)
        let copyURL = root.appendingPathComponent("inline.sqlite")
        try live.backup(to: copyURL)
        try truncate(live)
        await store.setStructureFault(.afterCommitBeforePublish)
        let start = ContinuousClock.now
        do {
            try await store.saveWorkingFile(note.id)
            XCTFail("Expected interruption after committing pending")
        } catch {
            let fault = await store.structureFault
            XCTAssertNil(fault, error.localizedDescription)
        }
        let commitTime = start.duration(to: .now)
        let currentWAL = try walBytes(liveURL)
        let key = [Value.text(note.id.uuidString)]
        let lengths = try live.query("SELECT length(pending) FROM doc_sync WHERE doc=?", key) {
            Int(sqlite3_column_int64($0, 0))
        }
        let pendingBytes = try XCTUnwrap(lengths.first)
        XCTAssertGreaterThan(pendingBytes, 0)
        XCTAssertGreaterThan(currentWAL, 0)
        let target = try await store.loadPending(for: note.id)
        let generation = try XCTUnwrap(target?.stage)
        let stage = store.root.appendingPathComponent("PendingPublications/" + generation.uuidString)
        let objects = try FileManager.default.contentsOfDirectory(at: NotebookFilePackage.objects(stage),
                                                                  includingPropertiesForKeys: [.fileSizeKey])
        XCTAssertEqual(objects.count, 3, "Only the changed page, its clock, and the new structure should be staged")
        let stageBytes = try (objects + [stage.appendingPathComponent("Manifest.ng")]).reduce(0) {
            $0 + (try NotebookFilePackage.size($1))
        }
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), before.digest)

        // Rebuild the old inline payload from the exact recovered publication,
        // including the structure archive and every per-page clock object.
        try await store.saveWorkingFile(note.id)
        let published = try NotebookFilePackage.read(file)
        XCTAssertNotEqual(published.digest, before.digest)
        let snapshot = try await store.snapshot(note.id)
        let manifest = published.manifest
        XCTAssertEqual(snapshot.revision, manifest.revision)
        let structure = try XCTUnwrap(NotebookFilePackage.readPageStructure(manifest, in: file))
        let clocks = try XCTUnwrap(NotebookFilePackage.readClocks(manifest, in: file))
        let inline = PendingSnapshot(document: snapshot.document, revision: snapshot.revision, pages: snapshot.pages,
                                     audio: snapshot.audio, cues: snapshot.cues, tags: snapshot.tags,
                                     structureData: structure, inkClockPages: clocks, readingPosition: manifest.readingPosition)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let encodeStart = ContinuousClock.now
        let blob = try encoder.encode(inline)
        let encodeTime = encodeStart.duration(to: .now)
        let preflightStart = ContinuousClock.now
        _ = try NotebookFilePackage.write(snapshot, at: root.appendingPathComponent("full-preflight"),
                                          replacing: nil, writer: try XCTUnwrap(manifest.fileWriter),
                                          position: manifest.readingPosition, pdf: { _ in root }, image: { _ in root },
                                          audio: { _ in root }, pageInkClocks: clocks, pageStructure: structure)
        let preflightTime = preflightStart.duration(to: .now)

        // Compare with just the old blob update against an identical SQLite
        // baseline. The live measurement includes the entire merge commit.
        let copy = try Database(copyURL)
        try copy.run("PRAGMA journal_mode=WAL")
        try truncate(copy)
        try copy.run("UPDATE doc_sync SET pending=? WHERE doc=?", [.blob(blob)] + key)
        // Closing the last connection may checkpoint and remove the WAL.
        let inlineWAL = try withExtendedLifetime(copy) { try walBytes(copyURL) }
        print("CloudPendingSize pages=\(note.pages.count) pendingBytes=\(pendingBytes) walBytes=\(currentWAL) stageBytes=\(stageBytes) " +
              "saveThroughCommit=\(commitTime) inlineSnapshotBytes=\(blob.count) inlineWALBytes=\(inlineWAL) " +
              "inlineEncode=\(encodeTime) fullPreflight=\(preflightTime)")
        XCTAssertGreaterThan(blob.count, 2 * 1024 * 1024)
        XCTAssertLessThan(stageBytes, blob.count / 4)
        XCTAssertLessThan(pendingBytes, blob.count / 8)
        XCTAssertLessThan(currentWAL, inlineWAL / 4)
    }
}
