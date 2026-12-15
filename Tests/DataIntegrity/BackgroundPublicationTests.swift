// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import Foundation
import InkEngine
import NativeDocumentIO
@testable import Persistence
import XCTest

final class BackgroundPublicationTests: XCTestCase {
    private enum ProviderFailure: Error { case timedOut, offline }

    private func mark(_ x: Double) throws -> Stroke {
        try HardPen().stroke([Sample(Point(x, 20), 0), Sample(Point(x + 18, 32), 0.1)], brush: Brush())
    }

    // Stop at the actual provider write, with the coordination grant held.
    // Bound the wait so a regression that locks the writer fails deterministically.
    private func paused<T: Sendable>(offline: Bool = false,
                                     publish: @escaping @Sendable () async throws -> T,
                                     whilePaused: () async throws -> Void) async throws -> T {
        let reached = expectation(description: "Provider is waiting for the file write")
        let release = DispatchSemaphore(value: 0)
        let task = Task {
            try await NotebookStore.$beforeWorkingFileWrite.withValue({
                reached.fulfill()
                guard release.wait(timeout: .now() + 10) == .success else { throw ProviderFailure.timedOut }
                if offline { throw ProviderFailure.offline }
            }) { try await publish() }
        }
        await fulfillment(of: [reached], timeout: 5)
        do {
            try await whilePaused()
        } catch {
            release.signal()
            _ = await task.result
            throw error
        }
        release.signal()
        return try await task.value
    }

    private func checkFile(_ file: URL, expected: [Stroke], in root: URL) async throws {
        let fresh = try NotebookStore(root: root.appendingPathComponent(UUID().uuidString))
        let book = try await fresh.openWorkingFile(file) { _ in [] }
        let snapshot = try await fresh.snapshot(book.id)
        XCTAssertEqual(snapshot.pages.first?.strokes, expected)
    }

