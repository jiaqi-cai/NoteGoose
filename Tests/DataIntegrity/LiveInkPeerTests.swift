// SPDX-License-Identifier: MPL-2.0
import AudioEngine
import AVFoundation
import CoreGraphics
import DocumentCore
import Foundation
import ImageEngine
import ImageIO
import NativeDocumentIO
@testable import Persistence
import XCTest

extension LiveInkTests {
    // All provider locations are disposable directories beneath the test
    // root. Capture both publications before switching either device's file.
    private func publication(_ source:URL, beside original:URL? = nil) throws -> URL {
        let folder = (original ?? source).deletingLastPathComponent()
        let version = folder.appendingPathComponent(UUID().uuidString+".notegoose",isDirectory:true)
        try FileManager.default.copyItem(at:source,to:version)
        return version
    }

    private func commit(_ store:NotebookStore, _ doc:Notebook, _ command:PageCommand) async throws -> URL {
        _ = try await store.edit(doc,command)
        try await store.saveWorkingFile(doc.id)
        let file = try await store.workingFile(for:doc.id)
        return try publication(XCTUnwrap(file))
    }

    @discardableResult
    private func deliver(_ version:URL, to file:URL, in store:NotebookStore, _ doc:Notebook) async throws -> Set<UUID> {
        try FileManager.default.removeItem(at:file)
        try FileManager.default.copyItem(at:version,to:file)
        return try await store.refreshExternalInk(doc.id)
    }

    private func verifyPublication(_ file:URL, _ doc:Notebook, _ expected:[Stroke]) throws {
        let state = try NotebookFilePackage.read(file)
        try NotebookFilePackage.verifyObjects(state,in:file)
        XCTAssertEqual(state.manifest.document,doc)
        let entry = try XCTUnwrap(state.manifest.entries.first { $0.key == doc.pages[0].id.uuidString })
        let bytes = try Data(contentsOf:file.appendingPathComponent("Objects/"+entry.sha256))
        let page = try PropertyListDecoder().decode(CommittedPage.self,from:bytes)
        XCTAssertEqual(page.page,doc.pages[0])
        XCTAssertEqual(page.strokes,expected)
    }

    private func verifyRecovery(_ store:NotebookStore, _ doc:Notebook, _ losing:[Stroke]) async throws {
        let versions = try await store.versions(of:doc.id)
        let saved = try XCTUnwrap(versions.first)
        let copy = try await store.versionSnapshot(saved.id,of:doc.id)
        XCTAssertEqual(copy.document,doc)
        XCTAssertEqual(copy.pages[0].strokes,losing)
    }

    // Check the two SQLite files independently of both the actors and their
    // in-memory caches. Import each package in a fresh library as a third check.
    private func verifyPeers(_ root:URL, _ doc:Notebook, _ one:URL, _ two:URL, _ expected:[Stroke],
                             stale:[URL] = []) async throws {
        let page = doc.pages[0].id
        XCTAssertEqual(Set(expected.map(\.id)).count,expected.count)
        for (name,file) in [("A",one),("B",two)] {
            let library = root.appendingPathComponent(name)
            let db = try Database(library.appendingPathComponent("notes.sqlite"))
            let rows = try db.query("SELECT payload FROM ordered_ink WHERE page=? ORDER BY paintOrder,branchOrder",
                                    [.text(page.uuidString)]) {
                try PropertyListDecoder().decode(Stroke.self,from:Database.data($0))
            }
            XCTAssertEqual(rows,expected,name)
            XCTAssertTrue(try db.query("PRAGMA foreign_key_check") { _ in true }.isEmpty)
            try verifyPublication(file,doc,expected)
            let cold = try NotebookStore(root:library)
            let opened = try await cold.openWorkingFile(file,external:true) { _ in [] }
            XCTAssertEqual(opened,doc)
            let snapshot = try await cold.snapshot(doc.id)
            XCTAssertEqual(snapshot.pages[0].strokes,expected,name)
            // Replacing a whole package with stale data may require a new
            // publication digest, but cannot be counted as a user edit. A
            // repeated set of delayed files must not grow version history.
            var priorVersions:[UUID]?
            for _ in 0..<2 {
                for version in stale {
                    let changed = try await deliver(version,to:file,in:cold,doc)
                    XCTAssertTrue(changed.isEmpty,name)
                    try verifyPublication(file,doc,expected)
                }
                let after = try await cold.snapshot(doc.id)
                XCTAssertEqual(after.pages[0].strokes,expected,name)
                XCTAssertEqual(after.revision,snapshot.revision,name)
                let versions = try await cold.versions(of:doc.id).map(\.id)
                if let priorVersions { XCTAssertEqual(versions,priorVersions,name) }
                priorVersions = versions
            }
            let fresh = try NotebookStore(root:root.appendingPathComponent(UUID().uuidString))
            let imported = try await fresh.openWorkingFile(file,external:true) { _ in [] }
            XCTAssertEqual(imported,doc)
            let fromDisk = try await fresh.strokes(on:page)
            XCTAssertEqual(fromDisk,expected,name)
        }
    }

