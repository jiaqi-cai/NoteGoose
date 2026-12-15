// SPDX-License-Identifier: MPL-2.0
import CoreGraphics
import DocumentCore
import ImageEngine
import InkEngine
import NativeDocumentIO
import NativeDocumentReader
import PDFEngine
@testable import Persistence
import XCTest

final class PageStructureRealMergeTests: XCTestCase {
    private let fm = FileManager.default

    private func mark(_ x: Double) throws -> Stroke {
        try NativePenModel().stroke([Sample(Point(x, 30), 0), Sample(Point(x + 20, 45), 0.12)], brush: Brush())
    }

    private func copyFile(_ source: URL, _ destination: URL) throws {
        try? fm.removeItem(at: destination)
        try fm.copyItem(at: source, to: destination)
    }

    private func setup() async throws -> (URL, NotebookStore, NotebookStore, Notebook, URL, URL) {
        let root = try NativePackage.directory()
        let part = "com~apple~CloudDocs"
        let folder = root.appendingPathComponent("One/" + part)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let one = try NotebookStore.blankWorkingFile(in: folder)
        let a = try NotebookStore(root: root.appendingPathComponent("A"))
        let doc = try await a.openWorkingFile(one, external: true) { _ in [] }
        try await a.saveWorkingFile(doc.id)
        let twoFolder = root.appendingPathComponent("Two/" + part)
        try fm.createDirectory(at: twoFolder, withIntermediateDirectories: true)
        let two = twoFolder.appendingPathComponent(one.lastPathComponent)
        try copyFile(one, two)
        let b = try NotebookStore(root: root.appendingPathComponent("B"))
        _ = try await b.openWorkingFile(two, external: true) { _ in [] }
        return (root, a, b, doc, one, two)
    }

    private func conflicted() async throws -> (root: URL, a: NotebookStore, b: NotebookStore,
                                               doc: Notebook, one: URL, two: URL, x: UUID, y: UUID) {
        let (root, a, b, doc, one, two) = try await setup()
        let base = doc.pages[0].id
        let aDoc = try await a.edit(doc, .insert(relativeTo: base, side: .after, template: .blank)).notebook
        let x = aDoc.pages[1].id
        try await a.saveWorkingFile(doc.id)
        let bDoc = try await b.edit(doc, .insert(relativeTo: base, side: .after, template: .blank)).notebook
        let y = bDoc.pages[1].id
        try await b.saveWorkingFile(doc.id)
        try copyFile(two, one)
        return (root, a, b, doc, one, two, x, y)
    }

    func testBothSidesAddPagesWithInkAndImageThroughNormalSave() async throws {
        let (root, a, b, doc, one, two) = try await setup()
        defer { try? self.fm.removeItem(at: root) }
        let base = doc.pages[0].id
        let source = try imageFixture(root)
        let strokeA = try mark(20), strokeB = try mark(70)

        let aNotebook = try await a.edit(doc, .insert(relativeTo: base, side: .after, template: .blank)).notebook
        let x = aNotebook.pages[1].id
        try await a.append(strokeA, to: x)
        let pictureA = try PageImage.placed(source.resource, at: Point(30, 30), on: aNotebook.pages[1].mapping)
        _ = try await a.edit(aNotebook, .insertImage(page: x, object: pictureA), image: source)
        try await a.saveWorkingFile(doc.id)

        let bNotebook = try await b.edit(doc, .insert(relativeTo: base, side: .after, template: .blank)).notebook
        let y = bNotebook.pages[1].id
        try await b.append(strokeB, to: y)
        let pictureB = try PageImage.placed(source.resource, at: Point(40, 40), on: bNotebook.pages[1].mapping)
        _ = try await b.edit(bNotebook, .insertImage(page: y, object: pictureB), image: source)
        try await b.saveWorkingFile(doc.id)

        try copyFile(two, one)
        _ = try await a.refreshExternalInk(doc.id)
        let merged = try await a.snapshot(doc.id)
        XCTAssertEqual(Set(merged.pages.map(\.page.id)), [base, x, y])
        let xStrokes = try await a.strokes(on: x)
        let yStrokes = try await a.strokes(on: y)
        XCTAssertEqual(xStrokes, [strokeA])
        XCTAssertEqual(yStrokes, [strokeB])
        let xContent = try await a.pageContent(on: x)
        let yContent = try await a.pageContent(on: y)
        XCTAssertEqual(xContent.images.map(\.id), [pictureA.id])
        XCTAssertEqual(yContent.images.map(\.id), [pictureB.id])

        let published = try NotebookFilePackage.read(one)
        XCTAssertEqual(published.manifest.version, 16)
        XCTAssertEqual(Set(published.manifest.document.pages.map(\.id)), [base, x, y])
        try NotebookFilePackage.verifyObjects(published, in: one)
        let cold = try NotebookStore(root: root.appendingPathComponent("Cold"))
        let reopened = try await cold.openWorkingFile(one, external: true) { _ in [] }
        let coldSnapshot = try await cold.snapshot(reopened.id)
        XCTAssertEqual(coldSnapshot.pages, merged.pages)

        // Replaying the same package must not add candidates or pages.
        let stateBefore = try await a.mergeState(for: doc.id)
        let clockBefore = try await a.structureClock(for: doc.id)
        try copyFile(two, one)
        _ = try await a.refreshExternalInk(doc.id)
        let stateAfter = try await a.mergeState(for: doc.id)
        let clockAfter = try await a.structureClock(for: doc.id)
        XCTAssertEqual(stateAfter, stateBefore)
        XCTAssertEqual(clockAfter, clockBefore)
        let finalSnapshot = try await a.snapshot(doc.id)
        XCTAssertEqual(finalSnapshot.pages, merged.pages)
    }

