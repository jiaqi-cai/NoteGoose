// SPDX-License-Identifier: MPL-2.0
import CoreGraphics
import DocumentCore
import DocumentThumbnail
import ExportEngine
import Foundation
import InkEngine
import InkGeometry
import NativeDocumentIO
import PDFEngine
import Persistence
import XCTest

final class PageIntegrityTests: XCTestCase {
    private enum DeletedTargetCase { case published, unpublished, replaced }

    private func cloudUndoTargets(_ scenario: DeletedTargetCase) async throws {
        let root = try NativePackage.directory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let library = root.appendingPathComponent("A")
        let a = try NotebookStore(root: library)
        let blank = try await a.createBlank(title: "Targets")
        let id = blank.id, first = blank.pages[0].id
        let note = try await a.edit(blank, .insert(relativeTo: first, side: .after, template: .blank)).notebook
        let last = note.pages[1].id
        func headings(_ title: String, _ page: UUID) -> NotebookContents {
            NotebookContents(headings: [NotebookHeading(title: title, depth: 0, pageID: page)], sources: [])
        }
        let original = headings("Restore on undo", last)
        func setInitialTargets() async throws {
            _ = try await a.edit(note, .editContents(page: last, before: nil, after: original))
            try await a.perform(.setCover(id, page: last))
        }
        if scenario != .unpublished { try await setInitialTargets() }
        let folder = root.appendingPathComponent("One/com~apple~CloudDocs")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let one = try await a.createWorkingFileInBackground(id, in: folder, external: true)
        let two = root.appendingPathComponent("Two/com~apple~CloudDocs/" + one.lastPathComponent)
        try fm.createDirectory(at: two.deletingLastPathComponent(), withIntermediateDirectories: true)
        func deliver(_ from: URL, _ to: URL) throws {
            if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
            try fm.copyItem(at: from, to: to)
        }
        try deliver(one, two)
        let b = try NotebookStore(root: root.appendingPathComponent("B"))
        _ = try await b.openWorkingFile(two, external: true) { _ in [] }
        if scenario == .unpublished { try await setInitialTargets() }
        _ = try await a.edit(note, .delete(last))
        _ = try await a.publishWorkingFile(id)
        let removed = try NotebookFilePackage.read(one)
        XCTAssertNil(removed.manifest.document.coverPageID)
        XCTAssertFalse(removed.manifest.document.contents?.headings.contains { $0.pageID == last } == true)
        let clean = try await a.hasUnpublishedEdits(id)
        XCTAssertFalse(clean)
        _ = try await a.publishWorkingFile(id)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(one), removed.digest)
        try deliver(one, two)
        _ = try await b.refreshExternalInkInBackground(id)
        let remote = try await b.notebook(id)
        XCTAssertEqual(remote.pages.map(\.id), [first])
        let replacement = headings("Use instead", first)
        let bookmark = ReadingBookmark(title: "Shared", point: Point(40, 40), alignment: Point(0.5, 0.5), zoom: 1)
        _ = try await b.edit(remote, .updateBookmark(page: first, before: nil, after: bookmark))
        if scenario == .replaced {
            let current = try await b.notebook(id)
            _ = try await b.edit(current, .editContents(page: first, before: current.contents, after: replacement))
            try await b.perform(.setCover(id, page: first))
        }
        _ = try await b.publishWorkingFile(id)
        try deliver(two, one)
        _ = try await a.refreshExternalInkInBackground(id)