    func testIncompleteCloudTransferThenBothPublishedFourMarks() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:root) }
        let (a,b,doc,one,two) = try await pair(root,count:48)
        let page = doc.pages[0].id
        let original = try await a.strokes(on:page)
        let left = try (80..<84).map(mark), right = try (160..<164).map(mark)
        for i in left.indices {
            try await a.append(left[i],to:page)
            try await a.saveWorkingFile(doc.id)
            try await b.append(right[i],to:page)
            try await b.saveWorkingFile(doc.id)
        }
        let first = try publication(one), second = try publication(two)
        let before = try await a.snapshot(doc.id)
        let beforeState = try await a.mergeState(for:doc.id)
        let beforeLink = try await a.link(doc.id)
        let originalDigest = try NotebookFilePackage.verifiedDigest(one)
        let remote = try NotebookFilePackage.read(second)
        let remotePage = try XCTUnwrap(remote.manifest.entries.first { $0.key == page.uuidString })
        let structure = try XCTUnwrap(remote.manifest.pageStructure)
        let clocks = try XCTUnwrap(remote.manifest.pageInkClocks)
        let object = "Objects/"+remotePage.sha256
        XCTAssertFalse(FileManager.default.fileExists(atPath:one.appendingPathComponent(object).path))
        func checkIncompleteTransfer() async throws {
            do {
                let premature = try await a.refreshExternalInk(doc.id)
                XCTAssertTrue(premature.isEmpty)
            } catch is NoteError {} catch is CocoaError {}
            let incomplete = try await a.snapshot(doc.id)
            let state = try await a.mergeState(for:doc.id)
            let pending = try await a.loadPending(for:doc.id)
            let checkpoint = try await a.link(doc.id)
            XCTAssertEqual(checkpoint?.digest,originalDigest)
            XCTAssertEqual(checkpoint?.revision,beforeLink?.revision)
            XCTAssertEqual(checkpoint?.inkClock,beforeLink?.inkClock)
            XCTAssertEqual(incomplete.revision,before.revision)
            XCTAssertEqual(incomplete.pages[0].strokes,original+left)
            XCTAssertEqual(state,beforeState)
            XCTAssertNil(pending)
            XCTAssertEqual(try NotebookFilePackage.verifiedDigest(one),remote.digest)
        }
        // Provider publishes the index before the page becomes readable.
        try Data(contentsOf:second.appendingPathComponent("Manifest.ng"))
            .write(to:one.appendingPathComponent("Manifest.ng"),options:.atomic)
        try await checkIncompleteTransfer()
        try FileManager.default.copyItem(at:second.appendingPathComponent(object),to:one.appendingPathComponent(object))
        try await checkIncompleteTransfer()
        // Even after the page and its ink clocks arrive, v16 still depends on
        // the structure archive. A retry must leave both branches intact.
        for clock in clocks.values {
            let path = "Objects/"+clock.sha256
            if !FileManager.default.fileExists(atPath:one.appendingPathComponent(path).path) {
                try FileManager.default.copyItem(at:second.appendingPathComponent(path),to:one.appendingPathComponent(path))
            }
        }
        let archive = "Objects/"+structure.sha256
        XCTAssertFalse(FileManager.default.fileExists(atPath:one.appendingPathComponent(archive).path))
        try await checkIncompleteTransfer()
        try FileManager.default.copyItem(at:second.appendingPathComponent(archive),to:one.appendingPathComponent(archive))
        let received = try await a.refreshExternalInk(doc.id)
        XCTAssertEqual(received,[page])
        let onB = try await deliver(first,to:two,in:b,doc)
        XCTAssertEqual(onB,[page])
        let result = try await a.strokes(on:page)
        XCTAssertEqual(result.count,56)
        XCTAssertEqual(Array(result.prefix(48)),original)
        XCTAssertEqual(result.filter { left.contains($0) },left)
        XCTAssertEqual(result.filter { right.contains($0) },right)
        try await verifyPeers(root,doc,one,two,result,stale:[first,second])
    }

    func testConcurrentRecolorsAndMovesChooseSameWholeStrokeInBothDirections() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:root) }
        let (a,b,doc,one,two) = try await pair(root,count:2)
        let page = doc.pages[0].id
        let original = try await a.strokes(on:page)
        let ids = [original[0].id]
        let a1 = try await commit(a,doc,.recolorInk(page:page,ids:ids,color:.red))
        let b1 = try await commit(b,doc,.translateStrokes(page:page,ids:ids,delta:Point(18,5)))
        let a2 = try await commit(a,doc,.translateStrokes(page:page,ids:ids,delta:Point(5,21)))
        let b2 = try await commit(b,doc,.recolorInk(page:page,ids:ids,color:.blue))
        let left = try await a.strokes(on:page), right = try await b.strokes(on:page)
        XCTAssertNotEqual(left[0],right[0])
        _ = try await deliver(b2,to:one,in:a,doc)
        _ = try await deliver(a2,to:two,in:b,doc)
        let winner = try await a.strokes(on:page)
        XCTAssertTrue(winner == left || winner == right)
        XCTAssertEqual(winner.map(\.id),original.map(\.id))
        XCTAssertEqual(winner.last,original.last)
        try await verifyRecovery(winner == left ? b : a,doc,winner == left ? right : left)
        try await verifyPeers(root,doc,one,two,winner,stale:[b1,a1,b2,a2])
    }

    func testConcurrentEraseWinsAgainstAnOfflineEditChain() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:root) }
        let (a,b,doc,one,two) = try await pair(root,count:2)
        let page = doc.pages[0].id
        let ids = try await a.strokes(on:page).map(\.id)
        let base = try publication(one)
        let erased = try await commit(a,doc,.eraseStrokes(page:page,ids:ids))
        let color = try await commit(b,doc,.recolorInk(page:page,ids:ids,color:.red))
        let moved = try await commit(b,doc,.translateStrokes(page:page,ids:[ids[1]],delta:Point(10,8)))
        let edits = try await b.strokes(on:page)
        // The first stroke has one edit on each peer. The second has two on
        // B, neither of which observed the erasure. A higher local counter
        // alone cannot turn a concurrent move into an undo of deletion.
        _ = try await deliver(moved,to:one,in:a,doc)
        _ = try await deliver(erased,to:two,in:b,doc)
        try await verifyRecovery(b,doc,edits)
        try await verifyPeers(root,doc,one,two,[],stale:[base,color,moved,erased])
    }

    func testConcurrentPartialErasureKeepsOneFragmentFamily() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:root) }
        let (a,b,doc,one,two) = try await pair(root)
        let page = doc.pages[0].id
        let original = try await a.strokes(on:page)
        let base = try publication(one)
        let cutA = try await commit(a,doc,.partialErase(page:page,trail:[Point(14,20),Point(14,50)],radius:3))
        let cutB = try await commit(b,doc,.partialErase(page:page,trail:[Point(35,20),Point(35,50)],radius:3))
        let left = try await a.strokes(on:page), right = try await b.strokes(on:page)
        XCTAssertEqual(left.count,2)
        XCTAssertEqual(right.count,2)
        XCTAssertNotEqual(left,right)
        _ = try await deliver(cutB,to:one,in:a,doc)
        _ = try await deliver(cutA,to:two,in:b,doc)
        let result = try await a.strokes(on:page)
        XCTAssertTrue(result == left || result == right)
        XCTAssertEqual(result.map(\.fragmentOf),[original[0].id,original[0].id])
        try await verifyRecovery(result == left ? b : a,doc,result == left ? right : left)
        try await verifyPeers(root,doc,one,two,result,stale:[base,cutB,cutA])
    }

    func testEraseUndoRedoAndLateReplayDoNotResurrectInk() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:root) }
        let (a,b,doc,one,two) = try await pair(root)
        let page = doc.pages[0].id
        let original = try await a.strokes(on:page)
        let base = try publication(one)
        let erased = try await commit(a,doc,.eraseStrokes(page:page,ids:original.map(\.id)))
        let removed = try await deliver(erased,to:two,in:b,doc)
        XCTAssertEqual(removed,[page])
        let empty = try await b.strokes(on:page)
        XCTAssertTrue(empty.isEmpty)
        let restored = try await commit(a,doc,.undo)
        _ = try await deliver(restored,to:two,in:b,doc)
        _ = try await deliver(erased,to:two,in:b,doc)
        let restoredInk = try await b.strokes(on:page)
        XCTAssertEqual(restoredInk,original)
        let redone = try await commit(a,doc,.redo)
        _ = try await deliver(redone,to:two,in:b,doc)
        try await verifyPeers(root,doc,one,two,[],stale:[base,redone,restored,erased])
    }

    func testIndependentCloudConflictVersionsMergeWithoutReplacingTheOriginalFirst() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:root) }
        let (a,b,doc,one,two) = try await pair(root)
        let page = doc.pages[0].id
        let original = try await a.strokes(on:page)
        let left = try mark(90), right = try mark(150)
        try await a.append(left,to:page)
        try await a.saveWorkingFile(doc.id)
        try await b.append(right,to:page)
        try await b.saveWorkingFile(doc.id)
        // NSFileVersion can hand the app another URL while the visible URL
        // still refers to the local branch. Keep both version URLs read-only.
        let conflictA = try publication(two,beside:one)
        let conflictB = try publication(one,beside:two)
        for (store,file,version) in [(a,one,conflictA),(b,two,conflictB)] {
            let before = try NotebookFilePackage.verifiedDigest(version)
            let changed = try await store.mergeCloudVersion(version,into:doc.id)
            XCTAssertEqual(changed,[page])
            let merged = try await store.snapshot(doc.id)
            let again = try await store.mergeCloudVersion(version,into:doc.id)
            XCTAssertTrue(again.isEmpty)
            let after = try await store.snapshot(doc.id)
            XCTAssertEqual(merged.revision,after.revision)
            XCTAssertEqual(try NotebookFilePackage.verifiedDigest(version),before)
            let path = try await store.workingFile(for:doc.id)
            XCTAssertEqual(path?.standardizedFileURL.resolvingSymlinksInPath().path,file.standardizedFileURL.resolvingSymlinksInPath().path)
        }
        let result = try await a.strokes(on:page)
        XCTAssertTrue(result == original+[left,right] || result == original+[right,left])
        try verifyPublication(conflictA,doc,original+[right])
        try verifyPublication(conflictB,doc,original+[left])
        try await verifyPeers(root,doc,one,two,result)
    }

    func testIncompleteConflictKeepsVisibleFileAndCanBeRetried() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:root) }
        let (a,b,doc,one,two) = try await pair(root)
        let page = doc.pages[0].id
        let original = try await a.snapshot(doc.id)
        let originalDigest = try NotebookFilePackage.verifiedDigest(one)
        let addition = try mark(121)
        try await b.append(addition,to:page)
        try await b.saveWorkingFile(doc.id)
        let version = try publication(two,beside:one)
        let state = try NotebookFilePackage.read(version)
        let entry = try XCTUnwrap(state.manifest.entries.first { $0.key == page.uuidString })
        let object = "Objects/"+entry.sha256
        try FileManager.default.removeItem(at:version.appendingPathComponent(object))
        do {
            _ = try await a.mergeCloudVersion(version,into:doc.id)
            XCTFail("A conflict cannot be acknowledged before all its objects are available")
        } catch is NoteError {} catch is CocoaError {}
        let untouched = try await a.snapshot(doc.id)
        XCTAssertEqual(untouched.revision,original.revision)
        XCTAssertEqual(untouched.pages,original.pages)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(one),originalDigest)
        try FileManager.default.copyItem(at:two.appendingPathComponent(object),to:version.appendingPathComponent(object))
        let changed = try await a.mergeCloudVersion(version,into:doc.id)
        XCTAssertEqual(changed,[page])
        try await verifyPeers(root,doc,one,two,original.pages[0].strokes+[addition])
    }
}