    func testDeleteVersusConcurrentStrokeThenExplicitDeleteAndOldReplay() async throws {
        let (root, a, b, baseDoc, one, two) = try await setup()
        defer { try? self.fm.removeItem(at: root) }
        let base = baseDoc.pages[0].id
        let withSecond = try await a.edit(baseDoc, .insert(relativeTo: base, side: .after, template: .blank)).notebook
        let second = withSecond.pages[1].id
        try await a.saveWorkingFile(baseDoc.id)
        try copyFile(one, two)
        _ = try await b.refreshExternalInk(baseDoc.id)
        let bDoc = try await b.notebook(baseDoc.id)
        let oldPackage = root.appendingPathComponent("old.notegoose")
        try copyFile(one, oldPackage)

        _ = try await a.edit(withSecond, .deletePages([second]))
        try await a.saveWorkingFile(baseDoc.id)

        let strokeB = try mark(90)
        try await b.append(strokeB, to: second)
        try await b.saveWorkingFile(bDoc.id)

        try copyFile(two, one)
        _ = try await a.refreshExternalInk(baseDoc.id)
        let kept = try await a.snapshot(baseDoc.id)
        XCTAssertTrue(kept.pages.contains { $0.page.id == second })
        let secondStrokes = try await a.strokes(on: second)
        XCTAssertEqual(secondStrokes, [strokeB])

        let afterMerge = try await a.notebook(baseDoc.id)
        _ = try await a.edit(afterMerge, .deletePages([second]))
        try await a.saveWorkingFile(baseDoc.id)
        try copyFile(one, two)
        _ = try await b.refreshExternalInk(baseDoc.id)
        let deleted = try await b.snapshot(baseDoc.id)
        XCTAssertFalse(deleted.pages.contains { $0.page.id == second })

        _ = try? await a.mergeCloudVersion(oldPackage, into: baseDoc.id)
        let replayed = try await a.snapshot(baseDoc.id)
        XCTAssertFalse(replayed.pages.contains { $0.page.id == second },
                       "a stale package must not resurrect the deliberately deleted page")
    }

    func testMoveOnOneSideAndStrokeOnOtherKeepBoth() async throws {
        let (root, a, b, baseDoc, one, two) = try await setup()
        defer { try? self.fm.removeItem(at: root) }
        let base = baseDoc.pages[0].id
        let withSecond = try await a.edit(baseDoc, .insert(relativeTo: base, side: .after, template: .blank)).notebook
        let second = withSecond.pages[1].id
        let withThird = try await a.edit(withSecond, .insert(relativeTo: second, side: .after, template: .blank)).notebook
        let third = withThird.pages[2].id
        try await a.saveWorkingFile(baseDoc.id)
        try copyFile(one, two)
        _ = try await b.refreshExternalInk(baseDoc.id)
        let bDoc = try await b.notebook(baseDoc.id)

        let beforeMove = try await a.mergeState(for: baseDoc.id)
        let baseOrder = try XCTUnwrap(beforeMove.pages[base.uuidString]?.order.display)
        _ = try await a.edit(withThird, .movePages([third], to: 0))
        try await a.saveWorkingFile(baseDoc.id)

        let strokeB = try mark(50)
        try await b.append(strokeB, to: base)
        try await b.saveWorkingFile(bDoc.id)

        try copyFile(two, one)
        _ = try await a.refreshExternalInk(baseDoc.id)
        let merged = try await a.snapshot(baseDoc.id)
        XCTAssertEqual(merged.pages.map(\.page.id), [third, base, second])
        let baseStrokes = try await a.strokes(on: base)
        XCTAssertEqual(baseStrokes, [strokeB])
        let afterMove = try await a.mergeState(for: baseDoc.id)
        XCTAssertEqual(afterMove.pages[base.uuidString]?.order.display, baseOrder,
                       "receiving the other side's stroke must not advance the unmoved base page order")
    }

    func testVisiblePagesSameButTombstoneHistorySyncsAndOldPackageDoesNotResurrect() async throws {
        let (root, a, b, baseDoc, one, two) = try await setup()
        defer { try? self.fm.removeItem(at: root) }
        let base = baseDoc.pages[0].id
        let withQ = try await a.edit(baseDoc, .insert(relativeTo: base, side: .after, template: .blank)).notebook
        let q = withQ.pages[1].id
        try await a.saveWorkingFile(baseDoc.id)
        try copyFile(one, two)
        _ = try await b.refreshExternalInk(baseDoc.id)
        let oldPackage = root.appendingPathComponent("withQ.notegoose")
        try copyFile(one, oldPackage)

        _ = try await a.edit(withQ, .deletePages([q]))
        try await a.saveWorkingFile(baseDoc.id)
        let aSnapshot = try await a.snapshot(baseDoc.id)
        XCTAssertEqual(aSnapshot.pages.map(\.page.id), [base])

        try copyFile(one, two)
        _ = try await b.refreshExternalInk(baseDoc.id)
        let bSnapshot = try await b.snapshot(baseDoc.id)
        XCTAssertEqual(bSnapshot.pages.map(\.page.id), [base])

        let cold = try NotebookStore(root: root.appendingPathComponent("B"))
        let coldState = try await cold.mergeState(for: baseDoc.id)
        XCTAssertTrue(coldState.pages[q.uuidString]?.hasDeleteHistory == true,
                      "the deletion history must survive even though visible pages match")
        _ = try? await cold.mergeCloudVersion(oldPackage, into: baseDoc.id)
        let replayed = try await cold.snapshot(baseDoc.id)
        XCTAssertEqual(replayed.pages.map(\.page.id), [base],
                       "replaying the old package must not resurrect Q")
    }

    func testUnseenPageDeletedBeforeFirstSyncLeavesVisiblePagesSameButSyncsHistory() async throws {
        let (root, a, b, baseDoc, one, two) = try await setup()
        defer { try? self.fm.removeItem(at: root) }
        let base = baseDoc.pages[0].id
        let withQ = try await a.edit(baseDoc, .insert(relativeTo: base, side: .after, template: .blank)).notebook
        let q = withQ.pages[1].id
        try await a.saveWorkingFile(baseDoc.id)
        let oldPackage = root.appendingPathComponent("withQ.notegoose")
        try copyFile(one, oldPackage)
        _ = try await a.edit(withQ, .deletePages([q]))
        try await a.saveWorkingFile(baseDoc.id)

        let aBefore = try await a.snapshot(baseDoc.id)
        let bBefore = try await b.snapshot(baseDoc.id)
        XCTAssertEqual(aBefore.pages.map(\.page.id), [base])
        XCTAssertEqual(bBefore.pages.map(\.page.id), [base])
        let aStateBefore = try await a.mergeState(for: baseDoc.id)
        let bStateBefore = try await b.mergeState(for: baseDoc.id)
        XCTAssertTrue(aStateBefore.pages[q.uuidString]?.hasDeleteHistory == true)
        XCTAssertNil(bStateBefore.pages[q.uuidString],
                     "B must never have received Q before the deletion history is synced")

        try copyFile(one, two)
        _ = try await b.refreshExternalInk(baseDoc.id)
        let bSnapshot = try await b.snapshot(baseDoc.id)
        XCTAssertEqual(bSnapshot.pages.map(\.page.id), [base])
        let cold = try NotebookStore(root: root.appendingPathComponent("B"))
        let coldState = try await cold.mergeState(for: baseDoc.id)
        XCTAssertTrue(coldState.pages[q.uuidString]?.hasDeleteHistory == true)
        _ = try? await cold.mergeCloudVersion(oldPackage, into: baseDoc.id)
        let replayed = try await cold.snapshot(baseDoc.id)
        XCTAssertEqual(replayed.pages.map(\.page.id), [base])
    }