        let restarted = try NotebookStore(root: library)
        let before = try await restarted.openWorkingFile(one, external: true) { _ in [] }
        let restored = try await restarted.edit(before, .undo).notebook
        let expectedCover = scenario == .replaced ? first : last
        let expectedOutline = scenario == .replaced ? replacement : original
        XCTAssertEqual(restored.pages.map(\.id), [first, last])
        XCTAssertEqual(restored.pages[0].bookmarks, [bookmark])
        XCTAssertEqual(restored.coverPageID, expectedCover)
        XCTAssertEqual(restored.contents, expectedOutline)
        _ = try await restarted.publishWorkingFile(id)
        try deliver(one, two)
        _ = try await b.refreshExternalInkInBackground(id)
        let after = try await b.notebook(id)
        XCTAssertEqual(after, restored)
        let fresh = try NotebookStore(root: root.appendingPathComponent("Reader"))
        let reopened = try await fresh.openWorkingFile(two) { _ in [] }
        XCTAssertEqual(reopened, restored)
        let dirty = try await b.hasUnpublishedEdits(id)
        XCTAssertFalse(dirty)
    }

    func testCloudDeletionKeepsCoverAndOutlineForColdUndo() async throws {
        try await cloudUndoTargets(.published)
    }

    func testCloudDeletionKeepsUnpublishedTargetsAcrossRemoteBookmarkEdit() async throws {
        try await cloudUndoTargets(.unpublished)
    }

    func testCloudUndoKeepsNewRemoteCoverAndOutline() async throws {
        try await cloudUndoTargets(.replaced)
    }

    // The fourth byte of an RGBX pixel and any row padding are unspecified.
    private func visibleRGB(_ image: CGImage) throws -> Data {
        let bytes = try XCTUnwrap(image.dataProvider?.data as Data?)
        guard image.alphaInfo == .noneSkipLast, image.bitsPerPixel == 32,
              bytes.count >= image.bytesPerRow * image.height else {
            throw NoteError.invalid("Expected an RGBX thumbnail")
        }
        var rgb = Data(capacity: image.width * image.height * 3)
        for row in 0..<image.height {
            for column in 0..<image.width {
                let index = row * image.bytesPerRow + column * 4
                rgb.append(contentsOf: bytes[index..<(index + 3)])
            }
        }
        return rgb
    }

    private func redInkPixels(_ image: CGImage, pageHeight: Double) throws -> Int {
        let pixels = try XCTUnwrap(image.dataProvider?.data as Data?)
        guard image.bitsPerPixel == 32, pixels.count >= image.bytesPerRow * image.height else {
            XCTFail("Unexpected thumbnail format")
            return 0
        }
        var red = 0, misplaced = 0
        let scale = CGFloat(image.height) / CGFloat(pageHeight)
        for row in 0..<image.height {
            for column in 0..<image.width {
                let offset = row * image.bytesPerRow + column * 4
                if Int(pixels[offset]) > Int(pixels[offset+1]) + 50 && Int(pixels[offset]) > Int(pixels[offset+2]) + 50 {
                    red += 1
                    if !(70...205).contains(CGFloat(column)/scale) || !(50...70).contains(CGFloat(row)/scale) {
                        misplaced += 1
                    }
                }
            }
        }
        XCTAssertEqual(misplaced,0)
        return red
    }

    func testPageIdentityCoverAndVectorExportAfterColdDeleteUndoRedo() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:root) }
        let folder = root.appendingPathComponent("index")
        let file = try NotebookStore.blankWorkingFile(in:root.appendingPathComponent("Files"),paper:.grid)
        var brush = Brush()
        brush.width = 6
        let samples = [Sample(Point(80,60),0,pressure:0.75), Sample(Point(195,60),0.12,pressure:0.75)]
        let ink = try HardPen().stroke(samples,brush:brush).recolored(.red)
        let store = try NotebookStore(root:folder)
        let book = try await store.openWorkingFile(file) { try PDFSource.pages($0) }
        let originalPage = try XCTUnwrap(book.pages.first)
        let original = originalPage.id
        let pageHeight = originalPage.mapping.height
        try await store.append(ink,to:original)
        let rule = try await store.edit(book,.insert(relativeTo:original,side:.before,template:.ruled))
        let quick = try await store.edit(rule.notebook,.insert(relativeTo:original,side:.after,template:.grid))
        let copy = try await store.edit(quick.notebook,.duplicate(original))
        let moved = try await store.edit(copy.notebook,.move(original,to:3))
        try await store.perform(.setCover(book.id,page:original))
        let deleted = try await store.edit(moved.notebook,.delete(original))
        try await store.saveWorkingFile(book.id)
        let fallback = try await DocumentThumbnail.render(file,pixels:512)
        XCTAssertEqual(try redInkPixels(fallback, pageHeight: pageHeight),0)

        // Undo and redo must still work when a different store reopens the deletion.
        let cold = try NotebookStore(root:folder)
        let first = try await cold.openWorkingFile(file) { try PDFSource.pages($0) }
        XCTAssertEqual(first,deleted.notebook)
        let undo = try await cold.edit(first,.undo)
        let redo = try await cold.edit(undo.notebook,.redo)
        XCTAssertEqual(redo.notebook,first)
        _ = try await cold.edit(redo.notebook,.undo)
        try await cold.saveWorkingFile(book.id)

        // Rebuild from the working document so a stale local index cannot hide lost edits.
        let fresh = try NotebookStore(root:root.appendingPathComponent("rebuilt"))
        let imported = try await fresh.openWorkingFile(file) { try PDFSource.pages($0) }
        let snapshot = try await fresh.snapshot(imported.id)
        XCTAssertEqual(snapshot.revision,10)
        XCTAssertEqual(imported.pages.map(\.id),[rule.focus,copy.focus,quick.focus,original])
        XCTAssertEqual(imported.pages.map(\.paper),[.ruled,.grid,.grid,.grid])
        XCTAssertEqual(imported.coverPageID,original)
        XCTAssertEqual(snapshot.pages.map { $0.strokes.count },[0,1,0,1])
        guard snapshot.pages.count == 4 else { return XCTFail("Expected four pages after undo") }
        let clone = try XCTUnwrap(snapshot.pages[1].strokes.first)
        XCTAssertNotEqual(clone.id,ink.id)
        XCTAssertEqual(clone.frozenPath,ink.frozenPath)
        XCTAssertEqual(snapshot.pages[3].strokes,[ink])

        let output = root.appendingPathComponent("ordered.pdf")
        try VectorPDF.write(snapshot,original:nil,to:output)
        let pages = try PDFSource.pages(output)
        guard pages.count == snapshot.pages.count else { return XCTFail("Expected four exported pages") }
        let renderer = ThumbnailRenderer()
        let cover = try await DocumentThumbnail.render(file,pixels:512)
        for (i,record) in snapshot.pages.enumerated() {
            let preview = try await renderer.image(page:record.page,url:nil,strokes:record.strokes,longestSide:512)
            let exported = try await renderer.image(page:pages[i],url:output,strokes:[],longestSide:512)
            let visible = [1,3].contains(i)
            XCTAssertEqual(try redInkPixels(preview, pageHeight: pageHeight) > 50,visible)
            XCTAssertEqual(try redInkPixels(exported, pageHeight: pageHeight) > 50,visible)
            if record.page.id == original {
                XCTAssertEqual(cover.width, preview.width)
                XCTAssertEqual(cover.height, preview.height)
                XCTAssertEqual(try visibleRGB(cover), try visibleRGB(preview))
            }
        }
    }
}