extension LiveInkTests {
    func testLargeClockIsSplitPerPageAndRoundTrips() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:root) }
        let store = try NotebookStore(root:root)
        var clock = InkClock()
        var pages = [NotePage]()
        for p in 0..<200 {
            let page = NotePage(mapping:try PageMapping(crop:PageBox(x:0,y:0,width:600,height:800)),sourceIndex:nil)
            pages.append(page)
            var register = PageClock()
            for i in 0..<1000 {
                register[UUID()] = InkStamp(position:i,generation:0,
                                            hash:Data(repeating:UInt8((p+i)%251),count:32),parent:nil)
            }
            clock[page.id] = register
        }
        let archive = try await store.encodeClock(clock)
        XCTAssertEqual(archive.pages.count,200)
        XCTAssertGreaterThan(archive.pages.values.reduce(0,{ $0+$1.count }),8*1024*1024)
        XCTAssertLessThan(archive.pages.values.map(\.count).max()!,NativePackage.maxPage)
        XCTAssertNotNil(archive.binding)
        let note = Notebook(title:"Large",sourceHash:nil,pages:pages)
        let decoded = try await store.decodeClock(archive.binding,note:note)
        XCTAssertEqual(decoded.strokes.count,200)
        XCTAssertEqual(decoded.strokes.values.reduce(0,{ $0+$1.count }),200_000)

        let folder = root.appendingPathComponent("Large.notegoose")
        let snapshot = DocumentSnapshot(document:note,revision:0,
                                        pages:pages.map { CommittedPage(page:$0,strokes:[]) })
        _ = try NotebookFilePackage.write(snapshot,at:folder,replacing:nil,writer:UUID(),position:nil,
                                          pdf:{ _ in URL(fileURLWithPath:"/nonexistent") },
                                          image:{ _ in URL(fileURLWithPath:"/nonexistent") },
                                          audio:{ _ in URL(fileURLWithPath:"/nonexistent") },
                                          pageInkClocks:archive.pages)
        let state = try NotebookFilePackage.read(folder)
        XCTAssertEqual(state.manifest.version,15)
        XCTAssertNil(state.manifest.inkClock)
        XCTAssertEqual(state.manifest.pageInkClocks?.count,200)
        let clocks = try NotebookFilePackage.readClocks(state.manifest,in:folder)
        XCTAssertEqual(clocks?.count,200)
    }
}