    func testConcurrentRecolorDuringInsertionKeepsTheDisplacedBranch() async throws {
        let (root, a, b, doc, one, two) = try await setup()
        defer { try? fm.removeItem(at: root) }
        let page = doc.pages[0].id
        let ink = try mark(20)
        try await a.append(ink, to: page)
        try await a.saveWorkingFile(doc.id)
        try copyFile(one, two)
        _ = try await b.refreshExternalInk(doc.id)
        _ = try await a.edit(doc, .recolorInk(page: page, ids: [ink.id], color: .red))
        _ = try await a.edit(doc, .insert(relativeTo: page, side: .after, template: .grid))
        try await a.saveWorkingFile(doc.id)
        _ = try await b.edit(doc, .recolorInk(page: page, ids: [ink.id], color: .blue))
        try await b.saveWorkingFile(doc.id)
        let left = try await a.snapshot(doc.id), right = try await b.snapshot(doc.id)
        try copyFile(two, one)
        _ = try await a.refreshExternalInk(doc.id)
        let cold = try NotebookStore(root: a.root)
        let current = try await cold.snapshot(doc.id)
        XCTAssertEqual(current.pages.count, 2)
        let loser = current.pages[0].strokes == left.pages[0].strokes ? right : left
        XCTAssertNotEqual(current.pages[0].strokes, loser.pages[0].strokes)
        let versions = try await cold.versions(of: doc.id)
        var recovered = [DocumentSnapshot]()
        for version in versions {
            recovered.append(try await cold.versionSnapshot(version.id, of: doc.id))
        }
        XCTAssertTrue(recovered.contains { $0.document == loser.document && $0.pages == loser.pages })
    }

