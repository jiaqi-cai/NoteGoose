// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import InkEngine
import InkSaving
import NativeDocumentIO
@testable import Persistence
import XCTest

final class SaveStatusTests: XCTestCase {
    private func create(_ title: String, store: NotebookStore, folder: URL,
                        dirty: Bool, reason: String? = nil) async throws -> Notebook {
        let note = try await store.createBlank(title: title)
        _ = try await store.createWorkingFileInBackground(note.id, in: folder)
        if dirty {
            let stroke = try HardPen().stroke([Sample(Point(10, 10), 0), Sample(Point(20, 40), 0.03)], brush: Brush())
            try await store.append(stroke, to: note.pages[0].id)
        }
        if let reason { try await store.markSyncBlocked(note.id, reason: reason) }
        return note
    }

    @MainActor
    private func waitForStartup(_ files: InkPublicationQueue, marker: UUID) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while files.blockedReasons[marker] == nil {
            guard ContinuousClock.now < deadline else {
                XCTFail("Startup never restored the known blocked notebook")
                throw CocoaError(.fileReadUnknown)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        await files.waitForCurrentAttempts()
    }

    @MainActor
    func testStartupRestoresBlockReasonsAndRetryClearsAnUnchangedCheckpoint() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let index = base.appendingPathComponent("Index"), folder = base.appendingPathComponent("Files")
        let store = try NotebookStore(root: index)
        let current = try await create("Current", store: store, folder: folder, dirty: false, reason: "Old conflict")
        let dirty = try await create("Dirty", store: store, folder: folder, dirty: true, reason: "Page mismatch")
        let trash = try await create("Removed", store: store, folder: folder, dirty: true, reason: "Old conflict")
        try await store.perform(.trash(trash.id))

        let cold = try NotebookStore(root: index)
        let files = InkSaveQueue(store: cold).files
        files.resumeUnpublished(in: cold)
        try await waitForStartup(files, marker: current.id)
        XCTAssertEqual(files.blockedReasons, [current.id: "Old conflict", dirty.id: "Page mismatch"])
        XCTAssertTrue(files.pending.isEmpty)
        let stillDirty = try await cold.hasUnpublishedEdits(dirty.id)
        XCTAssertTrue(stillDirty, "Startup must not retry a blocked writer automatically")

        // A retry can verify an already-current file without replacing it.
        // Both the visible warning and its persisted checkpoint must clear.
        files.retryBlocked(current.id)
        await files.waitForCurrentAttempts()
        XCTAssertEqual(files.blockedReasons, [dirty.id: "Page mismatch"])
        XCTAssertTrue(files.pending.isEmpty)
        let next = try NotebookStore(root: index)
        let checkpoints = try await next.publicationCheckpoints()
        XCTAssertEqual(checkpoints.blocked, [dirty.id: "Page mismatch"])
        XCTAssertTrue(checkpoints.unpublished.isEmpty)
    }

