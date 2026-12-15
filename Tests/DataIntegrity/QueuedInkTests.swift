// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import Foundation
import InkEngine
import NativeDocumentIO
@testable import Persistence
import XCTest

final class QueuedInkTests: XCTestCase {
    private func ink(_ note: Notebook, _ x: Double, page: NotePage? = nil, audio: AudioStamp? = nil) throws -> PendingInk {
        let stroke = try HardPen().stroke([Sample(Point(x, 25), 0), Sample(Point(x + 8, 52), 0.1)], brush: Brush())
        return PendingInk(page: page ?? note.pages[0], stroke: stroke, document: note.id, stamp: audio)
    }

    private func isolated(_ result: QueuedInkResult, line: UInt = #line) {
        guard case .isolated = result else { return XCTFail("Expected isolation, got \(result)", line: line) }
    }

    func testOneBadRowOrInvalidStrokeDoesNotBlockLaterInk() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Mixed")
        let first = try ink(note, 20), bad = try ink(note, 50)
        let last = try ink(note, 70, audio: AudioStamp(clip: UUID(), offsetMS: 17))
        let invalid = PendingInk(page: first.page, stroke: bad.stroke.recording([Sample(Point(0, 0), -1)]),
                                 document: note.id, stamp: nil)
        let collision = PendingInk(page: first.page, stroke: first.stroke.recolored(.blue), document: note.id, stamp: nil)
        let db = try Database(root.appendingPathComponent("notes.sqlite"))
        try db.run("""
            CREATE TRIGGER reject_one BEFORE INSERT ON operations WHEN NEW.id='\(bad.stroke.id.uuidString)'
            BEGIN SELECT RAISE(ABORT,'invalid row'); END
            """)
        let results = try await store.commitQueuedInk([first, bad, invalid, first, collision, last])
        XCTAssertEqual(results.count, 6)
        XCTAssertEqual(results[0], .saved(document: note.id, page: first.page.id, recovered: false, audioDropped: false))
        isolated(results[1])
        isolated(results[2])
        XCTAssertEqual(results[3], .alreadySaved(document: note.id))
        isolated(results[4])
        XCTAssertEqual(results[5], .saved(document: note.id, page: last.page.id, recovered: false, audioDropped: true))
        let snapshot = try await store.snapshot(note.id)
        XCTAssertEqual(snapshot.pages[0].strokes, [first.stroke, last.stroke])
        XCTAssertEqual(snapshot.revision, 2)
        let clock = try await store.structureClock(for: note.id)
        XCTAssertEqual(clock.values.values.reduce(0, +), 2)
        XCTAssertTrue(try db.query("PRAGMA foreign_key_check") { _ in true }.isEmpty)
    }

    func testReplayAfterUndoAndEraseDoesNotRestoreOldInkOrDiscardRedo() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Replay")
        let item = try ink(note, 60)
        _ = try await store.commitQueuedInk([item])
        let data = try PropertyListEncoder().encode(item)
        let replay = try PropertyListDecoder().decode(PendingInk.self, from: data)
        _ = try await store.edit(note, .undo)
        let cold = try NotebookStore(root: root)
        let first = try await cold.commitQueuedInk([replay])
        XCTAssertEqual(first, [.alreadySaved(document: note.id)])
        let empty = try await cold.strokes(on: item.page.id)
        XCTAssertTrue(empty.isEmpty)
        _ = try await cold.edit(note, .redo)
        _ = try await cold.edit(note, .eraseStrokes(page: item.page.id, ids: [item.stroke.id]))
        let second = try await cold.commitQueuedInk([replay])
        XCTAssertEqual(second, first)
        let after = try await cold.snapshot(note.id)
        XCTAssertTrue(after.pages[0].strokes.isEmpty)
        XCTAssertEqual(after.revision, 4)
    }

    func testBurstKeepsIndependentUndoAndFinalCausalStampOnEveryPage() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let blank = try await store.createBlank(title: "Burst")
        let note = try await store.edit(blank, .insert(relativeTo: blank.pages[0].id, side: .after, template: .blank)).notebook
        let initial = try await store.structureClock(for: note.id)
        let a = try (0..<32).map { try ink(note, Double($0) * 5) }
        let b = try (0..<18).map { try ink(note, Double($0) * 6, page: note.pages[1]) }
        let items = a + b
        let results = try await store.commitQueuedInk(items)
        XCTAssertEqual(results.count, items.count)
        let state = try await store.mergeState(for: note.id)
        let snapshot = try await store.snapshot(note.id)
        XCTAssertEqual(snapshot.revision, 1 + items.count)
        let start = initial.values.values.reduce(0, +)
        for (i, strokes) in [a, b].enumerated() {
            let current = snapshot.pages[i]
            XCTAssertEqual(current.strokes, strokes.map(\.stroke))
            let hash = try await store.structureContentHash(current)
            let record = try XCTUnwrap(state.pages[current.page.id.uuidString])
            XCTAssertEqual(record.content.display, hash)
            XCTAssertEqual(record.content.candidates.first?.dot.seq, start + (i == 0 ? a.count : items.count))
        }
        _ = try await store.edit(note, .undo)
        let remaining = try await store.strokes(on: note.pages[1].id)
        XCTAssertEqual(remaining, b.dropLast().map(\.stroke))
    }

    func testDeletedPageRecoversToOneNamedSheetAcrossRestartAndUndo() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root.appendingPathComponent("Library"))
        let blank = try await store.createBlank(title: "Recovery")
        let full = try await store.edit(blank, .insert(relativeTo: blank.pages[0].id, side: .after, template: .grid)).notebook
        let removed = full.pages[1]
        let first = try ink(full, 20, page: removed), next = try ink(full, 35, page: removed)
        let file = try await store.createWorkingFile(full.id, in: root.appendingPathComponent("Files"))
        let previous = try NotebookFilePackage.verifiedDigest(file)
        _ = try await store.edit(full, .deletePages([removed.id]))
        let result = try await store.commitQueuedInk([first])
        guard case .saved(full.id, let id, true, false) = result.first else { return XCTFail("Missing recovery page") }
        XCTAssertNotEqual(id, removed.id)
        let cold = try NotebookStore(root: store.root)
        let restored = try await cold.commitQueuedInk([first, next])
        XCTAssertEqual(restored, [.alreadySaved(document: full.id), .saved(document: full.id, page: id, recovered: true, audioDropped: false)])
        let snapshot = try await cold.snapshot(full.id)
        XCTAssertEqual(snapshot.document.pages.map(\.id), [blank.pages[0].id, id])
        XCTAssertEqual(snapshot.pages[1].strokes, [first.stroke, next.stroke])
        XCTAssertEqual(snapshot.pages[1].page.bookmarks?.first?.title, String(localized: "恢复页"))
        let state = try await cold.mergeState(for: full.id)
        XCTAssertEqual(state.pages[id.uuidString]?.isLive, true)
        XCTAssertEqual(state.pages[removed.id.uuidString]?.isLive, false)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), previous)
        try await cold.saveWorkingFile(full.id)
        let fresh = try NotebookStore(root: root.appendingPathComponent("Fresh"))
        _ = try await fresh.openWorkingFile(file) { _ in [] }
        let published = try await fresh.snapshot(full.id)
        XCTAssertEqual(published.pages, snapshot.pages)
        var book = snapshot.document
        for _ in 0..<3 { book = try await cold.edit(book, .undo).notebook }
        XCTAssertEqual(book.pages, blank.pages)
        for _ in 0..<3 { book = try await cold.edit(book, .redo).notebook }
        let redone = try await cold.snapshot(full.id)
        XCTAssertEqual(redone.pages, snapshot.pages)
    }

    func testTrashedNotebookWaitsAndMissingNotebookIsIsolated() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let trash = try await store.createBlank(title: "Trash"), live = try await store.createBlank(title: "Live")
        let waiting = try ink(trash, 12), saved = try ink(live, 23)
        let missing = PendingInk(page: waiting.page, stroke: waiting.stroke, document: UUID(), stamp: nil)
        try await store.perform(.trash(trash.id))
        let results = try await store.commitQueuedInk([missing, waiting, saved])
        isolated(results[0])
        XCTAssertEqual(results[1], .trashed)
        XCTAssertEqual(results[2], .saved(document: live.id, page: saved.page.id, recovered: false, audioDropped: false))
        let untouched = try await store.strokes(on: waiting.page.id)
        XCTAssertTrue(untouched.isEmpty)
        try await store.perform(.restore(trash.id))
        let retry = try await store.commitQueuedInk([waiting])
        XCTAssertEqual(retry, [.saved(document: trash.id, page: waiting.page.id, recovered: false, audioDropped: false)])
    }

    func testTransferredPageFollowsItsOwnerButUnrelatedPageIsRejected() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let a = try await store.createBlank(title: "A"), b = try await store.createBlank(title: "B")
        let pending = try ink(a, 60), unrelated = try ink(a, 80, page: b.pages[0])
        _ = try await store.edit(a, .transferPages([pending.page.id], to: b.id, before: nil))
        let transferred = try await store.mergeState(for: b.id)
        XCTAssertNotNil(transferred.pages[pending.page.id.uuidString]?.order.display)
        let results = try await store.commitQueuedInk([unrelated, pending, pending])
        isolated(results[0])
        XCTAssertEqual(results[1], .saved(document: b.id, page: pending.page.id, recovered: false, audioDropped: false))
        XCTAssertEqual(results[2], .alreadySaved(document: b.id))
        let snapshot = try await store.snapshot(b.id)
        XCTAssertTrue(snapshot.pages[0].strokes.isEmpty)
        XCTAssertEqual(snapshot.pages[1].strokes, [pending.stroke])
    }

    func testWholeTransactionRollbackRemainsRetryable() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Retry")
        let first = try ink(note, 10), last = try ink(note, 20)
        let db = try Database(root.appendingPathComponent("notes.sqlite"))
        try db.run("""
            CREATE TRIGGER fail_all BEFORE INSERT ON operations WHEN NEW.id='\(last.stroke.id.uuidString)'
            BEGIN SELECT RAISE(ROLLBACK,'retry batch'); END
            """)
        do {
            _ = try await store.commitQueuedInk([first, last])
            XCTFail("An aborted transaction must not return success")
        } catch { XCTAssertTrue(error.localizedDescription.contains("retry batch")) }
        let empty = try await store.snapshot(note.id)
        XCTAssertEqual(empty.revision, 0)
        XCTAssertTrue(empty.pages[0].strokes.isEmpty)
        try db.run("DROP TRIGGER fail_all")
        _ = try await store.commitQueuedInk([first, last])
        let final = try await store.snapshot(note.id)
        XCTAssertEqual(final.pages[0].strokes, [first.stroke, last.stroke])
        XCTAssertEqual(final.revision, 2)
    }
}