    func testInlineV33PendingSurvivesUpgradeWithoutItsOriginalStage() async throws {
        let c = try await conflicted()
        defer { try? fm.removeItem(at: c.root) }
        await c.a.setStructureFault(.afterCommitBeforePublish)
        do { try await c.a.saveWorkingFile(c.doc.id); XCTFail("Expected interruption") } catch is NoteError {}
        let pending = try await c.a.loadPending(for: c.doc.id)
        var old = try XCTUnwrap(pending)
        let generation = try XCTUnwrap(old.stage)
        let stage = c.a.root.appendingPathComponent("PendingPublications/" + generation.uuidString)
        let target = try NotebookFilePackage.read(stage)
        let snapshot = try await c.a.snapshot(c.doc.id)
        let structure = try XCTUnwrap(NotebookFilePackage.readPageStructure(target.manifest, in: stage))
        let clocks = try NotebookFilePackage.readClocks(target.manifest, in: stage) ?? [:]
        old.stage = nil
        old.snapshot = PendingSnapshot(document: snapshot.document, revision: snapshot.revision,
            pages: snapshot.pages, audio: snapshot.audio, cues: snapshot.cues, tags: snapshot.tags,
            structureData: structure, inkClockPages: clocks, readingPosition: target.manifest.readingPosition)
        old.inkClock = try await c.a.bindingClock(for: target.manifest, in: stage)
        try await c.a.savePending(old, for: c.doc.id)
        try fm.removeItem(at: stage)
        let cold = try NotebookStore(root: c.a.root)
        try await cold.saveWorkingFile(c.doc.id)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(c.one), old.targetDigest)
        let remaining = try await cold.loadPending(for: c.doc.id)
        XCTAssertNil(remaining)
        let reopened = try await cold.snapshot(c.doc.id)
        XCTAssertEqual(reopened.pages, snapshot.pages)
    }

    func testPeerOnlyInsertionDoesNotRemoveAnotherNotebooksProjection() async throws {
        let (root, a, b, blank, file, peer) = try await setup()
        defer { try? fm.removeItem(at: root) }
        try await a.append(mark(20), to: blank.pages[0].id)
        try await a.saveWorkingFile(blank.id)
        try copyFile(file, peer)
        _ = try await b.refreshExternalInk(blank.id)
        let other = try await a.createBlank(title: "Unrelated")
        try await a.append(mark(60), to: other.pages[0].id)
        let database = try Database(a.root.appendingPathComponent("notes.sqlite"), readOnly: true)
        func projection() throws -> [Data] {
            try database.query("SELECT content FROM page_sync WHERE page=?", [.text(other.pages[0].id.uuidString)]) {
                Database.data($0)
            }
        }
        let before = try projection()
        XCTAssertEqual(before.count, 1)
        let branch = try await b.edit(blank, .insert(relativeTo: blank.pages[0].id, side: .after, template: .grid)).notebook
        let addition = try mark(110)
        try await b.append(addition, to: branch.pages[1].id)
        try await b.saveWorkingFile(blank.id)
        let peerDigest = try NotebookFilePackage.verifiedDigest(peer)
        _ = try await a.mergeCloudVersion(peer, into: blank.id)
        let snapshot = try await a.snapshot(blank.id)
        XCTAssertEqual(snapshot.document.pages, branch.pages)
        XCTAssertEqual(snapshot.pages.last?.strokes, [addition])
        XCTAssertEqual(try projection(), before)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(peer), peerDigest)
        try NotebookFilePackage.verifyPublication(NotebookFilePackage.read(file), in: file)
    }

    func testFaultAfterSQLiteCommitBeforePublishPublishesSameTargetOnReopen() async throws {
        let c = try await conflicted()
        defer { try? self.fm.removeItem(at: c.root) }
        await c.a.setStructureFault(.afterCommitBeforePublish)
        do {
            _ = try await c.a.refreshExternalInk(c.doc.id)
            XCTFail("expected simulated interruption")
        } catch {}
        let cold = try NotebookStore(root: c.root.appendingPathComponent("A"))
        let committedSnapshot = try await cold.snapshot(c.doc.id)
        XCTAssertEqual(Set(committedSnapshot.pages.map(\.page.id)), Set([c.doc.pages[0].id, c.x, c.y]))
        let committedState = try await cold.mergeState(for: c.doc.id)
        let committedClock = try await cold.structureClock(for: c.doc.id)
        let pending = try await cold.loadPending(for: c.doc.id)
        XCTAssertNotNil(pending)
        XCTAssertEqual(pending?.targetRevision, committedSnapshot.revision)

        try await cold.saveWorkingFile(c.doc.id)
        let recoveredSnapshot = try await cold.snapshot(c.doc.id)
        XCTAssertEqual(Set(recoveredSnapshot.pages.map(\.page.id)), Set(committedSnapshot.pages.map(\.page.id)))
        XCTAssertEqual(recoveredSnapshot.revision, committedSnapshot.revision)
        let recoveredState = try await cold.mergeState(for: c.doc.id)
        let recoveredClock = try await cold.structureClock(for: c.doc.id)
        let pendingAfter = try await cold.loadPending(for: c.doc.id)
        XCTAssertEqual(recoveredState, committedState)
        XCTAssertEqual(recoveredClock, committedClock)
        XCTAssertNil(pendingAfter)
        let published = try NotebookFilePackage.read(c.one)
        XCTAssertEqual(published.manifest.document.pages.map(\.id).sorted { $0.uuidString < $1.uuidString },
                       committedSnapshot.pages.map(\.page.id).sorted { $0.uuidString < $1.uuidString })
        try NotebookFilePackage.verifyObjects(published, in: c.one)
    }

    func testFaultAfterPublishBeforeBindBindsWithoutRewriting() async throws {
        let c = try await conflicted()
        defer { try? self.fm.removeItem(at: c.root) }
        await c.a.setStructureFault(.afterPublishBeforeBind)
        do {
            _ = try await c.a.refreshExternalInk(c.doc.id)
            XCTFail("expected simulated interruption")
        } catch {}
        let manifestPath = c.one.appendingPathComponent("Manifest.ng")
        let inodeBefore = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: manifestPath.path)[.systemFileNumber] as? NSNumber)
        let digestBefore = try NotebookFilePackage.verifiedDigest(c.one)
        let cold = try NotebookStore(root: c.root.appendingPathComponent("A"))
        let pendingBefore = try await cold.loadPending(for: c.doc.id)
        XCTAssertNotNil(pendingBefore)
        try await cold.saveWorkingFile(c.doc.id)
        let inodeAfter = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: manifestPath.path)[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(inodeBefore, inodeAfter, "already published target must not be rewritten")
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(c.one), digestBefore)
        let pendingAfter = try await cold.loadPending(for: c.doc.id)
        XCTAssertNil(pendingAfter)
        let snapshot = try await cold.snapshot(c.doc.id)
        XCTAssertEqual(Set(snapshot.pages.map(\.page.id)), Set([c.doc.pages[0].id, c.x, c.y]))
    }

    func testFaultAfterBindBeforeClearOnlyClearsMatchingGeneration() async throws {
        let c = try await conflicted()
        defer { try? self.fm.removeItem(at: c.root) }
        await c.a.setStructureFault(.afterBindBeforeClear)
        do {
            _ = try await c.a.refreshExternalInk(c.doc.id)
            XCTFail("expected simulated interruption")
        } catch {}
        let cold = try NotebookStore(root: c.root.appendingPathComponent("A"))
        let pendingValue = try await cold.loadPending(for: c.doc.id)
        let pending1 = try XCTUnwrap(pendingValue)
        let snapshotBefore = try await cold.snapshot(c.doc.id)
        let inodePath = c.one.appendingPathComponent("Manifest.ng")
        let inodeBefore = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: inodePath.path)[.systemFileNumber] as? NSNumber)

        try await cold.saveWorkingFile(c.doc.id)
        let pendingAfterFirst = try await cold.loadPending(for: c.doc.id)
        XCTAssertNil(pendingAfterFirst)
        let inodeAfterFirst = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: inodePath.path)[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(inodeAfterFirst, inodeBefore)
        let snapshotAfterFirst = try await cold.snapshot(c.doc.id)
        XCTAssertEqual(snapshotAfterFirst.revision, snapshotBefore.revision)

        // New structural edit produces generation 2 while generation 1 is still
        // pending; an old confirmation must not clear generation 2.
        let current = try await cold.notebook(c.doc.id)
        let base = c.doc.pages[0].id
        let newer = try await cold.edit(current, .insert(relativeTo: base, side: .after, template: .blank)).notebook
        let z = newer.pages[1].id
        await cold.setStructureFault(.afterCommitBeforePublish)
        do {
            try await cold.saveWorkingFile(c.doc.id)
            XCTFail("expected simulated interruption for generation 2")
        } catch {}
        let pending2Value = try await cold.loadPending(for: c.doc.id)
        let pending2 = try XCTUnwrap(pending2Value)
        XCTAssertNotEqual(pending1.targetDigest, pending2.targetDigest)
        let oldCleared = try await cold.clearPending(for: c.doc.id, expectedDigest: pending1.targetDigest)
        XCTAssertFalse(oldCleared)
        let pendingAfterOld = try await cold.loadPending(for: c.doc.id)
        XCTAssertEqual(pendingAfterOld?.targetDigest, pending2.targetDigest)

        try await cold.saveWorkingFile(c.doc.id)
        let pendingAfterRecovery = try await cold.loadPending(for: c.doc.id)
        XCTAssertNil(pendingAfterRecovery)
        let final = try await cold.snapshot(c.doc.id)
        XCTAssertTrue(final.pages.contains { $0.page.id == z })
    }

    func testIncompatibleGeometryIsExplicitlyBlockedBeforeMutation() async throws {
        let (root, a, b, doc, one, two) = try await setup()
        defer { try? self.fm.removeItem(at: root) }
        let base = doc.pages[0].id
        let aDoc = try await a.edit(doc, .rotatePage(page: base, clockwise: true)).notebook
        try await a.saveWorkingFile(doc.id)
        let b1 = try await b.edit(doc, .rotatePage(page: base, clockwise: true)).notebook
        _ = try await b.edit(b1, .rotatePage(page: base, clockwise: true))
        try await b.saveWorkingFile(doc.id)
        try copyFile(two, one)
        let digestBefore = try NotebookFilePackage.verifiedDigest(one)
        do {
            _ = try await a.refreshExternalInk(doc.id)
            XCTFail("incompatible geometry must be blocked")
        } catch is SyncBlockedError {
            // Expected: local state, source package and pending stay untouched.
        }
        let snapshot = try await a.snapshot(doc.id)
        XCTAssertEqual(snapshot.pages[0].page.mapping, aDoc.pages[0].mapping)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(one), digestBefore)
        let pending = try await a.loadPending(for: doc.id)
        XCTAssertNil(pending)
    }

    func testRemoteChangesDuringPendingWithFailedMergePreservesLocalStateAndPending() async throws {
        let c = try await conflicted()
        defer { try? self.fm.removeItem(at: c.root) }
        await c.a.setStructureFault(.afterCommitBeforePublish)
        do {
            _ = try await c.a.refreshExternalInk(c.doc.id)
            XCTFail("expected simulated interruption")
        } catch {}
        let cold = try NotebookStore(root: c.root.appendingPathComponent("A"))
        let pendingBeforeValue = try await cold.loadPending(for: c.doc.id)
        let pendingBefore = try XCTUnwrap(pendingBeforeValue)
        let snapshotBefore = try await cold.snapshot(c.doc.id)
        let stateBefore = try await cold.mergeState(for: c.doc.id)

        // The remote becomes unreadable while the old target is still pending.
        try Data("broken".utf8).write(to: c.one.appendingPathComponent("Manifest.ng"), options: .atomic)
        do {
            try await cold.saveWorkingFile(c.doc.id)
            XCTFail("expected merge failure")
        } catch {}

        let pendingAfter = try await cold.loadPending(for: c.doc.id)
        XCTAssertEqual(pendingAfter?.targetDigest, pendingBefore.targetDigest,
                       "a failed replacement merge must not discard the old pending target")
        let snapshotAfter = try await cold.snapshot(c.doc.id)
        XCTAssertEqual(snapshotAfter.pages.map(\.page.id), snapshotBefore.pages.map(\.page.id))
        let stateAfter = try await cold.mergeState(for: c.doc.id)
        XCTAssertEqual(stateAfter, stateBefore)
    }

    func testRemoteValidChangeReplacesOldPendingOnlyAfterNewTargetCommits() async throws {
        let c = try await conflicted()
        defer { try? self.fm.removeItem(at: c.root) }
        await c.a.setStructureFault(.afterCommitBeforePublish)
        do {
            _ = try await c.a.refreshExternalInk(c.doc.id)
            XCTFail("expected simulated interruption")
        } catch {}
        let cold = try NotebookStore(root: c.root.appendingPathComponent("A"))
        let pending1Value = try await cold.loadPending(for: c.doc.id)
        let pending1 = try XCTUnwrap(pending1Value)

        let bDoc = try await c.b.notebook(c.doc.id)
        let newerB = try await c.b.edit(bDoc, .insert(relativeTo: c.y, side: .after, template: .blank)).notebook
        let z = newerB.pages[newerB.pages.count - 1].id
        try await c.b.saveWorkingFile(c.doc.id)
        try copyFile(c.two, c.one)

        await cold.setStructureFault(.afterCommitBeforePublish)
        do {
            try await cold.saveWorkingFile(c.doc.id)
            XCTFail("expected simulated interruption for replacement target")
        } catch {}
        let pending2Value = try await cold.loadPending(for: c.doc.id)
        let pending2 = try XCTUnwrap(pending2Value)
        XCTAssertNotEqual(pending1.targetDigest, pending2.targetDigest)
        let committed = try await cold.snapshot(c.doc.id)
        XCTAssertEqual(Set(committed.pages.map(\.page.id)), Set([c.doc.pages[0].id, c.x, c.y, z]))

        await cold.setStructureFault(nil)
        try await cold.saveWorkingFile(c.doc.id)
        let recovered = try await cold.snapshot(c.doc.id)
        XCTAssertEqual(Set(recovered.pages.map(\.page.id)), Set([c.doc.pages[0].id, c.x, c.y, z]))
        let pendingEnd = try await cold.loadPending(for: c.doc.id)
        XCTAssertNil(pendingEnd)
        let published = try NotebookFilePackage.read(c.one)
        XCTAssertEqual(Set(published.manifest.document.pages.map(\.id)), Set([c.doc.pages[0].id, c.x, c.y, z]))
        try NotebookFilePackage.verifyObjects(published, in: c.one)
    }
}

