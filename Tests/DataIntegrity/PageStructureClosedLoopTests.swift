// SPDX-License-Identifier: MPL-2.0
import CSQLite
import DocumentCore
import ImageEngine
import InkEngine
import NativeDocumentIO
import NativeDocumentReader
@testable import Persistence
import XCTest

final class PageStructureClosedLoopTests: XCTestCase {
    private func pen(_ x: Double) throws -> Stroke {
        try NativePenModel().stroke([Sample(Point(x, 30), 0), Sample(Point(x + 20, 45), 0.12)], brush: Brush())
    }

    func testWorkingFileClosedLoopPreservesRecoveryResourcesAndCausalState() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root.appendingPathComponent("library"))
        let book = try await store.createBlank(title: "Closed loop")
        let page1 = book.pages[0]

        let inserted = try await store.edit(book, .insert(relativeTo: page1.id, side: .after, template: .blank)).notebook
        let page2 = inserted.pages[1]
        let image = try imageFixture(root)
        let picture = try PageImage.placed(image.resource, at: Point(30, 30), on: page2.mapping)
        let withImage = try await store.edit(inserted, .insertImage(page: page2.id, object: picture), image: image).notebook
        let withInk = try await store.edit(withImage, .createShape(page: page2.id,
                                        object: PageShape(kind: .line, start: Point(20, 20), end: Point(70, 50)))).notebook
        _ = try await store.edit(withInk, .deletePages([page2.id]))
        try await store.append(try pen(40), to: page1.id)

        let archive = try await store.structureArchive(for: book.id)
        XCTAssertEqual(archive.document, book.id)
        XCTAssertEqual(archive.pages.count, 1)
        XCTAssertEqual(archive.pages[0].id, page1.id)
        XCTAssertFalse(archive.pages[0].contentHash.isEmpty)
        XCTAssertEqual(archive.pages[0].resources, [])
        XCTAssertEqual(archive.tombstones.count, 1)
        let tombstone = try XCTUnwrap(archive.tombstones.first)
        XCTAssertEqual(tombstone.pageID, page2.id)
        XCTAssertTrue(tombstone.contentHash.count == 64)
        XCTAssertEqual(tombstone.recovery.images.map(\.resource.hash), [image.resource.hash])
        XCTAssertTrue(tombstone.resources.contains(StructureResource(kind: "image", hash: image.resource.hash)))

        let files = root.appendingPathComponent("Files", isDirectory: true)
        let file = try await store.createWorkingFile(book.id, in: files)
        let state = try NotebookFilePackage.read(file)
        XCTAssertEqual(state.manifest.version, 16)
        let manifestArchive = try XCTUnwrap(state.manifest.pageStructure)
        XCTAssertEqual(manifestArchive.size > 0, true)
        XCTAssertTrue(state.manifest.entries.contains { $0.kind == .image && $0.key == image.resource.hash },
                      "the deleted page's independent image must stay referenced in the package")
        try NotebookFilePackage.verifyObjects(state, in: file)

        let archiveData = try XCTUnwrap(try NotebookFilePackage.readPageStructure(state.manifest, in: file))
        let decoded = try PropertyListDecoder().decode(PageStructureArchive.self, from: archiveData)
        XCTAssertEqual(decoded.document, book.id)
        XCTAssertEqual(decoded.pages.map(\.id), [page1.id])
        XCTAssertEqual(decoded.tombstones, archive.tombstones)

        let staging = root.appendingPathComponent("Copy", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try NotebookFilePackage.copyPublication(state, from: file, to: staging)
        let copied = try NotebookFilePackage.read(staging)
        let copiedArchive = try XCTUnwrap(try NotebookFilePackage.readPageStructure(copied.manifest, in: staging))
        XCTAssertEqual(copiedArchive, archiveData)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: try NotebookFilePackage.objects(staging).appendingPathComponent(image.resource.hash).path))

        let scratch = root.appendingPathComponent("Unpack", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let unpacked = try NativePackage.unpack(file, in: scratch)
        XCTAssertEqual(unpacked.pageStructure, state.manifest.pageStructure)
        XCTAssertEqual(try Data(contentsOf: scratch.appendingPathComponent("structure")), archiveData)
        let imageIndex = try XCTUnwrap(unpacked.entries.firstIndex {
            $0.kind == .image && $0.key == image.resource.hash
        })
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: scratch.appendingPathComponent(String(imageIndex)).path))

        // A stale cleanup list must not delete the recovery image: it is still
        // referenced by the current manifest.
        NotebookFilePackage.retire([unpacked.entries[imageIndex]], after: state, in: file)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: try NotebookFilePackage.objects(file).appendingPathComponent(image.resource.hash).path))

        // Cold SQLite reopen keeps the clock, deletion history and content hash.
        let cold = try NotebookStore(root: root.appendingPathComponent("library"))
        let coldArchive = try await cold.structureArchive(for: book.id)
        XCTAssertEqual(coldArchive.tombstones, archive.tombstones)
        XCTAssertEqual(coldArchive.pages[0].contentHash, archive.pages[0].contentHash)
        let clockBefore = try await cold.structureClock(for: book.id)
        try await cold.saveWorkingFile(book.id)
        let clockAfter = try await cold.structureClock(for: book.id)
        XCTAssertEqual(clockBefore, clockAfter, "re-save with no edit must not create a new edit event")
        let afterSaveArchive = try await cold.structureArchive(for: book.id)
        XCTAssertEqual(afterSaveArchive, coldArchive)

        // Cold open of the working file in a fresh library imports the archive,
        // keeps the independent recovery resource, and can continue editing.
        let fresh = try NotebookStore(root: root.appendingPathComponent("fresh"))
        let opened = try await fresh.openWorkingFile(file) { _ in [] }
        let freshArchive = try await fresh.structureArchive(for: opened.id)
        XCTAssertEqual(freshArchive.tombstones.count, 1)
        XCTAssertEqual(freshArchive.tombstones[0].recovery.images.first?.resource.hash, image.resource.hash)
        XCTAssertEqual(try NotebookStore.hash(fresh.imageURL(image.resource.hash)), image.resource.hash)
        XCTAssertEqual(freshArchive.pages[0].contentHash, archive.pages[0].contentHash)
        let freshState = try await fresh.mergeState(for: opened.id)
        let deletedKey = tombstone.pageID.uuidString
        XCTAssertTrue(freshState.pages[deletedKey]?.hasDeleteHistory == true)
        XCTAssertTrue(freshState.pages[deletedKey]?.receivedContent.candidates.contains {
            $0.value == tombstone.contentHash
        } == true)
        let freshReplicaValue = try await fresh.structureReplica(for: opened.id)
        let freshReplica = try XCTUnwrap(freshReplicaValue)
        let freshClockBefore = try await fresh.structureClock(for: opened.id)
        try await fresh.append(try pen(80), to: opened.pages[0].id)
        let freshClockAfter = try await fresh.structureClock(for: opened.id)
        XCTAssertEqual(freshClockAfter.values[freshReplica] ?? 0,
                       (freshClockBefore.values[freshReplica] ?? 0) + 1)
        let edited = try await fresh.structureArchive(for: opened.id)
        XCTAssertNotEqual(edited.pages[0].contentHash, freshArchive.pages[0].contentHash)
    }
}
