// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import Foundation
import InkEngine
import NativeDocumentIO
@testable import Persistence
import XCTest

final class ProviderPendingTests: XCTestCase {
    private struct InterruptedMerge {
        let book: Notebook
        let file: URL
        let expected: [Stroke]
        let target: PendingTarget
    }

    private func mark(_ x: Double) throws -> Stroke {
        try HardPen().stroke([Sample(Point(x, 32), 0), Sample(Point(x + 12, 48), 0.1)], brush: Brush())
    }

    private func interruptMerge(in root: URL) async throws -> InterruptedMerge {
        let file = try NotebookStore.blankWorkingFile(in: root.appendingPathComponent("Provider"))
        XCTAssertNil(NotebookStore.cloudPath(file))
        let a = try NotebookStore(root: root.appendingPathComponent("A"))
        let b = try NotebookStore(root: root.appendingPathComponent("B"))
        let book = try await a.openWorkingFile(file, external: true) { _ in [] }
        let page = book.pages[0].id
        let base = try mark(10)
        try await a.append(base, to: page)
        try await a.saveWorkingFile(book.id)
        let baseline = try NotebookFilePackage.verifiedDigest(file)
        let other = try await b.openWorkingFile(file, external: true) { _ in [] }
        XCTAssertEqual(other, book)

        let local = try [mark(40), mark(60)], remote = try [mark(90), mark(120)]
        for stroke in local { try await a.append(stroke, to: page) }
        for stroke in remote { try await b.append(stroke, to: page) }
        try await b.saveWorkingFile(book.id)
        let remoteDigest = try NotebookFilePackage.verifiedDigest(file)
        await a.setStructureFault(.afterCommitBeforePublish)
        do {
            try await a.saveWorkingFile(book.id)
            XCTFail("Expected an interruption after committing the provider merge")
        } catch is NoteError {}

        let pending = try await a.loadPending(for: book.id)
        let target = try XCTUnwrap(pending)
        let link = try await a.link(book.id)
        XCTAssertEqual(link?.digest, baseline)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), remoteDigest)
        XCTAssertEqual(target.baseDigest, remoteDigest)
        XCTAssertNotEqual(target.targetDigest, remoteDigest)
        XCTAssertNotNil(target.stage)
        return InterruptedMerge(book: book, file: file, expected: [base] + remote + local, target: target)
    }

    func testColdOpenPublishesCommittedProviderMergeOnceInFileOrder() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let merge = try await interruptMerge(in: root)
        let id = merge.book.id
        let cold = try NotebookStore(root: root.appendingPathComponent("A"))
        let committed = try await cold.snapshot(id)
        XCTAssertEqual(committed.pages[0].strokes, merge.expected)
        XCTAssertEqual(committed.revision, merge.expected.count)
        XCTAssertEqual(committed.revision, merge.target.targetRevision)
        let opened = try await cold.openWorkingFile(merge.file, external: true) { _ in [] }
        XCTAssertEqual(opened, merge.book)
        let published = try NotebookFilePackage.read(merge.file)
        XCTAssertEqual(published.digest, merge.target.targetDigest)
        try NotebookFilePackage.verifyObjects(published, in: merge.file)
        let binding = try await cold.link(id)
        XCTAssertEqual(binding?.digest, published.digest)
        let pending = try await cold.loadPending(for: id)
        XCTAssertNil(pending)

        let peer = try NotebookStore(root: root.appendingPathComponent("B"))
        let received = try await peer.refreshExternalInk(id)
        XCTAssertEqual(received, [merge.book.pages[0].id])
        let fresh = try NotebookStore(root: root.appendingPathComponent("Reader"))
        _ = try await fresh.openWorkingFile(merge.file, external: true) { _ in [] }
        for store in [cold, peer, fresh] {
            try await store.saveWorkingFile(id)
            let repeated = try await store.refreshExternalInk(id)
            let after = try await store.snapshot(id)
            let dirty = try await store.hasUnpublishedEdits(id)
            XCTAssertTrue(repeated.isEmpty)
            XCTAssertEqual(after.pages, committed.pages)
            XCTAssertEqual(after.revision, committed.revision)
            XCTAssertFalse(dirty)
            XCTAssertEqual(try NotebookFilePackage.verifiedDigest(merge.file), published.digest)
        }
    }

    func testBackupDuringPendingMergeRestoresIndependentEditableLocalCopy() async throws {
        let root = try NativePackage.directory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let merge = try await interruptMerge(in: source)
        let id = merge.book.id
        let archive = root.appendingPathComponent("DuringMerge.ngbackup")
        do {
            let original = try NotebookStore(root: source.appendingPathComponent("A"))
            try await original.exportLibraryBackup(to: archive)
            let pending = try await original.loadPending(for: id)
            XCTAssertEqual(pending, merge.target, "Export must leave the source generation recoverable")
            XCTAssertEqual(try NotebookFilePackage.verifiedDigest(merge.file), merge.target.baseDigest)
        }
        // Only the archive survives. The provider, bookmarks and private
        // publication stage are unavailable to the restored copy.
        try fm.removeItem(at: source)
        let destination = root.appendingPathComponent("Restored")
        try await NotebookStore.restoreLibraryBackup(archive, to: destination)
        let restored = try NotebookStore(root: destination)
        let home = root.appendingPathComponent("Local")
        try await restored.prepareFileLibrary(in: home)
        let file = try await restored.workingFile(for: id)
        let copy = try XCTUnwrap(file)
        XCTAssertTrue(LocalDocuments.contains(copy, in: home))
        let pending = try await restored.loadPending(for: id)
        let dirty = try await restored.hasUnpublishedEdits(id)
        XCTAssertNil(pending)
        XCTAssertFalse(dirty)
        let extra = try mark(170)
        try await restored.append(extra, to: merge.book.pages[0].id)
        try await restored.saveWorkingFile(id)
        let clean = try await restored.hasUnpublishedEdits(id)
        XCTAssertFalse(clean)
        let reader = try NotebookStore(root: root.appendingPathComponent("Reader"))
        let opened = try await reader.openWorkingFile(copy) { _ in [] }
        XCTAssertEqual(opened, merge.book)
        let published = try await reader.snapshot(id)
        XCTAssertEqual(published.pages[0].strokes, merge.expected + [extra])
        XCTAssertEqual(published.revision, merge.target.targetRevision + 1)
    }
}