extension PageStructureRealMergeTests {
    /// Start with shared page history and a stroke. A brand-new blank package
    /// without history only exercises the legacy upgrade path.
    private func sharedV16() async throws -> (URL, NotebookStore, NotebookStore, Notebook, URL, URL) {
        let root = try NativePackage.directory()
        let first = root.appendingPathComponent("One/com~apple~CloudDocs")
        let second = root.appendingPathComponent("Two/com~apple~CloudDocs")
        for folder in [first, second] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let a = try NotebookStore(root: root.appendingPathComponent("A"))
        let blank = try await a.createBlank(title: "Shared")
        let note = try await a.edit(blank, .insert(relativeTo: blank.pages[0].id, side: .after, template: .blank)).notebook
        let one = try await a.createWorkingFile(note.id, in: first, external: true)
        try await a.append(mark(10), to: note.pages[0].id)
        try await a.saveWorkingFile(note.id)
        XCTAssertNotNil(try NotebookFilePackage.read(one).manifest.pageStructure)
        let two = second.appendingPathComponent(one.lastPathComponent)
        try copyFile(one, two)
        let b = try NotebookStore(root: root.appendingPathComponent("B"))
        _ = try await b.openWorkingFile(two, external: true) { _ in [] }
        return (root, a, b, note, one, two)
    }

    private func outline(_ title: String, on page: UUID) -> NotebookContents {
        NotebookContents(headings: [NotebookHeading(title: title, depth: 0, pageID: page)], sources: [])
    }

