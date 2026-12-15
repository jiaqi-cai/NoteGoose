// SPDX-License-Identifier: MPL-2.0
import CoreGraphics
import DocumentCore
import ExportEngine
import Foundation
import InkEngine
import NativeDocumentIO
import PDFEngine
@testable import Persistence
import XCTest

final class ImportConcurrencyTests: XCTestCase {
    private func makePDF(in directory: URL) throws -> URL {
        let pdf = directory.appendingPathComponent("Lecture.pdf")
        var box = CGRect(x: 0, y: 0, width: 180, height: 240)
        let writer = try XCTUnwrap(CGContext(pdf as CFURL, mediaBox: &box, nil))
        writer.beginPDFPage(nil)
        writer.fill(CGRect(x: 20, y: 50, width: 100, height: 40))
        writer.endPDFPage()
        writer.closePDF()
        return pdf
    }

    private func checkStaging(_ root: URL) throws {
        let staging = root.appendingPathComponent("ImportStaging")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
    }

    func testStagingSweepWaitsForActiveImportsAndPreservesUnrelatedItems() throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let active = try ImportWorkspace(library: base)
        let staging = active.directory.deletingLastPathComponent()
        let stale = staging.appendingPathComponent(UUID().uuidString + ".import", isDirectory: true)
        try fm.createDirectory(at: stale, withIntermediateDirectories: false)
        try Data([1, 2]).write(to: stale.appendingPathComponent("partial"))
        let sibling = staging.appendingPathComponent("other.import")
        try Data([3]).write(to: sibling)
        let link = staging.appendingPathComponent(UUID().uuidString + ".import")
        try fm.createSymbolicLink(at: link, withDestinationURL: base)
        ImportWorkspace.purgeAbandoned(in: base)
        XCTAssertTrue(fm.fileExists(atPath: active.directory.path))
        active.remove()
        ImportWorkspace.purgeAbandoned(in: base)
        XCTAssertFalse(fm.fileExists(atPath: stale.path))
        XCTAssertEqual(try Data(contentsOf: sibling), Data([3]))
        XCTAssertNoThrow(try fm.destinationOfSymbolicLink(atPath: link.path))
    }

    func testNativeImportRejectsAReplacedStagedAssetBeforeWriting() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = try NotebookStore(root: base.appendingPathComponent("Publisher"))
        let book = try await source.importPDF(try makePDF(in: base)) { try PDFSource.pages($0) }
        let file = base.appendingPathComponent("Export.ngexport")
        try await source.exportNative(book.id, to: file)
        let root = base.appendingPathComponent("Receiver")
        let receiver = try NotebookStore(root: root)
        do {
            _ = try await receiver.importNative(file) { input in
                let pages = try PDFSource.pages(input)
                try Data([0]).write(to: input, options: .atomic)
                return pages
            }
            XCTFail("The staged bytes changed during inspection")
        } catch NoteError.invalid { }
        let books = try await receiver.notebooks()
        XCTAssertTrue(books.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiver.asset(try XCTUnwrap(book.sourceHash)).path))
        try checkStaging(root)
    }

    /// A complete ink edit and a verified publication must finish before the
    /// import resumes. The blocking test callbacks time out even on regression.
    private func checkSave(_ store: NotebookStore, _ note: Notebook, _ url: URL) async throws {
        let saved = expectation(description: "editing remains available during import")
        let stroke = try HardPen().stroke([Sample(Point(20, 20), 0), Sample(Point(50, 35), 0.05)], brush: Brush())
        let save = Task {
            try await store.append(stroke, to: note.pages[0].id)
            _ = try await store.publishWorkingFile(note.id)
            let state = try NotebookFilePackage.read(url)
            try NotebookFilePackage.verifyObjects(state, in: url)
            XCTAssertEqual(state.manifest.revision, 1)
            saved.fulfill()
        }
        await fulfillment(of: [saved], timeout: 4)
        try await save.value
    }

    func testPausedPDFInspectionAllowsSaveAndConcurrentDeliveryFromAnotherWindow() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Library")
        let store = try NotebookStore(root: root)
        let book = try await store.createBlank(title: "Editing")
        let url = try await store.createWorkingFile(book.id, in: base)
        let pdf = try makePDF(in: base)
        let receipt = NotebookStore.Delivery(id: UUID(), hash: try NotebookStore.hash(pdf), title: "Lecture")
        let entered = expectation(description: "PDF inspection started")
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let pending = Task {
            try await store.importPDF(pdf, delivery: receipt) { input in
                entered.fulfill()
                guard resume.wait(timeout: .now() + 10) == .success else { throw CancellationError() }
                return try PDFSource.pages(input)
            }
        }
        await fulfillment(of: [entered], timeout: 4)
        try await checkSave(store, book, url)

        // The other window's startup sweep must leave the first staged file alone.
        let peer = try NotebookStore(root: root)
        let winner = try await peer.importPDF(pdf, delivery: receipt) { try PDFSource.pages($0) }
        resume.signal()
        let replay = try await pending.value
        XCTAssertEqual(replay.id, winner.id)
        let books = try await store.notebooks()
        XCTAssertEqual(Set(books.map(\.id)), [book.id, winner.id])
        XCTAssertEqual(try NotebookStore.hash(store.asset(receipt.hash)), receipt.hash)
        try checkStaging(root)
    }

    func testConcurrentAutomaticImportsPublishOncePerDestination() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Library"), output = base.appendingPathComponent("Files")
        let store = try NotebookStore(root: root), peer = try NotebookStore(root: root)
        let request = DocumentImportRequest(url: try makePDF(in: base), destination: output, deduplicate: true)
        let entered = expectation(description: "first import began inspecting")
        let started = expectation(description: "second batch started")
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let first = Task {
            await store.importDocuments([request], inspectPDF: { input in
                entered.fulfill()
                guard resume.wait(timeout: .now() + 10) == .success else { throw CancellationError() }
                return try PDFSource.pages(input)
            })
        }
        await fulfillment(of: [entered], timeout: 4)
        let second = Task {
            await peer.importDocuments([request], inspectPDF: { input in
                XCTFail("A matching request must recheck the published file before parsing")
                return try PDFSource.pages(input)
            }, progress: { if $0.phase == .importing { started.fulfill() } })
        }
        await fulfillment(of: [started], timeout: 4)
        resume.signal()
        let a = await first.value, b = await second.value
        XCTAssertTrue(a.failures.isEmpty && b.failures.isEmpty)
        XCTAssertEqual(a.imported.count, 1)
        XCTAssertEqual(b.imported.count, 0)
        XCTAssertEqual(b.skipped.count, 1)
        let catalog = try await store.notebooks()
        XCTAssertEqual(catalog.count, 1)
        XCTAssertEqual(try LocalDocuments.workingPackages(in: output).count, 1)
        try checkStaging(root)
    }

    func testPausedZIPAllowsSaveAndCancellationCleansTheBatch() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Library")
        let store = try NotebookStore(root: root)
        let book = try await store.createBlank(title: "Editing")
        let url = try await store.createWorkingFile(book.id, in: base)
        let zip = base.appendingPathComponent("Lecture.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-jq", zip.path, try makePDF(in: base).path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let hash = try NotebookStore.hash(zip)
        let entered = expectation(description: "ZIP extraction started")
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let pending = Task {
            await store.importDocuments([.init(url: zip, destination: base.appendingPathComponent("Output"))],
                inspectPDF: { try PDFSource.pages($0) }, progress: { event in
                    guard event.phase == .extracting else { return }
                    entered.fulfill()
                    XCTAssertEqual(resume.wait(timeout: .now() + 10), .success)
                })
        }
        await fulfillment(of: [entered], timeout: 4)
        try await checkSave(store, book, url)
        pending.cancel()
        resume.signal()
        let report = await pending.value
        XCTAssertTrue(report.canceled)
        XCTAssertTrue(report.imported.isEmpty && report.failures.isEmpty)
        XCTAssertEqual(try NotebookStore.hash(zip), hash)
        try checkStaging(root)
    }

    func testTruncatedZIPReportsLocalizedFailureAndRemovesTemporaryDirectory() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Library")
        let store = try NotebookStore(root: root)
        let zip = base.appendingPathComponent("Broken.zip")
        try Data([0x50, 0x4b]).write(to: zip)
        let report = await store.importDocuments([.init(url: zip, destination: base.appendingPathComponent("Output"))],
                                                 inspectPDF: { try PDFSource.pages($0) })
        XCTAssertFalse(report.canceled)
        XCTAssertEqual(report.failures.map(\.message), [NoteError.invalid("ZIP 文件不完整").localizedDescription])
        try checkStaging(root)
    }
}
