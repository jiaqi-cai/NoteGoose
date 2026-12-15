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

    private func damagingAppender(_ journal: InkJournal, root: URL, id: UUID) -> InkSaveQueue.Append {
        { items in
            try await journal.append(items)
            let db = try Database(root.appendingPathComponent("ink-journal.sqlite"))
            try db.run("UPDATE ink SET payload=x'00' WHERE stroke=? AND quarantine IS NULL", [.text(id.uuidString)])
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
        }, commit: { try await store.commitQueuedInk($0) },
           appendEmergency: { _ in throw POSIXError(.ENOSPC) }, pause: { try await gate.pause($0) })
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
        XCTAssertEqual(queue.quarantinedCount, 2)
        let recovery = await queue.recoveryInk(for: note.id)
        XCTAssertEqual(recovery.items.map(\.stroke), [invalid.stroke])
        XCTAssertTrue(recovery.isPartial, "The corrupt payload has no verified copy")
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
        XCTAssertEqual(queue.quarantinedCount, 0, "The healthy re-append was already committed")
        let cold = InkSaveQueue(store: try NotebookStore(root: root))
        await cold.replay()
        XCTAssertEqual(cold.quarantinedCount, 0)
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

    func testThirdCommitFailureWarnsAndSuccessfulRetryClearsHealth() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Delayed commit")
        let journal = InkJournal(root: root), gate = SaveGate()
        let item = try makeInk(note, 8)
        try await journal.append([item])
        let queue = InkSaveQueue(journal: journal, files: publisher(), commit: { items in
            if await !gate.enter() { throw POSIXError(.EBUSY) }
            return try await store.commitQueuedInk(items)
        }, pause: { _ in try await Task.sleep(for: .seconds(120)) })
        for attempt in 1...3 {
            await queue.flush()
            let actual = await gate.attempts
            XCTAssertEqual(actual, attempt)
            XCTAssertEqual(queue.health, attempt < 3 ? .healthy : .degraded(.journaled))
        }
        XCTAssertTrue(queue.atRiskDocuments.isEmpty)
        let export = await queue.recoveryInk(for: note.id)
        XCTAssertEqual(export.items.map(\.stroke), [item.stroke])
        XCTAssertFalse(export.isPartial)
        await gate.open()
        await queue.flush()
        XCTAssertEqual(queue.health, .healthy)
        XCTAssertEqual(queue.unsaved, 0)
        let finished = await queue.recoveryDocuments()
        XCTAssertTrue(finished.isEmpty)
    }

    func testElapsedWarningRetainsMemoryOnlyInkAndScopesRecoveryToOneDocument() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let a = try await store.createBlank(title: "In memory")
        let b = try await store.createBlank(title: "In journal")
        let journal = InkJournal(root: root), gate = SaveGate()
        let first = try makeInk(a, 15), other = try makeInk(b, 25)
        try await journal.append([other])
        let queue = InkSaveQueue(journal: journal, files: publisher(), append: { items in
            if await !gate.enter() { throw POSIXError(.EIO) }
            try await journal.append(items)
        }, commit: { try await store.commitQueuedInk($0) },
           appendEmergency: { _ in throw POSIXError(.EIO) }, warningDelay: .milliseconds(25),
           pause: { _ in try await Task.sleep(for: .seconds(120)) })
        queue.enqueue(first)
        try await eventually { queue.health == .degraded(.memoryOnly) }
        let attempts = await gate.attempts
        XCTAssertEqual(attempts, 1, "Elapsed-time warning must not depend on another attempt")
        XCTAssertFalse(queue.storageFull)
        XCTAssertEqual(queue.atRiskDocuments, [a.id])
        let documents = await queue.recoveryDocuments()
        let aExport = await queue.recoveryInk(for: a.id), bExport = await queue.recoveryInk(for: b.id)
        XCTAssertEqual(documents, [a.id: 1, b.id: 1])
        XCTAssertEqual(aExport.items.map(\.stroke), [first.stroke])
        XCTAssertEqual(bExport.items.map(\.stroke), [other.stroke])
        await gate.open()
        await queue.flush()
        XCTAssertTrue(queue.atRiskDocuments.isEmpty)
        XCTAssertEqual(queue.health, .healthy)
        XCTAssertEqual(queue.unsaved, 0)
    }

    func testSQLiteDiagnosticsDistinguishBusyAndDamageOnlyInQueue() throws {
        XCTAssertNil(InkDatabaseFailure.classify(SQLITE_CORRUPT))
        try InkDatabaseFailure.$reporting.withValue(true) {
            for code in [SQLITE_BUSY, SQLITE_LOCKED, SQLITE_IOERR, SQLITE_CONSTRAINT, SQLITE_ERROR] {
                let failure = try XCTUnwrap(InkDatabaseFailure.classify(code))
                XCTAssertEqual(failure.code, code)
                XCTAssertFalse(failure.requiresAttention)
            }
            for code in [SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_FORMAT, SQLITE_SCHEMA, SQLITE_ERROR] {
                let failure = try XCTUnwrap(InkDatabaseFailure.classify(code, preparing: true))
                XCTAssertEqual(failure.code, code)
                XCTAssertTrue(failure.requiresAttention)
            }
        }
    }

    func testMalformedSQLiteDatabaseWarnsImmediatelyOnlyInsideTheSaveQueue() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Corruption")
        let journal = InkJournal(root: root), gate = SaveGate()
        try await journal.append([makeInk(note, 10)])
        let malformed = root.appendingPathComponent("broken.sqlite")
        try Data(repeating: 42, count: 1024).write(to: malformed)
        XCTAssertThrowsError(try Database(malformed).run("SELECT name FROM sqlite_master")) {
            XCTAssertTrue($0 is NoteError)
        }
        let queue = InkSaveQueue(journal: journal, files: publisher(), commit: { items in
            if await !gate.enter() { try Database(malformed).run("SELECT name FROM sqlite_master") }
            return try await store.commitQueuedInk(items)
        }, pause: { _ in try await Task.sleep(for: .seconds(120)) })
        await queue.replay()
        XCTAssertEqual(queue.health, .degraded(.journaled))
        let attempts = await gate.attempts
        XCTAssertEqual(attempts, 1)
        await gate.open()
        await queue.flush()
        XCTAssertEqual(queue.health, .healthy)
    }

    func testWrongJournalSchemaAndUnavailableFallbackAllowAnEmergencyExportOfStaging() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Incompatible journal")
        let journal = InkJournal(root: root)
        let db = try Database(root.appendingPathComponent("ink-journal.sqlite"))
        try db.run("CREATE TABLE ink (unexpected INTEGER)")
        let queue = InkSaveQueue(journal: journal, files: publisher(),
                                 commit: { try await store.commitQueuedInk($0) },
                                 appendEmergency: { _ in throw POSIXError(.EIO) },
                                 pause: { _ in try await Task.sleep(for: .seconds(120)) })
        let item = try makeInk(note, 5)
        queue.enqueue(item)
        try await eventually { queue.health == .degraded(.memoryOnly) }
        let export = await queue.recoveryInk(for: note.id)
        XCTAssertTrue(export.isPartial)
        XCTAssertEqual(export.items.map(\.stroke), [item.stroke])
        XCTAssertEqual(queue.unsaved, 1)
        try db.run("ALTER TABLE ink RENAME TO prior")
        await queue.flush()
        XCTAssertEqual(queue.health, .healthy)
        XCTAssertEqual(queue.unsaved, 0)
    }

    func testRepeatedDamageHasOneVerifiedRecoveryAfterRestartAndNoWarningAfterRepair() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Repeated damage")
        let journal = InkJournal(root: root)
        let item = try makeInk(note, 18), good = try makeInk(note, 28)
        let queue = InkSaveQueue(journal: journal, files: publisher(),
            append: damagingAppender(journal, root: root, id: item.stroke.id),
            commit: { try await store.commitQueuedInk($0) })
        queue.enqueue(item)
        queue.enqueue(good)
        try await eventually { queue.quarantinedCount == 1 && queue.unsaved == 0 }
        await queue.flush()
        let db = try Database(root.appendingPathComponent("ink-journal.sqlite"))
        let ids = try db.query("SELECT stroke FROM ink WHERE quarantine='recovery-copy'") {
            String(cString: sqlite3_column_text($0, 0))
        }
        XCTAssertEqual(ids, [item.stroke.id.uuidString, item.stroke.id.uuidString])
        let saved = try await store.strokes(on: item.page.id)
        XCTAssertEqual(saved, [good.stroke])
        let cold = InkSaveQueue(store: try NotebookStore(root: root))
        await cold.replay()
        XCTAssertEqual(cold.quarantinedCount, 1)
        let recovered = await cold.recoveryInk(for: note.id)
        XCTAssertFalse(recovered.isPartial)
        XCTAssertEqual(recovered.items.map(\.stroke), [item.stroke])
        let other = await cold.recoveryInk(for: UUID())
        XCTAssertTrue(other.items.isEmpty)
        try await journal.append([item])
        await cold.replay()
        XCTAssertEqual(cold.quarantinedCount, 0)
        let afterRepair = await cold.recoveryDocuments()
        XCTAssertTrue(afterRepair.isEmpty)
    }

    func testFailedIsolationRetainsPreviewAndHealthyInkStillCommits() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Failed recovery write")
        let journal = InkJournal(root: root), gate = SaveGate()
        let item = try makeInk(note, 18), next = try makeInk(note, 32)
        let queue = InkSaveQueue(journal: journal, files: publisher(),
            append: damagingAppender(journal, root: root, id: item.stroke.id),
            commit: { try await store.commitQueuedInk($0) },
            isolate: { ink in
                if await !gate.enter() { throw POSIXError(.ENOSPC) }
                try await journal.isolate(ink)
            }, pause: { try await gate.pause($0) })
        queue.enqueue(item)
        try await eventually { queue.storageFull && queue.health == .degraded(.memoryOnly) }
        XCTAssertEqual(queue.atRiskDocuments, [note.id])
        XCTAssertEqual(queue.quarantinedCount, 0, "The only good copy is still in memory")
        XCTAssertEqual(queue.queuedInk(on: item.page.id), [item.stroke])
        queue.enqueue(next)
        try await eventually { try await store.strokes(on: item.page.id) == [next.stroke] && queue.unsaved == 1 }
        let emergency = await queue.recoveryInk(for: note.id)
        XCTAssertEqual(emergency.items.map(\.stroke), [item.stroke])
        await gate.open()
        try await eventually { queue.unsaved == 0 && queue.quarantinedCount == 1 && queue.health == .healthy }
        XCTAssertFalse(queue.storageFull)
        XCTAssertTrue(queue.atRiskDocuments.isEmpty)
        let path = root.appendingPathComponent("InkRecovery").appendingPathComponent(item.stroke.id.uuidString + ".ink")
        try Data([0x25]).write(to: path, options: .atomic)
        let incomplete = await queue.recoveryInk(for: note.id)
        XCTAssertTrue(incomplete.isPartial)
        XCTAssertTrue(incomplete.items.isEmpty, "Never export bytes from a damaged independent copy")
    }

    func testRecoveryExcludesCommittedAndUndoneCapturesButKeepsAnIDConflict() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Unacknowledged")
        let saved = try makeInk(note, 15), undone = try makeInk(note, 28), pending = try makeInk(note, 38)
        let conflict = PendingInk(page: saved.page, stroke: saved.stroke.recolored(.blue), document: note.id, stamp: nil)
        _ = try await store.commitQueuedInk([saved, undone])
        _ = try await store.edit(note, .undo)
        let journal = InkJournal(root: root)
        try await journal.append([saved, undone, conflict, pending])
        let queue = InkSaveQueue(journal: journal, files: publisher(),
                                 commit: { try await store.commitQueuedInk($0) })
        let export = await queue.recoveryInk(for: note.id)
        XCTAssertFalse(export.isPartial)
        XCTAssertEqual(export.items.map(\.stroke), [conflict.stroke, pending.stroke])
        let remaining = try await journal.read(after: 0, limit: 10)
        XCTAssertEqual(remaining.records.count, 4, "Export must not consume journal rows")
        await queue.replay()
        try await journal.append([saved, undone])
        let db = try Database(root.appendingPathComponent("ink-journal.sqlite"))
        try db.run("UPDATE ink SET payload=x'00' WHERE stroke=?", [.text(undone.stroke.id.uuidString)])
        await queue.replay()
        XCTAssertEqual(queue.quarantinedCount, 1, "A damaged duplicate of an already saved stroke is not a new loss")
        let later = await queue.recoveryInk(for: note.id)
        XCTAssertFalse(later.isPartial)
        XCTAssertEqual(later.items.map(\.stroke), [conflict.stroke])
    }

    func testEmergencyExportSurvivesAnUnreadableNotebookDatabase() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = try NotebookStore(root: base.appendingPathComponent("Source"))
        let note = try await store.createBlank(title: "Unavailable database")
        let item = try makeInk(note, 10)
        try Data(repeating: 0x33, count: 4096).write(to: base.appendingPathComponent("notes.sqlite"))
        let journal = InkJournal(root: base)
        try await journal.append([item])
        let queue = InkSaveQueue(journal: journal, files: publisher(), commit: { _ in
            XCTFail("Recovery must not mutate the notebook")
            return []
        })
        let export = await queue.recoveryInk(for: note.id)
        XCTAssertTrue(export.isPartial)
        XCTAssertEqual(export.items.map(\.stroke), [item.stroke])

        // Even if an interrupted device write damaged the journal database
        // itself, the independent copy must be discoverable after relaunch.
        let damaged = base.appendingPathComponent("Separate", isDirectory: true)
        try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: false)
        try InkRecoveryStore(root: damaged).save(item)
        let file = damaged.appendingPathComponent("ink-journal.sqlite")
        try Data(repeating: 0x37, count: 4096).write(to: file)
        let cold = InkSaveQueue(journal: InkJournal(root: damaged), files: publisher(),
                                commit: { _ in XCTFail("Unexpected commit"); return [] },
                                pause: { _ in try await Task.sleep(for: .seconds(120)) })
        await cold.replay()
        XCTAssertEqual(cold.quarantinedCount, 1)
        let isolated = await cold.recoveryInk(for: note.id)
        XCTAssertTrue(isolated.isPartial)
        XCTAssertEqual(isolated.items.map(\.stroke), [item.stroke])
        try Data().write(to: file, options: .atomic)
        await cold.flush()
        XCTAssertEqual(cold.health, .healthy)
    }

    func testCorruptStrokeIndexUsesVerifiedIdentityForLiveRepair() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Index damage")
        let first = try makeInk(note, 10), next = try makeInk(note, 20), healthy = try makeInk(note, 35)
        let journal = InkJournal(root: root)
        let queue = InkSaveQueue(journal: journal, files: publisher(), append: { items in
            try await journal.append(items)
            let db = try Database(root.appendingPathComponent("ink-journal.sqlite"))
            try db.run("UPDATE ink SET stroke='invalid' WHERE seq=1 AND quarantine IS NULL")
            // A perfectly valid UUID belonging to an unrelated healthy stroke
            // must not suppress the damaged stroke's rescue.
            try db.run("UPDATE ink SET stroke=? WHERE seq=2 AND quarantine IS NULL", [.text(healthy.stroke.id.uuidString)])
        }, commit: { try await store.commitQueuedInk($0) })
        for item in [first, next, healthy] { queue.enqueue(item) }
        try await eventually { queue.unsaved == 0 }
        await queue.flush()
        XCTAssertEqual(queue.health, .healthy)
        XCTAssertEqual(queue.quarantinedCount, 0)
        let stored = try await store.strokes(on: first.page.id)
        XCTAssertEqual(stored.count, 3)
        XCTAssertEqual(Set(stored.map(\.id)), [first.stroke.id, next.stroke.id, healthy.stroke.id])
        let cold = InkSaveQueue(store: try NotebookStore(root: root))
        await cold.replay()
        XCTAssertEqual(cold.quarantinedCount, 0)
        let exported = await cold.recoveryInk(for: note.id)
        XCTAssertTrue(exported.items.isEmpty)
    }

    func testIsolatedIndexDamageKeepsVerifiedPayloadAvailableAcrossRestart() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Offline recovery")
        let first = try makeInk(note, 10), next = try makeInk(note, 20)
        let journal = InkJournal(root: root)
        try await journal.append([first, next])
        let db = try Database(root.appendingPathComponent("ink-journal.sqlite"))
        try db.run("UPDATE ink SET stroke='invalid' WHERE seq=1")
        try db.run("UPDATE ink SET stroke=? WHERE seq=2", [.text(UUID().uuidString)])
        let batch = try await journal.read(after: 0, limit: 8)
        XCTAssertEqual(batch.damaged, [first.stroke.id, next.stroke.id])
        XCTAssertTrue(batch.records.isEmpty)
        let cold = InkSaveQueue(store: try NotebookStore(root: root))
        await cold.replay()
        XCTAssertEqual(cold.quarantinedCount, 2)
        let export = await cold.recoveryInk(for: note.id)
        XCTAssertFalse(export.isPartial)
        XCTAssertEqual(export.items.map(\.stroke), [first.stroke, next.stroke])
        // A different process may finish one original save before this
        // damaged index is scanned again. Count only the remaining capture.
        _ = try await store.commitQueuedInk([first])
        await cold.replay()
        XCTAssertEqual(cold.quarantinedCount, 1)
        let remaining = await cold.recoveryInk(for: note.id)
        XCTAssertEqual(remaining.items, [next])
    }

    func testUnknownIndexAndUnreadablePayloadCannotStrandAMemoryPreview() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Unknown row")
        let lost = try makeInk(note, 13), good = try makeInk(note, 32)
        let journal = InkJournal(root: root)
        let queue = InkSaveQueue(journal: journal, files: publisher(), append: { items in
            try await journal.append(items)
            let db = try Database(root.appendingPathComponent("ink-journal.sqlite"))
            try db.run("UPDATE ink SET stroke='unknown',payload=x'00',digest=x'00' WHERE seq=1 AND quarantine IS NULL")
        }, commit: { try await store.commitQueuedInk($0) })
        queue.enqueue(lost)
        queue.enqueue(good)
        try await eventually { queue.unsaved == 0 }
        await queue.flush()
        let stored = try await store.strokes(on: lost.page.id)
        XCTAssertEqual(stored.count, 2)
        XCTAssertEqual(Set(stored.map(\.id)), [lost.stroke.id, good.stroke.id])
        let export = await queue.recoveryInk(for: note.id)
        XCTAssertTrue(export.items.isEmpty)
        XCTAssertTrue(export.isPartial, "Do not claim a row with no verifiable identity was repaired")
    }

    func testDistinctRejectedCapturesWithTheSameIDSurviveRecoveryDeduplication() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Same ID")
        let first = try makeInk(note, 8)
        _ = try await store.commitQueuedInk([first])
        let malformed = PendingInk(page: first.page, stroke: first.stroke.recording([Sample(Point(0, 0), -1)]),
                                   document: first.document, stamp: nil)
        let distinct = PendingInk(page: first.page, stroke: first.stroke.recolored(.blue),
                                  document: first.document, stamp: nil)
        let journal = InkJournal(root: root)
        try await journal.append([malformed, malformed, distinct, distinct, first])
        let cold = InkSaveQueue(store: try NotebookStore(root: root))
        await cold.replay()
        let export = await cold.recoveryInk(for: note.id)
        XCTAssertEqual(export.items.map(\.stroke), [malformed.stroke, distinct.stroke])
        let counts = await cold.recoveryDocuments()
        XCTAssertEqual(counts, [note.id: 2])
    }
}
