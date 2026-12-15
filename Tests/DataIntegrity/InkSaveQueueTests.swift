// SPDX-License-Identifier: MPL-2.0
import CSQLite
import DocumentCore
import Foundation
import InkEngine
@testable import InkSaving
import NativeDocumentIO
@testable import Persistence
import XCTest

private actor SaveGate {
    var attempts = 0
    var isOpen = false
    var delays: [Duration] = []
    func open() { isOpen = true }
    func enter() -> Bool {
        attempts += 1
        return isOpen
    }
    func pause(_ delay: Duration) async throws {
        delays.append(delay)
        try await Task.sleep(for: .milliseconds(15))
    }
    func waitForRelease() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !isOpen {
            if ContinuousClock.now > deadline { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

@MainActor
final class InkSaveQueueTests: XCTestCase {
    private func makeInk(_ note: Notebook, _ x: Double) throws -> PendingInk {
        let stroke = try HardPen().stroke([Sample(Point(x, 20), 0), Sample(Point(x + 10, 30), 0.1)], brush: Brush())
        return PendingInk(page: note.pages[0], stroke: stroke, document: note.id, stamp: nil)
    }

    private func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while try await !condition() {
            if ContinuousClock.now > deadline {
                XCTFail("Background save did not make progress")
                throw CocoaError(.fileWriteUnknown)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func publisher(_ gate: SaveGate? = nil) -> InkPublicationQueue {
        InkPublicationQueue { _ in
            if let gate, await !gate.enter() { try await gate.waitForRelease() }
            return .init(pages: [], structureChanged: false, unpublished: false)
        }
    }

    func testSuspendedFilePublicationDoesNotBlockAnotherCommitAndCoalescesRequests() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Slow provider")
        let gate = SaveGate(), journal = InkJournal(root: root)
        let queue = InkSaveQueue(journal: journal, files: publisher(gate),
                                 commit: { try await store.commitQueuedInk($0) })
        let first = try makeInk(note, 10), second = try makeInk(note, 30)
        queue.enqueue(first)
        try await eventually { await gate.attempts == 1 }
        queue.enqueue(second)
        await queue.flush()
        XCTAssertEqual(queue.unsaved, 0)
        let strokes = try await store.strokes(on: first.page.id)
        XCTAssertEqual(strokes.map(\.id), [first.stroke.id, second.stroke.id])
        let logged = try await journal.read(after: 0, limit: 10).records
        XCTAssertTrue(logged.isEmpty)
        XCTAssertTrue(queue.files.pending.contains(note.id))
        for _ in 0..<12 { queue.files.request(note.id) }
        await gate.open()
        await queue.files.waitForCurrentAttempts()
        let attempts = await gate.attempts
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(queue.files.pending.isEmpty)
    }

    func testAutomaticRetryWithoutInputAfterDatabaseFailures() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Backoff")
        let journal = InkJournal(root: root), gate = SaveGate()
        let queue = InkSaveQueue(journal: journal, files: publisher(), commit: { items in
            if await !gate.enter() { throw CocoaError(.fileWriteOutOfSpace) }
            return try await store.commitQueuedInk(items)
        }, pause: { try await gate.pause($0) })
        let one = try makeInk(note, 15), two = try makeInk(note, 25)
        queue.enqueue(one)
        try await eventually { await gate.attempts > 0 }
        queue.enqueue(two)
        try await eventually { try await journal.read(after: 0, limit: 10).records.count == 2 }
        try await eventually { await gate.delays.count >= 2 }
        let delays = await gate.delays
        XCTAssertEqual(Array(delays.prefix(2)), [.seconds(1), .seconds(2)])
        XCTAssertFalse(queue.storageFull, "Both strokes have already reached the journal")
        XCTAssertEqual(queue.queuedInk(on: one.page.id).count, 2)
        await gate.open()
        try await eventually { queue.unsaved == 0 }
        await queue.flush()
        let strokes = try await store.strokes(on: one.page.id)
        XCTAssertEqual(strokes.map(\.id), [one.stroke.id, two.stroke.id])
    }

    func testOnlyJournalOutOfSpaceWarnsAndClearingSpaceResumesSaving() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Capacity")
        let journal = InkJournal(root: root), gate = SaveGate()
        let queue = InkSaveQueue(journal: journal, files: publisher(), append: { items in
            if await !gate.enter() {
                throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue,
                              userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC)])
            }
            try await journal.append(items)
        }, commit: { try await store.commitQueuedInk($0) }, pause: { try await gate.pause($0) })
        let ink = try makeInk(note, 12)
        queue.enqueue(ink)
        try await eventually { queue.storageFull }
        XCTAssertEqual(queue.queuedInk(on: ink.page.id), [ink.stroke])
        XCTAssertFalse(InkSaveQueue.isOutOfSpace(POSIXError(.EACCES)))
        XCTAssertTrue(InkSaveQueue.isOutOfSpace(CocoaError(.fileWriteOutOfSpace)))
        await gate.open()
        try await eventually { !queue.storageFull && queue.unsaved == 0 }
        await queue.flush()
        let saved = try await store.strokes(on: ink.page.id)
        XCTAssertEqual(saved, [ink.stroke])
    }

    func testColdReplayBeforeCommitAndAfterCommitBeforeAcknowledgement() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Crash")
        let first = try makeInk(note, 10), second = try makeInk(note, 20)
        try await InkJournal(root: root).append([first, second])
        _ = try await store.commitQueuedInk([first])
        let reopened = try NotebookStore(root: root)
        let journal = InkJournal(root: root)
        let queue = InkSaveQueue(journal: journal, files: publisher(),
                                 commit: { try await reopened.commitQueuedInk($0) })
        await queue.replay()
        await queue.replay()
        let snapshot = try await reopened.snapshot(note.id)
        XCTAssertEqual(snapshot.pages[0].strokes, [first.stroke, second.stroke])
        XCTAssertEqual(snapshot.revision, 2)
        let left = try await journal.read(after: 0, limit: 10).records
        XCTAssertTrue(left.isEmpty)
    }

    func testCorruptAndRejectedRowsAreRetainedApartFromHealthyStrokes() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Isolation")
        let first = try makeInk(note, 10), bad = try makeInk(note, 20), last = try makeInk(note, 40)
        let invalid = PendingInk(page: bad.page, stroke: bad.stroke.recording([Sample(Point(0, 0), -1)]),
                                 document: note.id, stamp: nil)
        let journal = InkJournal(root: root)
        try await journal.append([first, try makeInk(note, 15), invalid, last])
        let db = try Database(root.appendingPathComponent("ink-journal.sqlite"))
        try db.run("UPDATE ink SET payload=x'00' WHERE seq=2")
        let queue = InkSaveQueue(journal: journal, files: publisher(),
                                 commit: { try await store.commitQueuedInk($0) })
        await queue.replay()
        await queue.replay()
        let strokes = try await store.strokes(on: first.page.id)
        XCTAssertEqual(strokes, [first.stroke, last.stroke])
        let count = try db.query("SELECT count(*) FROM ink WHERE quarantine IS NOT NULL") { sqlite3_column_int($0,0) }
        XCTAssertEqual(count, [2])
        XCTAssertFalse(queue.storageFull)
    }

    func testTrashSurvivesRestartWithoutBlockingOtherNotebooks() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let a = try await store.createBlank(title: "Trash")
        let b = try await store.createBlank(title: "Active")
        let first = try makeInk(a, 10), other = try makeInk(b, 25)
        try await store.perform(.trash(a.id))
        let journal = InkJournal(root: root)
        let queue = InkSaveQueue(journal: journal, files: publisher(),
                                 commit: { try await store.commitQueuedInk($0) })
        queue.enqueue(first)
        queue.enqueue(other)
        await queue.flush()
        XCTAssertEqual(queue.unsaved, 0)
        let deferred = try await journal.read(after: 0, limit: 10).records
        XCTAssertEqual(deferred.map { $0.ink.stroke.id }, [first.stroke.id])
        let saved = try await store.strokes(on: other.page.id)
        XCTAssertEqual(saved, [other.stroke])
        let cold = try NotebookStore(root: root)
        try await cold.perform(.restore(a.id))
        let restarted = InkSaveQueue(journal: InkJournal(root: root), files: publisher(),
                                     commit: { try await cold.commitQueuedInk($0) })
        await restarted.replay()
        let recovered = try await cold.strokes(on: first.page.id)
        XCTAssertEqual(recovered, [first.stroke])
    }
    func testSuspendedDatabaseCommitDoesNotBlockTheNextJournalWrite() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Suspended commit")
        let journal = InkJournal(root: root), gate = SaveGate()
        let queue = InkSaveQueue(journal: journal, files: publisher(), commit: { items in
            if await !gate.enter() { try await gate.waitForRelease() }
            return try await store.commitQueuedInk(items)
        })
        let first = try makeInk(note, 5), next = try makeInk(note, 18)
        queue.enqueue(first)
        try await eventually { await gate.attempts == 1 }
        queue.enqueue(next)
        let reader = InkJournal(root: root)
        try await eventually { try await reader.read(after: 0, limit: 2).records.count == 2 }
        let stored = try await store.strokes(on: first.page.id)
        XCTAssertTrue(stored.isEmpty)
        await gate.open()
        await queue.flush()
        let committed = try await store.strokes(on: first.page.id)
        XCTAssertEqual(committed, [first.stroke, next.stroke])
    }

    func testColdRetryKeepsPreviewAndRepairsTheLogFromMemory() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Recover")
        let journal = InkJournal(root: root), gate = SaveGate()
        let item = try makeInk(note, 18)
        try await journal.append([item])
        let queue = InkSaveQueue(journal: journal, files: publisher(), commit: { items in
            if await !gate.enter() { throw CocoaError(.fileWriteUnknown) }
            return try await store.commitQueuedInk(items)
        }, pause: { try await gate.pause($0) })
        await queue.replay()
        XCTAssertEqual(queue.queuedInk(on: item.page.id), [item.stroke])
        XCTAssertEqual(queue.unsaved, 1)
        let db = try Database(root.appendingPathComponent("ink-journal.sqlite"))
        try db.run("UPDATE ink SET payload=x'42'")
        await gate.open()
        try await eventually { queue.unsaved == 0 }
        await queue.flush()
        let restored = try await store.strokes(on: item.page.id)
        XCTAssertEqual(restored, [item.stroke])
        let quarantined = try db.query("SELECT count(*) FROM ink WHERE quarantine IS NOT NULL") { sqlite3_column_int($0,0) }
        XCTAssertEqual(quarantined, [1])
    }

    func testRestoringInAnotherWindowImmediatelyResumesTheDeferredStroke() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Return")
        try await store.perform(.trash(note.id))
        let queue = InkSaveQueue(store: store)
        let item = try makeInk(note, 20)
        queue.enqueue(item)
        await queue.flush()
        let peer = try NotebookStore(root: root)
        try await peer.perform(.restore(note.id))
        try await eventually { try await store.strokes(on: item.page.id) == [item.stroke] }
        await queue.flush()
        let remaining = try await InkJournal(root: root).read(after: 0, limit: 4)
        XCTAssertTrue(remaining.records.isEmpty)
    }

    func testCommittedInkBackupRestoresWithoutJournalAndDoesNotReplayAnUndoneStroke() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root.appendingPathComponent("Source"))
        let note = try await store.createBlank(title: "Backup")
        let one = try makeInk(note, 28), two = try makeInk(note, 48)
        let queue = InkSaveQueue(journal: InkJournal(root: store.root), files: publisher(),
                                 commit: { try await store.commitQueuedInk($0) })
        queue.enqueue(one)
        queue.enqueue(two)
        await queue.flush()
        _ = try await store.edit(note, .undo)
        let backup = root.appendingPathComponent("Ink.ngbackup")
        try await store.exportLibraryBackup(to: backup)
        let destination = root.appendingPathComponent("Restored")
        try await NotebookStore.restoreLibraryBackup(backup, to: destination)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("ink-journal.sqlite").path))
        let restored = try NotebookStore(root: destination)
        let results = try await restored.commitQueuedInk([one, two])
        XCTAssertEqual(results, [.alreadySaved(document: note.id), .alreadySaved(document: note.id)])
        let visible = try await restored.strokes(on: one.page.id)
        XCTAssertEqual(visible, [one.stroke])
        _ = try await restored.edit(note, .redo)
        let redone = try await restored.strokes(on: one.page.id)
        XCTAssertEqual(redone, [one.stroke, two.stroke])
    }

    func testSQLiteQuotaMapsToStorageFullWithoutFillingTheDevice() throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try Database(root.appendingPathComponent("bounded.sqlite"))
        try db.run("CREATE TABLE limited(payload BLOB)")
        try db.run("PRAGMA max_page_count=2")
        XCTAssertThrowsError(try db.run("INSERT INTO limited VALUES(zeroblob(1048576))")) { error in
            XCTAssertTrue(InkSaveQueue.isOutOfSpace(error))
        }
    }
}