extension XCTestCase {
    // Use disposable images for both ink and page-structure merge tests.
    func imageFixture(_ root:URL, name:String = "a", red:CGFloat = 0.1, green:CGFloat = 0.4) throws -> ImageSource {
        let url = root.appendingPathComponent("merge-\(name).png")
        let canvas = try XCTUnwrap(CGContext(data:nil,width:32,height:20,bitsPerComponent:8,
            bytesPerRow:128,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red:red,green:green,blue:0.9,alpha:1)
        canvas.fill(CGRect(x:0,y:0,width:32,height:20))
        let png = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,"public.png" as CFString,1,nil))
        CGImageDestinationAddImage(png,try XCTUnwrap(canvas.makeImage()),nil)
        XCTAssertTrue(CGImageDestinationFinalize(png))
        return try ImageSource.fromProvider(url)
    }

    func audioFixture(_ root:URL) throws -> PreparedAudio {
        let file = root.appendingPathComponent("merge-\(UUID().uuidString).wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate:16000,channels:1))
        try autoreleasepool {
            let writer = try AVAudioFile(forWriting:file,settings:format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:1600))
            buffer.frameLength = buffer.frameCapacity
            for i in 0..<1600 { buffer.floatChannelData![0][i] = sin(Float(i)*0.15)*0.05 }
            try writer.write(from:buffer)
        }
        return try PreparedAudio(file)
    }
}