    @MainActor
    func testStartupReplayCommitsLocallyWithoutBypassingAPausedFile() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Index")
        let store = try NotebookStore(root: root)
        let note = try await create("Paused", store: store, folder: base.appendingPathComponent("Files"),
                                    dirty: false, reason: "Pending conflict")
        let mark = try HardPen().stroke([Sample(Point(4, 5), 0), Sample(Point(20, 40), 0.03)], brush: Brush())
        try await InkJournal(root: root).append([PendingInk(page: note.pages[0], stroke: mark, document: note.id, stamp: nil)])
        let bound = try await store.workingFile(for: note.id)
        let path = try XCTUnwrap(bound)
        let digest = try NotebookFilePackage.verifiedDigest(path)
        let queue = InkSaveQueue(store: store)
        // Deliberately let the journal run before any startup scan.
        await queue.replay()
        await queue.files.waitForCurrentAttempts()
        queue.files.request(note.id, immediately: true)
        await queue.files.waitForCurrentAttempts()
        let local = try await store.snapshot(note.id)
        XCTAssertEqual(local.pages.first?.strokes, [mark])
        XCTAssertEqual(queue.unsaved, 0)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(path), digest)
        XCTAssertEqual(queue.files.blockedReasons[note.id], "Pending conflict")
        queue.files.retryBlocked(note.id)
        await queue.files.waitForCurrentAttempts()
        XCTAssertNil(queue.files.blockedReasons[note.id])
        XCTAssertNotEqual(try NotebookFilePackage.verifiedDigest(path), digest)
    }

    @MainActor
    func testFailedPublicationShowsItsReasonAndSuccessfulRetryClearsItOnDisk() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Index")
        let store = try NotebookStore(root: root)
        let note = try await create("Retry", store: store, folder: base.appendingPathComponent("Files"), dirty: true)
        let files = InkSaveQueue(store: store).files
        let refusal = SyncBlockedError("Incompatible page geometry")
        await NotebookStore.$beforeWorkingFileWrite.withValue({ throw refusal }) {
            files.request(note.id)
            await files.waitForCurrentAttempts()
        }
        XCTAssertEqual(files.blockedReasons, [note.id: refusal.reason])
        XCTAssertFalse(files.pending.contains(note.id))
        let persisted = try await store.syncBlockedReason(for: note.id)
        XCTAssertEqual(persisted, refusal.reason)

        files.retryBlocked(note.id)
        await files.waitForCurrentAttempts()
        XCTAssertTrue(files.blockedReasons.isEmpty)
        XCTAssertTrue(files.pending.isEmpty)
        let restarted = try NotebookStore(root: root)
        let state = try await restarted.publicationCheckpoints()
        XCTAssertTrue(state.blocked.isEmpty)
        XCTAssertTrue(state.unpublished.isEmpty)
        let bound = try await restarted.workingFile(for: note.id)
        XCTAssertEqual(try NotebookFilePackage.read(XCTUnwrap(bound)).manifest.revision, 1)
    }

    @MainActor
    func testOlderStartupScanCannotReinstateClearedReasonsOrPublishANewlyBlockedNotebook() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Index"), folder = base.appendingPathComponent("Files")
        let store = try NotebookStore(root: root)
        let cleared = try await create("Cleared", store: store, folder: folder, dirty: false, reason: "Obsolete")
        let replaced = try await create("Changed", store: store, folder: folder, dirty: false, reason: "Old")
        let stopped = try await create("Just blocked", store: store, folder: folder, dirty: true)
        let ready = try await create("Ready", store: store, folder: folder, dirty: true)
        let marker = try await create("Marker", store: store, folder: folder, dirty: false, reason: "Unchanged")
        let restarted = try NotebookStore(root: root)
        let files = InkSaveQueue(store: restarted).files

        // No suspension between starting the scan and observing newer state.
        // The main actor must apply the old snapshot after all three updates.
        files.resumeUnpublished(in: restarted)
        files.updateBlock(cleared.id, reason: nil)
        files.updateBlock(replaced.id, reason: "New")
        files.updateBlock(stopped.id, reason: "Stop")
        try await waitForStartup(files, marker: marker.id)
        XCTAssertEqual(files.blockedReasons, [replaced.id: "New", stopped.id: "Stop", marker.id: "Unchanged"])
        let skipped = try await restarted.hasUnpublishedEdits(stopped.id)
        let submitted = try await restarted.hasUnpublishedEdits(ready.id)
        XCTAssertTrue(skipped)
        XCTAssertFalse(submitted)
        XCTAssertTrue(files.pending.isEmpty)
    }

    func testAllStatusCombinationsAndPassiveStates() {
        for health in [InkSaveQueue.Health.healthy, .degraded(.memoryOnly), .degraded(.journaled)] {
            for mask in 0..<32 {
                let full = mask & 1 != 0, blocked = mask & 2 != 0, quarantine = mask & 4 != 0
                let unsaved = mask & 8 != 0, syncing = mask & 16 != 0
                let status = SaveStatus(storageFull: full, health: health, blocked: blocked,
                                        quarantined: quarantine ? 3 : 0, unsaved: unsaved ? 2 : 0, publishing: syncing)
                var expected: SaveStatus = syncing ? .pendingSync : .saved
                if unsaved { expected = .unsaved(2) }
                if quarantine { expected = .quarantined(3) }
                if health == .degraded(.journaled) { expected = .journaled }
                if blocked { expected = .syncBlocked }
                if health == .degraded(.memoryOnly) { expected = .memoryOnly }
                if full { expected = .storageFull }
                XCTAssertEqual(status, expected)
                XCTAssertEqual(status.needsAttention, full || blocked || quarantine || health != .healthy)
            }
        }
    }

    func testRecoveryAndAutomaticRetryCanFinishInEitherOrder() async throws {
        for retryFirst in [false, true] {
            let root = try NativePackage.directory()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try NotebookStore(root: root.appendingPathComponent("Library"))
            let book = try await store.createBlank(title: "Source")
            let page = book.pages[0]
            let mark = try HardPen().stroke([Sample(Point(16, 32), 0), Sample(Point(23, 44), 0.12)], brush: Brush())
            let a = PendingInk(page: page, stroke: mark, document: book.id, stamp: nil)
            let b = PendingInk(page: page, stroke: mark.recolored(.red), document: book.id, stamp: nil)
            let file = root.appendingPathComponent("Recovered.ngexport")
            let report = try InkRecoveryExport.write([a, a, b, b], document: book.id, title: "Recovered", to: file)
            XCTAssertEqual(report.written, 2)
            XCTAssertEqual(report.skipped, 0)
            func retry() async throws {
                let result = try await store.commitQueuedInk([a])
                XCTAssertEqual(result, [.saved(document: book.id, page: page.id, recovered: false, audioDropped: false)])
            }
            if retryFirst { try await retry() }
            let opened = try await store.importNative(file, copyIfPresent: true) { _ in [] }
            if !retryFirst { try await retry() }
            let restored = try await store.snapshot(opened.id)
            let copies = restored.pages.flatMap(\.strokes)
            XCTAssertEqual(copies.map(\.inkColor), [nil, .red])
            XCTAssertEqual(Set(copies.map(\.id)).count, 2)
            XCTAssertFalse(copies.contains { $0.id == mark.id })
            let original = try await store.snapshot(book.id)
            XCTAssertEqual(original.pages.first?.strokes, [mark])
        }
    }

    func testRecoveryExchangeReopensOnlySelectedInkWithoutOriginals() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root.appendingPathComponent("Reader"))
        let original = try await store.createBlank(title: "Source")
        let page = original.pages[0]
        let pdf = NotePage(mapping: page.mapping, sourceIndex: 4, assetHash: String(repeating: "a", count: 64))
        func item(_ page: NotePage, _ doc: UUID, _ x: Double) throws -> PendingInk {
            let stroke = try HardPen().stroke([Sample(Point(x, 10), 0), Sample(Point(x + 10, 40), 0.03)], brush: Brush())
            return PendingInk(page: page, stroke: stroke, document: doc, stamp: nil)
        }
        let a = try item(pdf, original.id, 10), b = try item(page, original.id, 30)
        let other = try item(page, UUID(), 60)
        let output = root.appendingPathComponent("Recovery.ngexport")
        let result = try InkRecoveryExport.write([a, other, b, a], document: original.id, title: "Recovery", to: output)
        XCTAssertEqual(result.written, 2)
        XCTAssertEqual(result.skipped, 0)
        let reopened = try await store.importNative(output, copyIfPresent: true) { _ in XCTFail("Unexpected original"); return [] }
        XCTAssertNotEqual(reopened.id, original.id)
        let snapshot = try await store.snapshot(reopened.id)
        XCTAssertEqual(snapshot.pages.count, 2)
        XCTAssertTrue(reopened.pages.allSatisfy { $0.sourceIndex == nil && $0.assetHash == nil })
        XCTAssertEqual(snapshot.pages.flatMap(\.strokes).map(\.raw), [a.stroke.raw, b.stroke.raw])
        XCTAssertThrowsError(try InkRecoveryExport.write([other], document: original.id, title: "Empty",
            to: root.appendingPathComponent("Empty.ngexport")))
    }
}