    func testCoverAndOutlineSurvivePassiveRefreshAndOldDelivery() async throws {
        let (root, a, b, book, one, two) = try await sharedV16()
        defer { try? fm.removeItem(at: root) }
        let id = book.id, page = book.pages[1].id
        let old = root.appendingPathComponent("Baseline.notegoose")
        try copyFile(one, old)
        let headings = outline("Updated", on: page)
        _ = try await a.edit(book, .editContents(page: page, before: nil, after: headings))
        try await a.perform(.setCover(id, page: page))
        try await a.saveWorkingFile(id)
        for incoming in [one, old] {
            try copyFile(incoming, two)
            _ = try await b.refreshExternalInk(id)
            let local = try await b.notebook(id)
            let file = try NotebookFilePackage.read(two)
            XCTAssertEqual(local.contents, headings)
            XCTAssertEqual(local.coverPageID, page)
            XCTAssertEqual(file.manifest.document, local)
        }
        try copyFile(two, one)
        _ = try await a.refreshExternalInk(id)
        let cold = try NotebookStore(root: root.appendingPathComponent("Cold"))
        let reopened = try await cold.openWorkingFile(one) { _ in [] }
        XCTAssertEqual(reopened.coverPageID, page)
        XCTAssertEqual(reopened.contents, headings)
    }

    func testIndependentCoverAndOutlineConvergeWhileConcurrentOutlinesPause() async throws {
        let (root, a, b, book, one, two) = try await sharedV16()
        defer { try? fm.removeItem(at: root) }
        let id = book.id, page = book.pages[1].id
        let first = outline("First", on: page)
        try await a.perform(.setCover(id, page: page))
        _ = try await b.edit(book, .editContents(page: page, before: nil, after: first))
        try await a.saveWorkingFile(id)
        try await b.saveWorkingFile(id)
        try copyFile(one, two)
        _ = try await b.refreshExternalInk(id)
        let merged = try await b.notebook(id)
        XCTAssertEqual(merged.coverPageID, page)
        XCTAssertEqual(merged.contents, first)
        try copyFile(two, one)
        _ = try await a.refreshExternalInk(id)
        let left = try await a.notebook(id)
        XCTAssertEqual(left, merged)
        guard left.contents == first, merged.contents == first else { return }
        let x = outline("A", on: page), y = outline("B", on: page)
        _ = try await a.edit(left, .editContents(page: page, before: first, after: x))
        _ = try await b.edit(merged, .editContents(page: page, before: first, after: y))
        try await a.saveWorkingFile(id)
        try await b.saveWorkingFile(id)
        try copyFile(two, one)
        let digest = try NotebookFilePackage.verifiedDigest(one)
        do {
            _ = try await a.refreshExternalInk(id)
            XCTFail("Concurrent headings must not overwrite each other")
        } catch is SyncBlockedError {}
        let own = try await a.notebook(id)
        XCTAssertEqual(own.contents, x)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(one), digest)
        XCTAssertEqual(try NotebookFilePackage.read(one).manifest.document.contents, y)
    }

    func testUnclockedOutlineMustMatchTheVerifiedOriginalInEitherOrder() async throws {
        let (root, _, _, original, _, _) = try await sharedV16()
        defer { try? fm.removeItem(at: root) }
        let p = original.pages[0].id
        var base = original, modern = original, unclocked = original
        var old = outline("Baseline", on: p)
        old.sources = ["pdf2", "pdf1"]
        old.sourcePages = ["pdf1": [2, 1]]
        base.contents = old
        modern.contents = outline("New", on: p)
        unclocked.contents = outline("Legacy change", on: p)
        var written = SyncDocumentState(document: base.id, clock: .init(["a": 2]))
        try written.noteMetadataChanges(from: base, to: modern)
        let legacy = SyncDocumentState(document: base.id, clock: .init(["a": 1]))
        for reversed in [false, true] {
            func merge(_ older: Notebook) throws -> DocumentMetadata {
                try DocumentMetadata.reconcile(local: reversed ? older : modern, remote: reversed ? modern : older,
                    peer: nil, localState: reversed ? legacy : written, remoteState: reversed ? written : legacy,
                    peerState: nil, base: DocumentMetadata(base), diskUnchanged: false, localUnchanged: false)
            }
            base.contents?.sources = ["pdf1", "pdf2"]
            base.contents?.sourcePages = ["pdf1": [1, 2]]
            XCTAssertEqual(try merge(base).outline, modern.contents)
            XCTAssertThrowsError(try merge(unclocked)) { XCTAssertTrue($0 is SyncBlockedError) }
        }
    }

    func testSingleRotationDoesNotConsumeConcurrentInkFromEarlierCoordinates() async throws {
        let (root, a, b, book, one, two) = try await sharedV16()
        defer { try? fm.removeItem(at: root) }
        let id = book.id, p = book.pages[0].id
        _ = try await a.edit(book, .rotatePage(page: p, clockwise: true))
        try await a.saveWorkingFile(id)
        let rotated = try await a.snapshot(id)
        try await b.append(mark(45), to: p)
        try await b.saveWorkingFile(id)
        try copyFile(two, one)
        let digest = try NotebookFilePackage.verifiedDigest(one)
        do {
            _ = try await a.refreshExternalInk(id)
            XCTFail("Rotation did not observe the new stroke")
        } catch is SyncBlockedError {}
        let result = try await a.snapshot(id)
        XCTAssertEqual(result.pages, rotated.pages)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(one), digest)
        let cold = try NotebookStore(root: root.appendingPathComponent("Cold"))
        let read = try await cold.openWorkingFile(one) { _ in [] }
        let snapshot = try await cold.snapshot(read.id)
        XCTAssertEqual(snapshot.pages.first?.strokes.count, 2)
    }

    func testExistingV16AcceptsSingleWriterBookmarkThenRotation() async throws {
        let (root, a, b, book, one, two) = try await sharedV16()
        defer { try? fm.removeItem(at: root) }
        let id = book.id, p = book.pages[0].id
        let mark = ReadingBookmark(title: "Start", point: Point(40, 40), alignment: Point(0.5, 0.5), zoom: 1)
        var doc = book
        for command in [PageCommand.updateBookmark(page: p, before: nil, after: mark),
                        .rotatePage(page: p, clockwise: true)] {
            doc = try await a.edit(doc, command).notebook
            try await a.saveWorkingFile(id)
            XCTAssertEqual(try NotebookFilePackage.read(one).manifest.document, doc)
            try copyFile(one, two)
            _ = try await b.refreshExternalInk(id)
            let received = try await b.snapshot(id)
            let expected = try await a.snapshot(id)
            XCTAssertEqual(received.document, doc)
            XCTAssertEqual(received.pages, expected.pages)
            let blocked = try await b.syncBlockedReason(for: id)
            XCTAssertNil(blocked)
        }
    }
}

