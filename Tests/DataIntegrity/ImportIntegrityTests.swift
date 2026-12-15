// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import Foundation
import InkEngine
import NativeDocumentIO
import PDFEngine
import Persistence
import XCTest

final class ImportIntegrityTests: XCTestCase {
    private let fm = FileManager.default

    private func mark() throws -> Stroke {
        try HardPen().stroke([Sample(Point(20,20),0),Sample(Point(30,35),0.05)],brush:Brush())
    }

    func testExternalImportTakesOnlyCurrentObjectsAndRetriesMissingObject() async throws {
        let base = try NativePackage.directory()
        defer { try? fm.removeItem(at:base) }
        let publisher = try NotebookStore(root:base.appendingPathComponent("Publisher"))
        let note = try await publisher.createBlank(title:"Provider")
        let file = try await publisher.createWorkingFile(note.id,in:base.appendingPathComponent("Shared"))
        let foreign = file.appendingPathComponent("Objects/"+String(repeating:"f",count:64))
        try Data("Other version".utf8).write(to:foreign)
        let ink = try mark()
        try await publisher.append(ink,to:note.pages[0].id)
        try await publisher.saveWorkingFile(note.id)
        let live = try NotebookFilePackage.read(file)
        let object = file.appendingPathComponent("Objects/"+(try XCTUnwrap(live.manifest.entries.first)).sha256)
        let bytes = try Data(contentsOf:object)
        try fm.removeItem(at:object)
        let receiver = try NotebookStore(root:base.appendingPathComponent("Receiver"))
        let destination = base.appendingPathComponent("Local")
        let request = DocumentImportRequest(url:file,destination:destination)
        let broken = await receiver.importDocuments([request],inspectPDF:{ try PDFSource.pages($0) })
        XCTAssertEqual(broken.failures.count,1)
        XCTAssertTrue(broken.imported.isEmpty)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath:destination.path).isEmpty)
        let empty = try await receiver.notebooks()
        XCTAssertTrue(empty.isEmpty)
        try bytes.write(to:object)
        let repaired = await receiver.importDocuments([request],inspectPDF:{ try PDFSource.pages($0) })
        XCTAssertEqual(repaired.failures,[])
        XCTAssertEqual(repaired.imported.count,1)
        let copy = try XCTUnwrap(repaired.imported.first?.url)
        let cold = try NotebookStore(root:base.appendingPathComponent("Fresh"))
        let reopened = try await cold.openWorkingFile(copy) { try PDFSource.pages($0) }
        let saved = try await cold.snapshot(reopened.id)
        XCTAssertEqual(saved.revision,1)
        XCTAssertEqual(saved.pages.first?.strokes,[ink])
        let copied = try fm.contentsOfDirectory(atPath:copy.appendingPathComponent("Objects").path)
        var expected = Set(live.manifest.entries.map(\.sha256))
        if let structure = live.manifest.pageStructure { expected.insert(structure.sha256) }
        XCTAssertEqual(Set(copied), expected)
        XCTAssertEqual(try Data(contentsOf:foreign),Data("Other version".utf8))
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file),live.digest)
    }

    func testTruncationHashAndRecordValidationLeaveNoPartialDocument() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at:root) }
        let store = try NotebookStore(root:root.appendingPathComponent("Library"))
        let note = try await store.createBlank(title:"Keep")
        let ink = try mark()
        try await store.append(ink,to:note.pages[0].id)
        let file = root.appendingPathComponent("original.ngexport")
        try await store.exportNative(note.id,to:file)
        let bytes = try Data(contentsOf:file)
        var badDigest = bytes
        badDigest[badDigest.count - 1] ^= 1
        var badLength = bytes
        badLength[NativePackage.magic.count] = 0xff

        // Supply a valid envelope whose page identity disagrees with the manifest.
        let different = NotePage(mapping:note.pages[0].mapping,sourceIndex:nil)
        let snapshot = DocumentSnapshot(document:note,revision:1,pages:[CommittedPage(page:different,strokes:[])])
        let wrong = root.appendingPathComponent("wrong-page.ngexport")
        try NativePackage.write(snapshot,pdf:store.asset,image:store.imageURL,to:wrong)

        let damaged = [Data(bytes.dropLast()),bytes + Data([0]),badDigest,badLength,try Data(contentsOf:wrong)]
        for (index, data) in damaged.enumerated() {
            let url = root.appendingPathComponent("damaged-\(index).ngexport")
            try data.write(to:url)
            do {
                _ = try await store.importNative(url,copyIfPresent:true) { try PDFSource.pages($0) }
                XCTFail("Imported damaged exchange file \(index)")
            } catch is NoteError {}
            let catalog = try await store.notebooks()
            XCTAssertEqual(catalog,[note])
        }
        let cold = try NotebookStore(root:root.appendingPathComponent("Library"))
        let retained = try await cold.snapshot(note.id)
        XCTAssertEqual(retained.revision,1)
        XCTAssertEqual(retained.pages.first?.strokes,[ink])

        // Rejecting every input, including valid files, must not pass this test.
        let copy = try await cold.importNative(file,copyIfPresent:true) { try PDFSource.pages($0) }
        XCTAssertNotEqual(copy.id,note.id)
        let imported = try await cold.strokes(on:copy.pages[0].id)
        XCTAssertEqual(imported.map(\.placedContours),[ink.placedContours])
    }
}