extension LiveInkTests {
    func testInkMergesWhenPagesHaveTheSameImageAndAudio() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:base) }
        let cloud = base.appendingPathComponent("One/com~apple~CloudDocs")
        try FileManager.default.createDirectory(at:cloud,withIntermediateDirectories:true)
        let a = try NotebookStore(root:base.appendingPathComponent("A"))
        let doc = try await a.createBlank(title:"Media")
        let page = doc.pages[0]
        let image = try imageFixture(base)
        let picture = try PageImage.placed(image.resource,at:Point(40,50),on:page.mapping)
        _ = try await a.edit(doc,.insertImage(page:page.id,object:picture),image:image)
        let audio = try audioFixture(base)
        _ = try await a.edit(doc,.attachAudio(page:page.id,clip:audio.clip),audio:audio)
        try await a.append(mark(5),to:page.id,time:AudioStamp(clip:audio.clip.id,offsetMS:100))
        let first = try await a.createWorkingFile(doc.id,in:cloud,external:true)
        let second = base.appendingPathComponent("Two/com~apple~CloudDocs/Media.notegoose")
        try FileManager.default.createDirectory(at:second.deletingLastPathComponent(),withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:first,to:second)
        let b = try NotebookStore(root:base.appendingPathComponent("B"))
        _ = try await b.openWorkingFile(second,external:true){_ in []}
        let beforeA = try await a.snapshot(doc.id)
        let beforeB = try await b.snapshot(doc.id)
        XCTAssertEqual(beforeA.pages[0].images,[picture],"A before")
        XCTAssertEqual(beforeB.pages[0].images,[picture],"B before")
        try await a.append(mark(10),to:page.id)
        try await b.append(mark(20),to:page.id)
        try await a.saveWorkingFile(doc.id)
        let savedA = try await a.snapshot(doc.id)
        XCTAssertEqual(savedA.pages[0].images,[picture],"A after save")
        try await b.saveWorkingFile(doc.id)
        let savedB = try await b.snapshot(doc.id)
        XCTAssertEqual(savedB.pages[0].images,[picture],"B after save")
        try FileManager.default.removeItem(at:first)
        try FileManager.default.copyItem(at:second,to:first)
        let changed = try await a.refreshExternalInk(doc.id)
        XCTAssertEqual(changed,[page.id])
        let strokes = try await a.strokes(on:page.id)
        XCTAssertEqual(strokes.count,3)
        let snap = try await a.snapshot(doc.id)
        XCTAssertEqual(snap.pages[0].images,[picture])
        XCTAssertEqual(snap.audio.count,1)
        XCTAssertEqual(snap.cues.count,1)
        let cold = try NotebookStore(root:base.appendingPathComponent("C"))
        let reopened = try await cold.openWorkingFile(first,external:true){_ in []}
        let frozen = try await cold.snapshot(reopened.id)
        XCTAssertEqual(frozen.pages[0].images,[picture])
        XCTAssertEqual(frozen.audio.count,1)
        XCTAssertEqual(frozen.pages[0].strokes.count,3)
    }

    func testDifferentImagesAndRecordingsOnBothSidesAreUnioned() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:base) }
        let cloud = base.appendingPathComponent("One/com~apple~CloudDocs")
        try FileManager.default.createDirectory(at:cloud,withIntermediateDirectories:true)
        let a = try NotebookStore(root:base.appendingPathComponent("A"))
        let doc = try await a.createBlank(title:"Union")
        let page = doc.pages[0]
        let first = try await a.createWorkingFile(doc.id,in:cloud,external:true)
        let second = base.appendingPathComponent("Two/com~apple~CloudDocs/Union.notegoose")
        try FileManager.default.createDirectory(at:second.deletingLastPathComponent(),withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:first,to:second)
        let b = try NotebookStore(root:base.appendingPathComponent("B"))
        _ = try await b.openWorkingFile(second,external:true){_ in []}
        let imageA = try imageFixture(base,name:"a",red:0.1,green:0.4)
        let imageB = try imageFixture(base,name:"b",red:0.9,green:0.1)
        let pageA = try PageImage.placed(imageA.resource,at:Point(20,20),on:page.mapping)
        let pageB = try PageImage.placed(imageB.resource,at:Point(90,50),on:page.mapping)
        _ = try await a.edit(doc,.insertImage(page:page.id,object:pageA),image:imageA)
        _ = try await b.edit(doc,.insertImage(page:page.id,object:pageB),image:imageB)
        let audioA = try audioFixture(base), audioB = try audioFixture(base)
        _ = try await a.edit(doc,.attachAudio(page:page.id,clip:audioA.clip),audio:audioA)
        _ = try await b.edit(doc,.attachAudio(page:page.id,clip:audioB.clip),audio:audioB)
        try await a.saveWorkingFile(doc.id)
        try await b.saveWorkingFile(doc.id)
        try FileManager.default.removeItem(at:first)
        try FileManager.default.copyItem(at:second,to:first)
        _ = try await a.refreshExternalInk(doc.id)
        let snap = try await a.snapshot(doc.id)
        XCTAssertEqual(Set(snap.pages[0].images.map(\.resource.hash)),Set([imageA.resource.hash,imageB.resource.hash]))
        XCTAssertEqual(Set(snap.audio.map(\.resource.hash)),Set([audioA.clip.resource.hash,audioB.clip.resource.hash]))
        let cold = try NotebookStore(root:base.appendingPathComponent("C"))
        let reopened = try await cold.openWorkingFile(first,external:true){_ in []}
        let frozen = try await cold.snapshot(reopened.id)
        XCTAssertEqual(Set(frozen.pages[0].images.map(\.resource.hash)),Set([imageA.resource.hash,imageB.resource.hash]))
        XCTAssertEqual(Set(frozen.audio.map(\.resource.hash)),Set([audioA.clip.resource.hash,audioB.clip.resource.hash]))
    }

    func testConcurrentImageEditsUseHLCAndKeepAVersion() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:base) }
        let cloud = base.appendingPathComponent("One/com~apple~CloudDocs")
        try FileManager.default.createDirectory(at:cloud,withIntermediateDirectories:true)
        let a = try NotebookStore(root:base.appendingPathComponent("A"))
        let doc = try await a.createBlank(title:"Image")
        let page = doc.pages[0]
        let image = try imageFixture(base)
        let picture = try PageImage.placed(image.resource,at:Point(40,40),on:page.mapping)
        _ = try await a.edit(doc,.insertImage(page:page.id,object:picture),image:image)
        let first = try await a.createWorkingFile(doc.id,in:cloud,external:true)
        let second = base.appendingPathComponent("Two/com~apple~CloudDocs/Image.notegoose")
        try FileManager.default.createDirectory(at:second.deletingLastPathComponent(),withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:first,to:second)
        let b = try NotebookStore(root:base.appendingPathComponent("B"))
        _ = try await b.openWorkingFile(second,external:true){_ in []}
        let ref = LayerRef(.image,picture.id)
        _ = try await a.edit(doc,.moveObjects(page:page.id,refs:[ref],delta:Point(-5,-5)))
        _ = try await b.edit(doc,.moveObjects(page:page.id,refs:[ref],delta:Point(20,20)))
        try await a.saveWorkingFile(doc.id)
        try await b.saveWorkingFile(doc.id)
        try FileManager.default.removeItem(at:first)
        try FileManager.default.copyItem(at:second,to:first)
        _ = try await a.refreshExternalInk(doc.id)
        let moved = try await a.snapshot(doc.id)
        XCTAssertEqual(moved.pages[0].images.count,1)
        XCTAssertEqual(moved.pages[0].images[0].id,picture.id)
        XCTAssertTrue(moved.pages[0].images[0].frame != picture.frame)
        let versions = try await a.versions(of:doc.id)
        let saved = try XCTUnwrap(versions.first)
        let branch = try await a.versionSnapshot(saved.id, of: doc.id)
        XCTAssertEqual(branch.pages[0].images.first?.resource, picture.resource)
        XCTAssertNotEqual(branch.pages[0].images, moved.pages[0].images)
        let backup = base.appendingPathComponent("Image.ngbackup")
        try await a.exportLibraryBackup(to: backup)
        let restored = base.appendingPathComponent("ImageRestored")
        try await NotebookStore.restoreLibraryBackup(backup, to: restored)
        let cold = try NotebookStore(root: restored)
        let recovered = try await cold.versionSnapshot(saved.id, of: doc.id)
        XCTAssertEqual(recovered.pages, branch.pages)
        XCTAssertEqual(try NotebookStore.hash(cold.imageURL(picture.resource.hash)), picture.resource.hash)
    }

    func testImageDeletionPropagatesWhileInkIsAdded() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:base) }
        let cloud = base.appendingPathComponent("One/com~apple~CloudDocs")
        try FileManager.default.createDirectory(at:cloud,withIntermediateDirectories:true)
        let a = try NotebookStore(root:base.appendingPathComponent("A"))
        let doc = try await a.createBlank(title:"Delete")
        let page = doc.pages[0]
        let image = try imageFixture(base)
        let picture = try PageImage.placed(image.resource,at:Point(40,40),on:page.mapping)
        _ = try await a.edit(doc,.insertImage(page:page.id,object:picture),image:image)
        let first = try await a.createWorkingFile(doc.id,in:cloud,external:true)
        let second = base.appendingPathComponent("Two/com~apple~CloudDocs/Delete.notegoose")
        try FileManager.default.createDirectory(at:second.deletingLastPathComponent(),withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:first,to:second)
        let b = try NotebookStore(root:base.appendingPathComponent("B"))
        _ = try await b.openWorkingFile(second,external:true){_ in []}
        _ = try await a.edit(doc,.deleteObjects(page:page.id,refs:[LayerRef(.image,picture.id)]))
        try await b.append(mark(100),to:page.id)
        try await a.saveWorkingFile(doc.id)
        try await b.saveWorkingFile(doc.id)
        try FileManager.default.removeItem(at:first)
        try FileManager.default.copyItem(at:second,to:first)
        _ = try await a.refreshExternalInk(doc.id)
        let result = try await a.snapshot(doc.id)
        XCTAssertTrue(result.pages[0].images.isEmpty)
        XCTAssertEqual(result.pages[0].strokes.count,1)
    }

    func testUndoCreateShapeKeepsPublishedLayerClockConsistent() async throws {
        let base = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:base) }
        let cloud = base.appendingPathComponent("One/com~apple~CloudDocs")
        try FileManager.default.createDirectory(at:cloud,withIntermediateDirectories:true)
        let a = try NotebookStore(root:base.appendingPathComponent("A"))
        let doc = try await a.createBlank(title:"Shapes")
        let page = doc.pages[0]
        let firstStroke = try mark(20), secondStroke = try mark(40)
        try await a.append(firstStroke,to:page.id)
        try await a.append(secondStroke,to:page.id)
        let firstRef = LayerRef(.ink,firstStroke.id), secondRef = LayerRef(.ink,secondStroke.id)
        _ = try await a.edit(doc,.reorderLayer(page:page.id,target:firstRef,order:[firstRef,secondRef],move:.front))
        let first = try await a.createWorkingFile(doc.id,in:cloud,external:true)
        let second = base.appendingPathComponent("Two/com~apple~CloudDocs/Shapes.notegoose")
        try FileManager.default.createDirectory(at:second.deletingLastPathComponent(),withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:first,to:second)
        let b = try NotebookStore(root:base.appendingPathComponent("B"))
        _ = try await b.openWorkingFile(second,external:true){_ in []}
        // Create and sync a shape so both replicas carry its object clock.
        let shape = PageShape(kind:.line,start:Point(40,40),end:Point(120,80))
        _ = try await a.edit(try await a.notebook(doc.id),.createShape(page:page.id,object:shape))
        try await a.saveWorkingFile(doc.id)
        try FileManager.default.removeItem(at:second)
        try FileManager.default.copyItem(at:first,to:second)
        _ = try await b.refreshExternalInk(doc.id)
        let shapeOnB = try await b.snapshot(doc.id)
        XCTAssertEqual(shapeOnB.pages[0].shapes.count,1)
        // Undo removes the shape but intentionally keeps its layer slot in
        // SQLite for redo. The published page and its layer clock must agree.
        _ = try await a.edit(try await a.notebook(doc.id),.undo)
        try await a.saveWorkingFile(doc.id)
        let receivedStroke = try mark(100)
        try await b.append(receivedStroke,to:page.id)
        try await b.saveWorkingFile(doc.id)
        // Deliver B's branch to A, then A's merged publication back to B.
        try FileManager.default.removeItem(at:first)
        try FileManager.default.copyItem(at:second,to:first)
        _ = try await a.refreshExternalInk(doc.id)
        let merged = try await a.snapshot(doc.id)
        XCTAssertTrue(merged.pages[0].shapes.isEmpty)
        XCTAssertEqual(Set(merged.pages[0].strokes.map(\.id)),[firstStroke.id,secondStroke.id,receivedStroke.id])
        try FileManager.default.removeItem(at:second)
        try FileManager.default.copyItem(at:first,to:second)
        _ = try await b.refreshExternalInk(doc.id)
        let onB = try await b.snapshot(doc.id)
        XCTAssertTrue(onB.pages[0].shapes.isEmpty)
        XCTAssertEqual(Set(onB.pages[0].strokes.map(\.id)),[firstStroke.id,secondStroke.id,receivedStroke.id])
        // A fresh replica must merge the same publication without layer slots.
        let c = try NotebookStore(root:base.appendingPathComponent("C"))
        let opened = try await c.openWorkingFile(first){_ in []}
        let onC = try await c.snapshot(opened.id)
        XCTAssertTrue(onC.pages[0].shapes.isEmpty)
        XCTAssertEqual(Set(onC.pages[0].strokes.map(\.id)),[firstStroke.id,secondStroke.id,receivedStroke.id])
    }

    func testLegacySingleBlobClockStillDecodes() async throws {
        let page = NotePage(mapping:try PageMapping(crop:PageBox(x:0,y:0,width:600,height:800)),sourceIndex:nil)
        let note = Notebook(title:"Legacy",sourceHash:nil,pages:[page])
        let stamp = InkStamp(position:0,generation:0,hash:Data(repeating:7,count:32),parent:nil)
        let stroke = UUID()
        let legacy = try PropertyListEncoder().encode([page.id:[stroke:stamp]])
        let store = try NotebookStore(root:try NativePackage.directory())
        let decoded = try await store.decodeClock(legacy,note:note)
        XCTAssertEqual(decoded.strokes[page.id]?[stroke],stamp)
    }
}
