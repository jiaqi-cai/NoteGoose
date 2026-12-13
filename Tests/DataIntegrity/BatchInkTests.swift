import DocumentCore
import Foundation
import InkEngine
import NativeDocumentIO
@testable import Persistence
import XCTest

final class BatchInkTests: XCTestCase {
    private func mark(_ x:Int) throws -> Stroke {
        try HardPen().stroke([Sample(Point(Double(x),20),0),Sample(Point(Double(x)+20,30),0.1)],brush:Brush())
    }

    func testBatchSavesEveryStrokeBeforePublicationAndDropsMissingAudio() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:root) }
        let store = try NotebookStore(root:root)
        let note = try await store.createBlank(title:"Batch")
        let page = note.pages[0]
        var items = [PendingInk]()
        for i in 0..<50 {
            items.append(PendingInk(page:page,stroke:try mark(i),document:note.id,
                                    stamp:i == 7 ? AudioStamp(clip:UUID(),offsetMS:10) : nil))
        }
        let report = try await store.append(items)
        XCTAssertEqual(report.saved,50)
        XCTAssertTrue(report.audioDropped)
        let strokes = try await store.strokes(on:page.id)
        let snapshot = try await store.snapshot(note.id)
        XCTAssertEqual(strokes.count,50)
        XCTAssertEqual(snapshot.revision,50)
    }
}
