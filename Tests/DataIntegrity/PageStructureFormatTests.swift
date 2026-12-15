// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import NativeDocumentIO
import NativeDocumentReader
import XCTest

final class PageStructureFormatTests: XCTestCase {
    private struct ArchiveFixture: Codable, Equatable {
        var document: Notebook
        var pages: [CommittedPage]
        var tombstones: [UUID]
        var recovery: [CommittedPage]
    }

    private func fixture() throws -> (ArchiveFixture, DocumentSnapshot, Data) {
        let page = NotePage(mapping: try PageMapping(crop: PageBox(width: 595, height: 842)),
                            sourceIndex: nil)
        let committed = CommittedPage(page: page, strokes: [])
        let note = Notebook(id: UUID(), title: "Structure", sourceHash: nil, pages: [page])
        let snapshot = DocumentSnapshot(document: note, revision: 3, pages: [committed],
                                        audio: [], cues: [], tags: [])
        let archive = ArchiveFixture(document: note, pages: [committed],
                                     tombstones: [UUID()], recovery: [committed])
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return (archive, snapshot, try encoder.encode(archive))
    }

    func testV16PageStructureRoundTripColdReadAndCopyPublication() throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:base) }
        let folder = base.appendingPathComponent("Doc.notegoose", isDirectory: true)
        let (archive, snapshot, archiveData) = try fixture()
        let writer = UUID()
        let state = try NotebookFilePackage.write(snapshot, at: folder, replacing: nil, writer: writer,
                                                  position: nil, pdf: { _ in base },
                                                  image: { _ in base }, audio: { _ in base },
                                                  pageStructure: archiveData)
        XCTAssertEqual(state.manifest.version, NativePackage.pageStructureVersion)
        XCTAssertEqual(state.manifest.pageStructure?.size, archiveData.count)

        let cold = try NotebookFilePackage.read(folder)
        XCTAssertEqual(cold.manifest.document, snapshot.document)
        XCTAssertEqual(cold.manifest.version, 16)
        try NotebookFilePackage.verifyObjects(cold, in: folder)

        let read = try XCTUnwrap(try NotebookFilePackage.readPageStructure(cold.manifest, in: folder))
        XCTAssertEqual(read, archiveData)
        let decoded = try PropertyListDecoder().decode(ArchiveFixture.self, from: read)
        XCTAssertEqual(decoded, archive)
        XCTAssertEqual(decoded.pages.first?.page, snapshot.pages.first?.page)
        XCTAssertEqual(decoded.recovery.first?.page, snapshot.pages.first?.page)

        let staging = base.appendingPathComponent("Copy", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try NotebookFilePackage.copyPublication(cold, from: folder, to: staging)
        let copied = try NotebookFilePackage.read(staging)
        let copiedData = try XCTUnwrap(try NotebookFilePackage.readPageStructure(copied.manifest, in: staging))
        XCTAssertEqual(copiedData, archiveData)
        XCTAssertEqual(copied.manifest.version, 16)
    }

    func testV15PackageHasNoPageStructureAndV15WithStructureIsRejected() throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:base) }
        let folder = base.appendingPathComponent("Old.notegoose", isDirectory: true)
        let (_, snapshot, archiveData) = try fixture()
        let old = try NotebookFilePackage.write(snapshot, at: folder, replacing: nil, writer: UUID(),
                                                position: nil, pdf: { _ in base },
                                                image: { _ in base }, audio: { _ in base })
        XCTAssertLessThan(old.manifest.version, NativePackage.pageStructureVersion)
        XCTAssertNil(try NotebookFilePackage.readPageStructure(old.manifest, in: folder))

        var invalid = old.manifest
        invalid.version = 15
        invalid.pageStructure = NativePackage.ClockEntry(
            sha256: String(repeating: "a", count: 64), size: 1)
        XCTAssertThrowsError(try NativePackage.validateManifest(invalid))

        var valid = old.manifest
        valid.pageStructure = NativePackage.ClockEntry(
            sha256: String(repeating: "b", count: 64), size: archiveData.count)
        valid.version = 16
        XCTAssertNoThrow(try NativePackage.validateManifest(valid))
    }

    func testCorruptStructureObjectFailsVerificationAndRead() throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:base) }
        let folder = base.appendingPathComponent("Corrupt.notegoose", isDirectory: true)
        let (_, snapshot, archiveData) = try fixture()
        let state = try NotebookFilePackage.write(snapshot, at: folder, replacing: nil, writer: UUID(),
                                                  position: nil, pdf: { _ in base },
                                                  image: { _ in base }, audio: { _ in base },
                                                  pageStructure: archiveData)
        let target = try NotebookFilePackage.objects(folder)
            .appendingPathComponent(try XCTUnwrap(state.manifest.pageStructure?.sha256))
        try FileManager.default.removeItem(at: target)
        XCTAssertThrowsError(try NotebookFilePackage.verifyObjects(state, in: folder))
        XCTAssertThrowsError(try NotebookFilePackage.readPageStructure(state.manifest, in: folder))
    }

    func testOversizedStructureObjectIsRejectedWithoutReplacingExistingPackage() throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:base) }
        let folder = base.appendingPathComponent("Limit.notegoose", isDirectory: true)
        let (_, snapshot, archiveData) = try fixture()
        let state = try NotebookFilePackage.write(snapshot, at: folder, replacing: nil, writer: UUID(),
                                                  position: nil, pdf: { _ in base },
                                                  image: { _ in base }, audio: { _ in base },
                                                  pageStructure: archiveData)
        let oldDigest = try NotebookFilePackage.verifiedDigest(folder)
        let oversized = Data(count: NativePackage.maxPage + 1)
        XCTAssertThrowsError(try NotebookFilePackage.write(snapshot, at: folder, replacing: state,
                                                           writer: UUID(), position: nil,
                                                           pdf: { _ in base }, image: { _ in base },
                                                           audio: { _ in base }, pageStructure: oversized))
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(folder), oldDigest)
        XCTAssertEqual(try NotebookFilePackage.read(folder).manifest.version, 16)
    }
}