extension PageStructureRealMergeTests {
    @MainActor
    func testBlockedCloudReopensLocalInkEvenIfProviderGoesOffline() async throws {
        let (root, a, b, book, one, two) = try await sharedV16()
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        let id = book.id, p = book.pages[0].id
        let rotated = try await a.edit(book, .rotatePage(page: p, clockwise: true)).notebook
        try await a.saveWorkingFile(id)
        let remoteInk = try mark(45)
        try await b.append(remoteInk, to: p)
        try await b.saveWorkingFile(id)
        try copyFile(two, one)
        let digest = try NotebookFilePackage.verifiedDigest(one)
        do { _ = try await a.refreshExternalInk(id); XCTFail("Expected incompatibility") }
        catch is SyncBlockedError { }
        let stroke = try mark(70)
        try await a.append(stroke, to: rotated.pages[0].id)
        do { _ = try await a.publishAndCheck(id); XCTFail("Unexpected publication") }
        catch is SyncBlockedError {}
        let cold = try NotebookStore(root: root.appendingPathComponent("A"))
        let local = try await cold.snapshot(id)
        XCTAssertTrue(local.pages[0].strokes.contains(stroke))
        let file = try await cold.workingFile(for: id)
        let url = try XCTUnwrap(file)
        for _ in 0..<2 {
            let book = try await cold.openWorkingFile(url, preservingConflictsIn: home, external: true) { _ in [] }
            XCTAssertEqual(book, rotated)
            let paused = try await cold.pausedNotebook(id)
            XCTAssertEqual(paused, rotated)
        }
        let after = try await cold.snapshot(id)
        XCTAssertEqual(local.pages, after.pages)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(one), digest)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.path), [])
        let copy = try NotebookStore(root: root.appendingPathComponent("Foreign"))
        let seen = try await copy.openWorkingFile(one,external:true) { _ in [] }
        let visible = try await copy.snapshot(seen.id)
        XCTAssertTrue(visible.pages[0].strokes.contains(remoteInk))
        XCTAssertFalse(visible.pages[0].strokes.contains(stroke))
        try fm.moveItem(at: one, to: root.appendingPathComponent("Offline.notegoose"))
        let offlineCatalog = try await cold.fileCatalog(in: home, includingExternal: true)
        XCTAssertTrue(offlineCatalog.entries.contains { $0.id == id })
        let offline = try await cold.pausedNotebook(id)
        XCTAssertEqual(offline, rotated)
        let more = try mark(95)
        try await cold.append(more, to: p)
        let reopened = try await cold.snapshot(id)
        XCTAssertTrue(reopened.pages[0].strokes.contains(more))
        let stillBlocked = try await cold.syncBlockedReason(for: id)
        XCTAssertNotNil(stillBlocked)
    }
    func testOrdinaryProviderPreservesExistingConflictCopy() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        let first = root.appendingPathComponent("PlainOne"), second = root.appendingPathComponent("PlainTwo")
        for x in [home, first, second] { try fm.createDirectory(at: x, withIntermediateDirectories: true) }
        let a = try NotebookStore(root: root.appendingPathComponent("A"))
        let b = try NotebookStore(root: root.appendingPathComponent("B"))
        let doc = try await a.createBlank(title: "Plain")
        let one = try await a.createWorkingFile(doc.id, in: first, external: true)
        let two = second.appendingPathComponent(one.lastPathComponent)
        try copyFile(one, two)
        _ = try await b.openWorkingFile(two, external: true) { _ in [] }
        let rotated = try await a.edit(doc, .rotatePage(page: doc.pages[0].id, clockwise: true)).notebook
        let remoteInk = try mark(45)
        try await b.append(remoteInk, to: doc.pages[0].id)
        try await b.saveWorkingFile(doc.id)
        try copyFile(two, one)
        let digest = try NotebookFilePackage.verifiedDigest(one)
        let cold = try NotebookStore(root: root.appendingPathComponent("A"))
        let incoming = try await cold.openWorkingFile(one, preservingConflictsIn: home, external:true) { _ in [] }
        XCTAssertNotEqual(incoming.id, doc.id)
        let local = try await cold.snapshot(doc.id)
        XCTAssertEqual(local.document, rotated)
        let new = try await cold.snapshot(incoming.id)
        XCTAssertTrue(new.pages[0].strokes.contains(where: { $0.raw == remoteInk.raw }))
        let localLink = try await cold.workingFile(for: doc.id)
        let copy = try XCTUnwrap(localLink)
        XCTAssertTrue(copy.resolvingSymlinksInPath().path.hasPrefix(home.resolvingSymlinksInPath().path))
        XCTAssertTrue(fm.fileExists(atPath: copy.path))
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(one), digest)
    }
}

extension PageStructureRealMergeTests {
    private func divergedGeometry() async throws -> (URL, NotebookStore, Notebook, URL, Stroke) {
        let (root, a, b, book, file, other) = try await sharedV16()
        let page = book.pages[0].id
        let rotated = try await a.edit(book, .rotatePage(page: page, clockwise: true)).notebook
        try await a.saveWorkingFile(book.id)
        let ink = try mark(98)
        try await b.append(ink, to: page)
        try await b.saveWorkingFile(book.id)
        try copyFile(other, file)
        do { _ = try await a.refreshExternalInk(book.id); XCTFail("Unsafe merge") }
        catch is SyncBlockedError {}
        return (root, a, rotated, file, ink)
    }

