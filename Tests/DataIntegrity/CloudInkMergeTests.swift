// SPDX-License-Identifier: MPL-2.0
import Foundation
import CoreGraphics
import PDFEngine
import DocumentCore
import NativeDocumentIO
import InkEngine
@testable import Persistence
import XCTest

extension LiveInkTests {
    func mark(_ x:Int) throws -> Stroke {
        try HardPen().stroke([Sample(Point(Double(x),30),0),Sample(Point(Double(x)+50,40),0.1)],brush:Brush())
    }
    func pair(_ root:URL, count:Int = 1) async throws -> (NotebookStore,NotebookStore,Notebook,URL,URL) {
        let part = "com~apple~CloudDocs"
        let first = try NotebookStore.blankWorkingFile(in:root.appendingPathComponent("One/"+part))
        let a = try NotebookStore(root:root.appendingPathComponent("A"))
        let doc = try await a.openWorkingFile(first,external:true){_ in []}
        for i in 0..<count { try await a.append(mark(i),to:doc.pages[0].id) }
        try await a.saveWorkingFile(doc.id)
        let second = root.appendingPathComponent("Two/"+part+"/"+first.lastPathComponent)
        try FileManager.default.createDirectory(at:second.deletingLastPathComponent(),withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:first,to:second)
        let b = try NotebookStore(root:root.appendingPathComponent("B"))
        _ = try await b.openWorkingFile(second,external:true){_ in []}
        return (a,b,doc,first,second)
    }
    func testBothPublishedFourFromFortyEight() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:base) }
        let (a,b,doc,one,two) = try await pair(base,count:48)
        let page = doc.pages[0].id
        let initial = try await a.strokes(on:page)
        let left = try (60..<64).map(mark), right = try (91..<95).map(mark)
        for (store,strokes) in [(a,left),(b,right)] {
            for s in strokes { try await store.append(s,to:page); try await store.saveWorkingFile(doc.id) }
        }
        try FileManager.default.removeItem(at:one)
        try FileManager.default.copyItem(at:two,to:one)
        let received = try await a.refreshExternalInk(doc.id)
        XCTAssertEqual(received,[page])
        let again = try await a.refreshExternalInk(doc.id)
        XCTAssertTrue(again.isEmpty)
        let merged = try await a.strokes(on:page)
        XCTAssertEqual(merged.count,56)
        XCTAssertEqual(Array(merged.prefix(48)),initial)
        XCTAssertEqual(Set(merged.map(\.id)),Set((initial+left+right).map(\.id)))
        let cold=try NotebookStore(root:base.appendingPathComponent("Fresh"))
        _ = try await cold.openWorkingFile(one){_ in []}
        let actual = try await cold.strokes(on:page)
        XCTAssertEqual(actual.map(\.id),merged.map(\.id))
    }
}


extension LiveInkTests {
    func testReceivedDeletionDoesNotBlockEarlierUndoOrResurrectOnRedo() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:base) }
        let (a,b,doc,one,two) = try await pair(base,count:2)
        let page = doc.pages[0].id
        let rows = try await a.strokes(on:page)
        _ = try await b.edit(doc,.eraseStrokes(page:page,ids:[rows[1].id]))
        try await b.saveWorkingFile(doc.id)
        _ = try await a.mergeCloudVersion(two,into:doc.id)
        _ = try await a.edit(doc,.undo)
        try await a.saveWorkingFile(doc.id)
        let undone = try await a.strokes(on:page)
        XCTAssertTrue(undone.isEmpty)
        _ = try await a.edit(doc,.redo)
        try await a.saveWorkingFile(doc.id)
        let cold = try NotebookStore(root:base.appendingPathComponent("C"))
        _ = try await cold.openWorkingFile(one){_ in []}
        let redone = try await cold.strokes(on:page)
        XCTAssertEqual(redone,[rows[0]])
    }

    func testStructuralRoundTripKeepsErasureAndDifferentDocumentCannotJoin() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:base) }
        let (a,_,doc,one,two) = try await pair(base)
        let page = doc.pages[0].id
        let rows = try await a.strokes(on:page)
        _ = try await a.edit(doc,.eraseStrokes(page:page,ids:rows.map(\.id)))
        try await a.saveWorkingFile(doc.id)
        let added = try await a.edit(doc,.insert(relativeTo:page,side:.after,template:.grid))
        try await a.saveWorkingFile(doc.id)
        _ = try await a.edit(added.notebook,.undo)
        try await a.saveWorkingFile(doc.id)
        _ = try await a.mergeCloudVersion(two,into:doc.id)
        let current = try await a.strokes(on:page)
        XCTAssertTrue(current.isEmpty)
        let digest = try NotebookFilePackage.verifiedDigest(one)
        let foreign = try NotebookStore.blankWorkingFile(in:base.appendingPathComponent("Different"))
        do { _ = try await a.mergeCloudVersion(foreign,into:doc.id); XCTFail("Foreign package accepted") } catch {}
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(one),digest)
    }

    func testConflictingInkVersionRetainsPDFThroughBackup() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:root) }
        let pdf = root.appendingPathComponent("Sample.pdf")
        var box = CGRect(x:0,y:0,width:180,height:240)
        let writer = try XCTUnwrap(CGContext(pdf as CFURL,mediaBox:&box,nil))
        writer.beginPDFPage(nil); writer.fill(CGRect(x:10,y:10,width:20,height:20))
        writer.endPDFPage(); writer.closePDF()
        let a = try NotebookStore(root:root.appendingPathComponent("A"))
        let b = try NotebookStore(root:root.appendingPathComponent("B"))
        let doc = try await a.importPDF(pdf) { try PDFSource.pages($0) }
        let page = doc.pages[0].id, line = try mark(10)
        try await a.append(line,to:page)
        let cloud = root.appendingPathComponent("A/com~apple~CloudDocs")
        try FileManager.default.createDirectory(at:cloud,withIntermediateDirectories:true)
        let file = try await a.createWorkingFile(doc.id,in:cloud,external:true)
        let other = root.appendingPathComponent("B/com~apple~CloudDocs/"+file.lastPathComponent)
        try FileManager.default.createDirectory(at:other.deletingLastPathComponent(),withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:file,to:other)
        _ = try await b.openWorkingFile(other,external:true) { try PDFSource.pages($0) }
        _ = try await a.edit(doc,.recolorInk(page:page,ids:[line.id],color:.blue))
        _ = try await b.edit(doc,.eraseStrokes(page:page,ids:[line.id]))
        try await a.saveWorkingFile(doc.id)
        try await b.saveWorkingFile(doc.id)
        _ = try await a.mergeCloudVersion(other,into:doc.id)
        let versions = try await a.versions(of:doc.id)
        let v = try XCTUnwrap(versions.first)
        let archive = root.appendingPathComponent("Library.ngbackup")
        try await a.exportLibraryBackup(to:archive)
        let restored = root.appendingPathComponent("Restored")
        try await NotebookStore.restoreLibraryBackup(archive,to:restored)
        let c = try NotebookStore(root:restored)
        let recovered = try await c.versionSnapshot(v.id,of:doc.id)
        XCTAssertEqual(recovered.pages[0].strokes,[line.recolored(.blue)])
        let live = try await c.strokes(on:page)
        XCTAssertTrue(live.isEmpty)
    }
}
