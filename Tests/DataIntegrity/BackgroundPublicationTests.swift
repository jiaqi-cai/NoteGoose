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
        XCTAssertEqual(try archive(file).state?.pages[inserted.uuidString]?.isLive, true)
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

    private func archive(_ file: URL) throws -> PageStructureArchive {
        let package = try NotebookFilePackage.read(file)
        let data = try XCTUnwrap(NotebookFilePackage.readPageStructure(package.manifest, in: file))
        return try PropertyListDecoder().decode(PageStructureArchive.self, from: data)
    }

    private func repeatDeletion(cloud: Bool, saveBetween: Bool) async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root.appendingPathComponent("Index"))
        let blank = try await store.createBlank(title: "Delete twice")
        let book = try await store.edit(blank, .insert(relativeTo: blank.pages[0].id, side: .after, template: .blank)).notebook
        let id = book.id, page = book.pages[1].id
        let folder = root.appendingPathComponent(cloud ? "com~apple~CloudDocs" : "Local")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = try await store.createWorkingFile(id, in: folder, external: cloud)
        let removed = try await store.edit(book, .delete(page)).notebook
        try await store.saveWorkingFile(id)
        let restored = try await store.edit(removed, .undo).notebook
        if saveBetween { try await store.saveWorkingFile(id) }
        let ink = try mark(30)
        try await store.append(ink, to: page)
        if saveBetween { try await store.saveWorkingFile(id) }
        _ = try await store.edit(restored, .delete(page))
        let expected = try await store.mergeState(for: id).tombstones[page.uuidString]
        XCTAssertEqual(expected?.recovery.strokes, [ink])
        try await store.saveWorkingFile(id)
        let cold = try NotebookStore(root: store.root)
        let saved = try await cold.mergeState(for: id)
        let published = try archive(file)
        XCTAssertEqual(saved.tombstones[page.uuidString], expected)
        XCTAssertEqual(published.state?.tombstones[page.uuidString], expected)
        XCTAssertEqual(published.tombstones.first, expected)
        XCTAssertEqual(published.pages.map(\.id), [blank.pages[0].id])
    }

    func testRepeatedDeletionKeepsLatestRecoveryLocally() async throws {
        try await repeatDeletion(cloud: false, saveBetween: true)
    }

    func testRepeatedDeletionKeepsLatestRecoveryThroughCloudSave() async throws {
        try await repeatDeletion(cloud: true, saveBetween: false)
    }

    func testRepeatedDeletionKeepsLatestRecoveryWithIntermediateCloudSaves() async throws {
        try await repeatDeletion(cloud: true, saveBetween: true)
    }

    private func legacyTransfer(cloud: Bool, write: Bool) async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try NotebookStore(root: root.appendingPathComponent("Writer"))
        var book = try await writer.createBlank(title: "Legacy")
        for _ in 0..<(write ? 2 : 1) {
            let anchor = try XCTUnwrap(book.pages.last?.id)
            book = try await writer.edit(book, .insert(relativeTo: anchor, side: .after, template: .grid)).notebook
        }
        let page = try XCTUnwrap(book.pages.last?.id)
        let original = try mark(25), extra = try mark(70)
        try await writer.append(original, to: page)
        // Build the old package directly so fixes to the current writer
        // cannot hide a missing record on an already published transfer.
        var history = try await writer.structureArchive(for: book.id)
        history.state?.pages[page.uuidString] = nil
        let file = root.appendingPathComponent(cloud ? "com~apple~CloudDocs" : "Local")
            .appendingPathComponent("Legacy.notegoose")
        let snapshot = try await writer.snapshot(book.id)
        _ = try NotebookFilePackage.write(snapshot, at: file, replacing: nil, writer: UUID(), position: nil,
            pdf: { _ in root }, image: { _ in root }, audio: { _ in root }, pageStructure: PropertyListEncoder().encode(history))
        let reader = try NotebookStore(root: root.appendingPathComponent("Reader"))
        let opened = try await reader.openWorkingFile(file, external: cloud) { _ in [] }
        XCTAssertEqual(opened.pages, book.pages)
        if write {
            try await reader.append(extra, to: page)
        } else {
            try await reader.perform(.setCover(book.id, page: book.pages[0].id))
        }
        try await reader.saveWorkingFile(book.id)
        let current = try await reader.snapshot(book.id)
        XCTAssertEqual(current.document.pages, book.pages)
        XCTAssertEqual(current.pages.last?.strokes, write ? [original, extra] : [original])
        let saved = try archive(file)
        XCTAssertEqual(saved.pages.map(\.page), book.pages)
        let keys = try book.pages.map { try XCTUnwrap(saved.state?.pages[$0.id.uuidString]?.order.display) }
        XCTAssertEqual(keys, keys.sorted())
        XCTAssertEqual(saved.state?.pages[page.uuidString]?.isLive, true)
        XCTAssertTrue(saved.tombstones.isEmpty)
    }

    func testLegacyTransferKeepsPageOnLocalCoverChange() async throws {
        try await legacyTransfer(cloud: false, write: false)
    }

    func testLegacyTransferKeepsPageOnCloudCoverChange() async throws {
        try await legacyTransfer(cloud: true, write: false)
    }

    func testLegacyTransferKeepsOrderWhenWritingOnLastPage() async throws {
        try await legacyTransfer(cloud: true, write: true)
    }

    func testCoverAndOutlineEditsPreserveEveryPageRegister() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let mapping = try PageMapping(crop: PageBox(width: 595, height: 842))
        let pages = (0..<128).map { _ in NotePage(mapping: mapping, sourceIndex: nil) }
        let book = Notebook(title: "Metadata", sourceHash: nil, pages: pages)
        try await store.insert(book, folder: nil)
        let baseline = try await store.mergeState(for: book.id)
        try await store.perform(.setCover(book.id, page: pages[63].id))
        let covered = try await store.mergeState(for: book.id)
        XCTAssertEqual(covered.pages, baseline.pages)
        XCTAssertEqual(covered.metadata?.cover, covered.clock)
        let page = pages[127].id
        let contents = NotebookContents(headings: [NotebookHeading(title: "End", depth: 0, pageID: page)], sources: [])
        let current = try await store.notebook(book.id)
        let edited = try await store.edit(current, .editContents(page: page, before: nil, after: contents)).notebook
        let indexed = try await store.mergeState(for: book.id)
        XCTAssertEqual(edited.pages, pages)
        XCTAssertEqual(edited.coverPageID, pages[63].id)
        XCTAssertEqual(edited.contents, contents)
        XCTAssertEqual(indexed.pages, baseline.pages)
        XCTAssertEqual(indexed.metadata?.cover, covered.metadata?.cover)
        XCTAssertEqual(indexed.metadata?.outline, indexed.clock)
        XCTAssertNotEqual(indexed.clock, covered.clock)
    }

    func testMoveAndUndoStillRecomputePageOrder() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let mapping = try PageMapping(crop: PageBox(width: 595, height: 842))
        let pages = (0..<4).map { _ in NotePage(mapping: mapping, sourceIndex: nil) }
        let book = Notebook(title: "Reorder", sourceHash: nil, pages: pages)
        try await store.insert(book, folder: nil)
        let original = try await store.mergeState(for: book.id)
        let page = pages[3].id
        let moved = try await store.edit(book, .move(page, to: 0)).notebook
        let reordered = try await store.mergeState(for: book.id)
        XCTAssertEqual(moved.pages.first?.id, page)
        XCTAssertNotEqual(reordered.pages[page.uuidString]?.order, original.pages[page.uuidString]?.order)
        for anchor in pages.dropLast() {
            let key = anchor.id.uuidString
            XCTAssertEqual(reordered.pages[key]?.order, original.pages[key]?.order)
        }
        // Undo has no explicit move target but changes the visible sequence.
        let undone = try await store.edit(moved, .undo).notebook
        XCTAssertEqual(undone.pages, pages)
        let restored = try await store.mergeState(for: book.id)
        let keys = try pages.map { try XCTUnwrap(restored.pages[$0.id.uuidString]?.order.display) }
        XCTAssertEqual(keys, keys.sorted())
    }

    func testDeletingLegacyTransferPreservesThePreDeleteContentHash() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let blank = try await store.createBlank(title: "Legacy local index")
        let book = try await store.edit(blank, .insert(relativeTo: blank.pages[0].id, side: .after, template: .grid)).notebook
        let page = book.pages[1].id, key = page.uuidString
        let ink = try mark(15)
        try await store.append(ink, to: page)
        var history = try await store.mergeState(for: book.id)
        history.pages[key] = nil
        try await store.saveMergeState(history, for: book.id)
        _ = try await store.edit(book, .delete(page))
        let saved = try await store.mergeState(for: book.id)
        let recovery = try XCTUnwrap(saved.tombstones[key])
        XCTAssertEqual(recovery.recovery.strokes, [ink])
        XCTAssertEqual(saved.pages[key]?.receivedContent.display, recovery.contentHash)
        XCTAssertEqual(saved.pages[key]?.content.display, recovery.contentHash)
        XCTAssertEqual(saved.pages[key]?.isLive, false)
    }

    func testLegacyRepairNeedsOrderedAnchorsAndCannotReviveADeletion() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let blank = try await store.createBlank(title: "Repair")
        let start = blank.pages[0].id
        let pair = try await store.edit(blank, .insert(relativeTo: start, side: .after, template: .blank)).notebook
        let book = try await store.edit(pair, .insert(relativeTo: start, side: .after, template: .blank)).notebook
        let page = book.pages[1].id, key = page.uuidString
        var legacy = try await store.structureArchive(for: book.id)
        legacy.state?.pages[key] = nil
        var reversed = legacy
        reversed.pages.swapAt(0, 2)
        XCTAssertThrowsError(try reversed.repairingLegacyTransfers()) { XCTAssertTrue($0 is SyncBlockedError) }
        let repaired = try XCTUnwrap(legacy.repairingLegacyTransfers().state)
        XCTAssertEqual(try legacy.repairingLegacyTransfers().state, repaired)
        let keys = try book.pages.map { try XCTUnwrap(repaired.pages[$0.id.uuidString]?.order.display) }
        XCTAssertTrue(keys[0] < keys[1] && keys[1] < keys[2])
        try await store.saveMergeState(repaired, for: book.id)
        _ = try await store.edit(book, .delete(page))
        let after = try await store.mergeState(for: book.id)
        XCTAssertEqual(try after.mergingForPublication(with: repaired).pages[key]?.isLive, false)
        XCTAssertEqual(try repaired.mergingForPublication(with: after).pages[key]?.isLive, false)
        legacy.tombstones = Array(after.tombstones.values)
        XCTAssertThrowsError(try legacy.repairingLegacyTransfers()) { XCTAssertTrue($0 is SyncBlockedError) }
    }

    func testConcurrentDeletionsWithDifferentRecoveryContentKeepBothPackages() async throws {
        let root = try NativePackage.directory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let a = try NotebookStore(root: root.appendingPathComponent("A"))
        let b = try NotebookStore(root: root.appendingPathComponent("B"))
        let blank = try await a.createBlank(title: "Deletion conflict")
        let book = try await a.edit(blank, .insert(relativeTo: blank.pages[0].id, side: .after, template: .blank)).notebook
        let page = book.pages[1].id, id = book.id
        let folder = root.appendingPathComponent("One/com~apple~CloudDocs")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let one = try await a.createWorkingFile(id, in: folder, external: true)
        let two = root.appendingPathComponent("Two/com~apple~CloudDocs/" + one.lastPathComponent)
        try fm.createDirectory(at: two.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: one, to: two)
        let peer = try await b.openWorkingFile(two, external: true) { _ in [] }
        let left = try mark(10), right = try mark(40)
        for (store, note, ink) in [(a, book, left), (b, peer, right)] {
            try await store.append(ink, to: page)
            _ = try await store.edit(note, .delete(page))
            try await store.saveWorkingFile(id)
        }
        let digests = try [one, two].map(NotebookFilePackage.verifiedDigest)
        do {
            _ = try await a.mergeCloudVersion(two, into: id)
            XCTFail("Two different recovery copies must not be reduced to a single tombstone")
        } catch is SyncBlockedError {}
        XCTAssertEqual(try [one, two].map(NotebookFilePackage.verifiedDigest), digests)
        XCTAssertEqual(try archive(one).tombstones.first?.recovery.strokes, [left])
        XCTAssertEqual(try archive(two).tombstones.first?.recovery.strokes, [right])
        let local = try await a.mergeState(for: id)
        XCTAssertEqual(local.tombstones[page.uuidString]?.recovery.strokes, [left])
    }
}