    func testConcurrentConflictCopiesAreIndependentAndRetryAfterInterruption() async throws {
        let (root, a, book, file, remoteInk) = try await divergedGeometry()
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        let digest = try NotebookFilePackage.verifiedDigest(file)
        let id = book.id
        let before = try await a.link(id)
        XCTAssertEqual(before?.conflictDigest, digest)
        do {
            _ = try await NotebookStore.$beforeWorkingFileWrite.withValue({ throw CocoaError(.fileWriteUnknown) }) {
                try await a.preserveConflict(id, in: home, allowsPDF: { _ in true }) { _ in [] }
            }
            XCTFail("Expected an interrupted file publication")
        } catch CocoaError.fileWriteUnknown {}
        let interrupted = try await a.catalog()
        XCTAssertEqual(interrupted.entries.count, 2)
        let cold = try NotebookStore(root: root.appendingPathComponent("A"))
        async let one = a.preserveConflict(id, in: home, allowsPDF: { _ in true }) { _ in [] }
        async let two = cold.preserveConflict(id, in: home, allowsPDF: { _ in true }) { _ in [] }
        let (first, second) = try await (one, two)
        let copy = try XCTUnwrap(first)
        XCTAssertEqual(copy, second)
        XCTAssertNotEqual(copy.id, id)
        XCTAssertNotEqual(copy.pages[0].id, book.pages[0].id)
        let copied = try await cold.snapshot(copy.id)
        XCTAssertTrue(copied.pages[0].strokes.contains { $0.raw == remoteInk.raw })
        let mine = try await cold.notebook(id)
        XCTAssertEqual(mine, book)
        let own = try await cold.link(id)
        XCTAssertEqual(own?.digest, before?.digest)
        XCTAssertEqual(own?.blocked, before?.blocked)
        let files = try LocalDocuments.workingPackages(in: home)
        XCTAssertEqual(files.count, 1)
        let copyFile = try XCTUnwrap(files.first)
        let written = try NotebookFilePackage.read(copyFile)
        XCTAssertEqual(written.manifest.document.id, copy.id)
        try NotebookFilePackage.verifyObjects(written, in: copyFile)
        try await cold.append(mark(111), to: copy.pages[0].id)
        try await cold.saveWorkingFile(copy.id)
        let again = try await a.preserveConflict(id, in: home, allowsPDF: { _ in true }) { _ in [] }
        XCTAssertEqual(again?.id, copy.id)
        XCTAssertEqual(try LocalDocuments.workingPackages(in: home).count, 1)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), digest)
        let final = try await a.catalog()
        XCTAssertEqual(final.entries.count, 2)
        try fm.removeItem(at: copyFile)
        try await cold.pruneMissingWorkingFiles(in: home)
        let deleted = try await cold.preserveConflict(id, in: home, allowsPDF: { _ in true }) { _ in [] }
        XCTAssertNil(deleted)
        XCTAssertTrue(try LocalDocuments.workingPackages(in: home).isEmpty)
    }

    func testConflictCopyRejectsDifferentDeliveryAndUnverifiedObjects() async throws {
        let (root, a, book, file, _) = try await divergedGeometry()
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        let replacement = try NotebookStore(root: root.appendingPathComponent("Replacement"))
        let external = try await replacement.openWorkingFile(file, external: true) { _ in [] }
        let saved = root.appendingPathComponent("Old.notegoose")
        try fm.copyItem(at: file, to: saved)
        try await replacement.append(mark(130), to: external.pages[0].id)
        try await replacement.saveWorkingFile(external.id)
        do {
            _ = try await a.preserveConflict(book.id, in: home, allowsPDF: { _ in true }) { _ in [] }
            XCTFail("A replacement cannot stand in for an earlier branch")
        } catch CocoaError.fileReadNoSuchFile {}
        try copyFile(saved, file)
        let state = try NotebookFilePackage.read(file)
        let entry = try XCTUnwrap(state.manifest.entries.first)
        try Data([5]).write(to: try NotebookFilePackage.objects(file).appendingPathComponent(entry.sha256))
        do {
            _ = try await a.preserveConflict(book.id, in: home, allowsPDF: { _ in true }) { _ in [] }
            XCTFail("Damaged objects must not produce a copy")
        } catch {}
        let catalog = try await a.catalog()
        XCTAssertEqual(catalog.entries.count, 1)
        let paused = try await a.pausedNotebook(book.id)
        XCTAssertEqual(paused, book)
    }
}

extension PageStructureRealMergeTests {
    func testPDFConflictChecksCopyPermissionAgainAfterCrash() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        let pdf = root.appendingPathComponent("Sample.pdf")
        var box = CGRect(x: 0, y: 0, width: 180, height: 240)
        let writer = try XCTUnwrap(CGContext(pdf as CFURL, mediaBox: &box, nil))
        writer.beginPDFPage(nil)
        writer.fill(CGRect(x: 10, y: 10, width: 20, height: 20))
        writer.endPDFPage()
        writer.closePDF()
        let a = try NotebookStore(root: root.appendingPathComponent("A"))
        let b = try NotebookStore(root: root.appendingPathComponent("B"))
        let book = try await a.importPDF(pdf) { try PDFSource.pages($0) }
        let page = book.pages[0].id
        let cloud = root.appendingPathComponent("com~apple~CloudDocs")
        try fm.createDirectory(at: cloud, withIntermediateDirectories: true)
        let file = try await a.createWorkingFile(book.id, in: cloud, external: true)
        _ = try await b.openWorkingFile(file, external: true) { try PDFSource.pages($0) }
        _ = try await a.edit(book, .rotatePage(page: page, clockwise: true))
        try await b.append(mark(37), to: page)
        try await b.saveWorkingFile(book.id)
        do { try await a.saveWorkingFile(book.id); XCTFail("Expected geometry conflict") }
        catch is SyncBlockedError {}
        let denied = try await a.preserveConflict(book.id, in: home, allowsPDF: { _ in false }) { try PDFSource.pages($0) }
        XCTAssertNil(denied)
        do {
            _ = try await NotebookStore.$beforeWorkingFileWrite.withValue({ throw CocoaError(.fileWriteUnknown) }) {
                try await a.preserveConflict(book.id, in: home, allowsPDF: { _ in true }) { try PDFSource.pages($0) }
            }
            XCTFail("Expected interrupted publication")
        } catch CocoaError.fileWriteUnknown {}
        let cold = try NotebookStore(root: root.appendingPathComponent("A"))
        let refused = try await cold.preserveConflict(book.id, in: home, allowsPDF: { _ in false }) { try PDFSource.pages($0) }
        XCTAssertNil(refused)
        XCTAssertTrue(try LocalDocuments.workingPackages(in: home).isEmpty)
        let resumed = try await cold.preserveConflict(book.id, in: home, allowsPDF: { _ in true }) { try PDFSource.pages($0) }
        XCTAssertNotNil(resumed)
        XCTAssertEqual(resumed?.sourceHash, book.sourceHash)
        XCTAssertEqual(try LocalDocuments.workingPackages(in: home).count, 1)
    }
}