    func testCreatingAndSavingLocalPackageOnlyAcknowledgeTheCapturedRevision() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root.appendingPathComponent("Index"))
        let folder = root.appendingPathComponent("Files")
        let book = try await store.createBlank(title: "Local")
        let id = book.id, page = book.pages[0].id
        let first = try mark(10), second = try mark(40), third = try mark(70)
        let file = try await paused {
            try await store.createWorkingFileInBackground(id, in: folder)
        } whilePaused: {
            try await store.append(first, to: page)
        }
        let initial = try await store.link(id)
        XCTAssertEqual(initial?.revision, 0)
        try await checkFile(file, expected: [], in: root)
        _ = try await paused {
            try await store.publishWorkingFile(id)
        } whilePaused: {
            try await store.append(second, to: page)
        }
        let update = try await store.link(id)
        XCTAssertEqual(update?.revision, 1)
        try await checkFile(file, expected: [first], in: root)

        // Force a full save and add more ink while that snapshot is in flight.
        _ = try await store.edit(book, .insert(relativeTo: page, side: .after, template: .grid))
        _ = try await paused {
            try await store.publishWorkingFile(id)
        } whilePaused: {
            try await store.append(third, to: page)
        }
        let full = try await store.link(id)
        XCTAssertEqual(full?.revision, 3)
        let dirty = try await store.hasUnpublishedEdits(id)
        XCTAssertTrue(dirty)
        try await checkFile(file, expected: [first, second], in: root)
        _ = try await store.publishWorkingFile(id)
        try await checkFile(file, expected: [first, second, third], in: root)
        let clean = try await store.hasUnpublishedEdits(id)
        XCTAssertFalse(clean)
    }

    private func interruptProvider(cloud: Bool) async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Index")
        let store = try NotebookStore(root: library)
        let folder = root.appendingPathComponent(cloud ? "com~apple~CloudDocs" : "Provider")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let book = try await store.createBlank(title: "External")
        let id = book.id, page = book.pages[0].id
        let file = try await store.createWorkingFileInBackground(id, in: folder, external: true)
        let initial = try NotebookFilePackage.verifiedDigest(file)
        var expected = [Stroke]()
        if !cloud {
            // Ordinary providers stage a pending generation when receiving
            // another writer's ink while publishing local edits.
            let peer = try NotebookStore(root: root.appendingPathComponent("Peer"))
            _ = try await peer.openWorkingFile(file, external: true) { _ in [] }
            let remote = try mark(10)
            try await peer.append(remote, to: page)
            _ = try await peer.publishWorkingFile(id)
            expected.append(remote)
        }
        let baseline = try NotebookFilePackage.verifiedDigest(file)
        let first = try mark(40), second = try mark(70)
        try await store.append(first, to: page)
        expected.append(first)
        do {
            _ = try await paused(offline: true) {
                try await store.publishWorkingFile(id)
            } whilePaused: {
                let pending = try await store.loadPending(for: id)
                XCTAssertEqual(pending?.targetRevision, expected.count)
                XCTAssertEqual(pending?.baseDigest, baseline)
                try await store.append(second, to: page)
                let unpublished = try await store.unpublishedWorkingDocuments()
                XCTAssertEqual(unpublished, [id])
                let snap = try await store.snapshot(id)
                XCTAssertEqual(snap.pages[0].strokes, expected + [second])
            }
            XCTFail("Expected the provider to fail while installing the pending snapshot")
        } catch ProviderFailure.offline {}
        expected.append(second)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), baseline)
        let link = try await store.link(id)
        XCTAssertEqual(link?.digest, initial)
        let recovered = try NotebookStore(root: library)
        let pending = try await recovered.loadPending(for: id)
        XCTAssertEqual(pending?.targetRevision, expected.count - 1)
        let dirty = try await recovered.hasUnpublishedEdits(id)
        XCTAssertTrue(dirty)
        _ = try await recovered.publishWorkingFile(id)
        let after = try await recovered.loadPending(for: id)
        XCTAssertNil(after)
        let clean = try await recovered.hasUnpublishedEdits(id)
        XCTAssertFalse(clean)
        try await checkFile(file, expected: expected, in: root)
    }

    func testCloudFailureAndRestartKeepInkWrittenDuringPublication() async throws {
        try await interruptProvider(cloud: true)
    }

    func testProviderMergeFailureAndRestartKeepInkWrittenDuringPublication() async throws {
        try await interruptProvider(cloud: false)
    }

    func testCloudRefreshAcknowledgesTheMergeButLeavesLaterInkDirty() async throws {
        let root = try NativePackage.directory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let store = try NotebookStore(root: root.appendingPathComponent("Index"))
        let folder = root.appendingPathComponent("A/com~apple~CloudDocs")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let note = try await store.createBlank(title: "Divergent")
        let id = note.id, page = note.pages[0].id
        let file = try await store.createWorkingFileInBackground(id, in: folder, external: true)
        let seed = try mark(10), left = try mark(40), right = try mark(70), later = try mark(100)
        try await store.append(seed, to: page)
        _ = try await store.publishWorkingFile(id)

        let fork = root.appendingPathComponent("B/com~apple~CloudDocs/" + file.lastPathComponent)
        try fm.createDirectory(at: fork.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: file, to: fork)
        let peer = try NotebookStore(root: root.appendingPathComponent("Peer"))
        _ = try await peer.openWorkingFile(fork, external: true) { _ in [] }
        try await store.append(left, to: page)
        try await peer.append(right, to: page)
        _ = try await store.publishWorkingFile(id)
        _ = try await peer.publishWorkingFile(id)
        try fm.removeItem(at: file)
        try fm.copyItem(at: fork, to: file)

        let changed = try await paused {
            try await store.refreshExternalInkInBackground(id)
        } whilePaused: {
            try await store.append(later, to: page)
        }
        XCTAssertEqual(changed, [page])
        let dirty = try await store.hasUnpublishedEdits(id)
        XCTAssertTrue(dirty)
        let local = try await store.snapshot(id)
        let strokes = local.pages[0].strokes
        XCTAssertEqual(Set(strokes.map(\.id)), Set([seed, left, right, later].map(\.id)))
        XCTAssertEqual(strokes.count, 4)
        XCTAssertEqual(strokes.last, later)
        try await checkFile(file, expected: Array(strokes.dropLast()), in: root)
        _ = try await store.publishWorkingFile(id)
        try await checkFile(file, expected: strokes, in: root)
    }

    func testFullSaveOfLegacyTransferUsesTheVisiblePageOrder() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root.appendingPathComponent("Index"))
        let note = try await store.createBlank(title: "Transfer")
        let id = note.id, page = note.pages[0].id
        let file = try await store.createWorkingFileInBackground(id, in: root.appendingPathComponent("Files"))
        let result = try await store.edit(note, .insert(relativeTo: page, side: .after, template: .grid))
        let inserted = result.notebook.pages[1].id
        // The receiving notebook of an older transfer had the page in its
        // visible list but lacked the corresponding synchronization record.
        var history = try await store.loadMergeState(for: id)
        history?.pages[inserted.uuidString] = nil
        try await store.saveMergeState(XCTUnwrap(history), for: id)
        _ = try await store.publishWorkingFile(id)
        let fresh = try NotebookStore(root: root.appendingPathComponent("Reader"))
        let reopened = try await fresh.openWorkingFile(file) { _ in [] }
        XCTAssertEqual(reopened, result.notebook)
    }

    func testStartupFindsDirtyAndPendingBooksWithoutOpeningProviders() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Index")
        let store = try NotebookStore(root: library)
        let files = root.appendingPathComponent("Files")
        let folder = root.appendingPathComponent("com~apple~CloudDocs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func create(_ title: String, external: Bool = false, dirty: Bool = true) async throws -> Notebook {
            let note = try await store.createBlank(title: title)
            _ = try await store.createWorkingFileInBackground(note.id, in: external ? folder : files, external: external)
            if dirty { try await store.append(mark(10), to: note.pages[0].id) }
            return note
        }

        let local = try await create("Local")
        let offline = try await create("Offline", external: true)
        let unavailable = try await store.workingFile(for: offline.id)
        try FileManager.default.removeItem(at: XCTUnwrap(unavailable))
        let pending = try await create("Pending", external: true)
        // A crash after binding leaves equal revisions and a pending record.
        await store.setStructureFault(.afterBindBeforeClear)
        do {
            try await store.saveWorkingFile(pending.id)
            XCTFail("Expected interruption after binding")
        } catch is NoteError {}
        let link = try await store.link(pending.id)
        let revision = try await store.revision(pending.id)
        XCTAssertEqual(link?.revision, revision)
        let blocked = try await create("Blocked")
        try await store.markSyncBlocked(blocked.id, reason: "Unsupported history")
        let trashed = try await create("Trashed")
        try await store.perform(.trash(trashed.id))
        _ = try await create("Clean", dirty: false)
        _ = try await store.createBlank(title: "No binding")

        let restarted = try NotebookStore(root: library)
        let recovered = try await restarted.unpublishedWorkingDocuments()
        XCTAssertEqual(Set(recovered), [local.id, offline.id, pending.id])
        _ = try await restarted.publishWorkingFile(local.id)
        _ = try await restarted.publishWorkingFile(pending.id)
        let remaining = try await restarted.unpublishedWorkingDocuments()
        XCTAssertEqual(remaining, [offline.id])
    }

    func testBlockedPublicationPersistsOnlyForItsOwnBinding() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Index")
        let store = try NotebookStore(root: library)
        let book = try await store.createBlank(title: "Blocked")
        let id = book.id
        _ = try await store.createWorkingFileInBackground(id, in: root.appendingPathComponent("Files"))
        let before = try await store.link(id)
        let binding = try XCTUnwrap(before)
        try await store.append(mark(10), to: book.pages[0].id)
        let failure = SyncBlockedError("Unsupported history")
        do {
            _ = try await NotebookStore.$beforeWorkingFileWrite.withValue({ throw failure }) {
                try await store.publishWorkingFile(id)
            }
            XCTFail("Expected publication to be blocked")
        } catch let error as SyncBlockedError { XCTAssertEqual(error, failure) }
        let restarted = try NotebookStore(root: library)
        let reason = try await restarted.syncBlockedReason(for: id)
        XCTAssertEqual(reason, failure.reason)
        _ = try await restarted.publishWorkingFile(id)
        do {
            try await store.recordingSyncBlock(id, binding: binding) { () -> Void in throw failure }
            XCTFail("The original request should fail after the binding advances")
        } catch is NoteError {}
        let after = try await restarted.link(id)
        XCTAssertNil(after?.blocked)
        XCTAssertNotEqual(after?.digest, binding.digest)
        XCTAssertEqual(after?.revision, 1)
    }
}
