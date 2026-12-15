// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import DocumentCore
import Foundation
import InkEngine
import NativeDocumentIO
import NativeDocumentReader
@testable import Persistence
import XCTest

final class CloudInkPendingTests: XCTestCase {
    private let fm = FileManager.default

    private func mark(_ x: Double) throws -> Stroke {
        try NativePenModel().stroke([Sample(Point(x, 30), 0), Sample(Point(x + 20, 45), 0.12)], brush: Brush())
    }

    private func versionFixture(in root: URL) async throws -> (NotebookStore, DocumentSnapshot, URL, URL) {
        let store = try NotebookStore(root: root.appendingPathComponent("Library"))
        let book = try await store.createBlank(title: "Version")
        try await store.append(mark(30), to: book.pages[0].id)
        let folder = root.appendingPathComponent("com~apple~CloudDocs")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = try await store.createWorkingFile(book.id, in: folder, external: true)
        let snapshot = try await store.snapshot(book.id)
        let peer = root.appendingPathComponent("Unresolved.notegoose")
        let manifest = try NotebookFilePackage.read(file).manifest
        let clocks = try XCTUnwrap(NotebookFilePackage.readClocks(manifest, in: file))
        let v15 = try NotebookFilePackage.write(snapshot, at: peer, replacing: nil, writer: UUID(),
            position: nil, pdf: { _ in root }, image: { _ in root }, audio: { _ in root }, pageInkClocks: clocks)
        XCTAssertEqual(v15.manifest.version, 15)
        return (store, snapshot, file, peer)
    }

    func testPausedVersionSurvivesIncompleteDeliveryAndLocalPublicationUntilReviewSucceeds() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let (store, snapshot, file, peer) = try await versionFixture(in: root)
        let id = snapshot.document.id
        do { _ = try await store.mergeCloudVersion(peer, into: id); XCTFail("Missing version history") }
        catch is SyncBlockedError {}
        let paused = try await store.link(id)
        let reason = try XCTUnwrap(paused?.blocked)
        let version = try NotebookFilePackage.read(peer)
        XCTAssertEqual(paused?.conflictDigest, version.digest)
        let home = root.appendingPathComponent("Home")
        let missing = root.appendingPathComponent("Downloading.notegoose")
        let copied = try await NotebookStore.$additionalConflictVersions.withValue([missing, peer]) {
            try await store.preserveConflict(id, in: home, allowsPDF: { _ in true }) { _ in [] }
        }
        let copy = try XCTUnwrap(copied)
        XCTAssertNotEqual(copy.id, id)
        let originalKey = try await store.conflictIdentifier(for: id)
        XCTAssertNotNil(originalKey)
        let entry = try XCTUnwrap(version.manifest.entries.first { $0.kind == .page })
        try fm.removeItem(at: peer.appendingPathComponent("Objects/\(entry.sha256)"))
        let extra = try mark(100)
        try await NotebookStore.$additionalConflictVersions.withValue([peer]) {
            // No-op refresh, explicit retry, then a changed primary. None can
            // acknowledge the unresolved version until its objects are readable.
            for attempt in 0..<3 {
                let cold = try NotebookStore(root: store.root)
                if attempt == 2 { try await cold.append(extra, to: snapshot.document.pages[0].id) }
                do {
                    if attempt == 0 { _ = try await cold.refreshExternalInk(id) }
                    else { _ = try await cold.publishAndCheck(id, retryBlocked: true) }
                    XCTFail("Incomplete version lifted the pause")
                } catch let blocked as SyncBlockedError { XCTAssertEqual(blocked.reason, reason) }
                let retained = try await cold.link(id)
                XCTAssertEqual(retained?.blocked, reason)
                XCTAssertEqual(retained?.conflictDigest, version.digest)
                XCTAssertEqual(retained?.digest, try NotebookFilePackage.verifiedDigest(file))
            }
        }
        let cold = try NotebookStore(root: store.root)
        let saved = try await cold.snapshot(id)
        XCTAssertEqual(saved.pages[0].strokes, snapshot.pages[0].strokes + [extra])
        // Publishing an additional local stroke must not fork the same version twice.
        let repeatedKey = try await cold.conflictIdentifier(for: id)
        XCTAssertEqual(originalKey, repeatedKey)
        let repeated = try await cold.preserveConflict(id, in: home, allowsPDF: { _ in true }) { _ in [] }
        XCTAssertEqual(repeated?.id, copy.id)
        let fork = try await cold.snapshot(copy.id)
        XCTAssertEqual(fork.pages[0].strokes.map(\.raw), snapshot.pages[0].strokes.map(\.raw))
        XCTAssertEqual(try LocalDocuments.workingPackages(in: home).count, 1)
        _ = try await cold.publishAndCheck(id, retryBlocked: true) // Provider removed the conflicting version.
        let cleared = try await cold.link(id)
        XCTAssertNil(cleared?.blocked)
        XCTAssertNil(cleared?.conflictDigest)
    }

    func testRetryTracksPrimaryThenPeerEvenWhenThePauseReasonRepeats() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let (store, snapshot, file, peer) = try await versionFixture(in: root)
        let id = snapshot.document.id
        let old = try NotebookFilePackage.read(file)
        let index = file.appendingPathComponent("Manifest.ng")
        let original = try Data(contentsOf: index)
        let clocks = try XCTUnwrap(NotebookFilePackage.readClocks(old.manifest, in: file))
        let primary = try NotebookFilePackage.write(snapshot, at: file, replacing: old, writer: UUID(),
            position: nil, pdf: { _ in root }, image: { _ in root }, audio: { _ in root }, pageInkClocks: clocks)
        XCTAssertNotEqual(primary.digest, try NotebookFilePackage.verifiedDigest(peer))
        do { _ = try await store.mergeCloudVersion(peer, into: id); XCTFail("Expected primary block") }
        catch let blocked as SyncBlockedError { XCTAssertEqual(blocked.incomingDigest, primary.digest) }
        let first = try await store.link(id)
        XCTAssertEqual(first?.conflictDigest, primary.digest)

        try original.write(to: index, options: .atomic)
        var peerReason: String?
        for _ in 0..<2 {
            let replacement = try NotebookFilePackage.write(snapshot, at: peer, replacing: NotebookFilePackage.read(peer),
                writer: UUID(), position: nil, pdf: { _ in root }, image: { _ in root }, audio: { _ in root },
                pageInkClocks: clocks)
            do {
                _ = try await NotebookStore.$additionalConflictVersions.withValue([peer]) {
                    try await store.publishAndCheck(id, retryBlocked: true)
                }
                XCTFail("Expected peer block")
            } catch let blocked as SyncBlockedError {
                XCTAssertEqual(blocked.incomingDigest, replacement.digest)
                if let peerReason { XCTAssertEqual(blocked.reason, peerReason) }
                peerReason = blocked.reason
            }
            let saved = try await store.link(id)
            XCTAssertEqual(saved?.blocked, peerReason)
            XCTAssertEqual(saved?.conflictDigest, replacement.digest)
            XCTAssertEqual(saved?.digest, old.digest)
        }
        // A readable, mergeable replacement clears the old reason.
        try fm.removeItem(at: peer)
        try fm.copyItem(at: file, to: peer)
        _ = try await NotebookStore.$additionalConflictVersions.withValue([peer]) {
            try await store.publishAndCheck(id, retryBlocked: true)
        }
        let cleared = try await store.link(id)
        XCTAssertNil(cleared?.blocked)
        XCTAssertNil(cleared?.conflictDigest)
    }

    func testIncompleteVersionDoesNotPauseAnOrdinaryRefresh() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let (store, snapshot, file, peer) = try await versionFixture(in: root)
        let id = snapshot.document.id, digest = try NotebookFilePackage.verifiedDigest(file)
        try fm.removeItem(at: peer.appendingPathComponent("Manifest.ng"))
        let changes = try await NotebookStore.$additionalConflictVersions.withValue([peer]) {
            try await store.refreshExternalInk(id)
        }
        XCTAssertTrue(changes.isEmpty)
        let current = try await store.link(id)
        XCTAssertNil(current?.blocked)
        XCTAssertNil(current?.conflictDigest)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), digest)
    }

    private enum FirstErase { case current, legacy, missingEvidence, undoAdd, insertedPage, wholeEraser }

    // Both replicas start with S. A removes it locally, but B publishes S+T
    // before A gets a chance to write. Only T should survive publication.
    private func firstErase(_ scenario: FirstErase) async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let library = root.appendingPathComponent("A")
        let a = try NotebookStore(root: library)
        let folder = root.appendingPathComponent("One/com~apple~CloudDocs")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let doc = try await a.createBlank(title: "Seed")
        let id = doc.id, page = doc.pages[0].id
        let original = try mark(10), addition = try mark(70)
        try await a.append(original, to: page)
        let file: URL
        if scenario == .current {
            file = try await a.createWorkingFileInBackground(id, in: folder, external: true)
        } else {
            // Reproduce a v16 initial publication predating first-save clocks.
            file = folder.appendingPathComponent("Seed.notegoose")
            let writer = UUID()
            let seed = try await a.snapshot(id)
            let history = try await a.structureArchiveData(for: id)
            let state = try NotebookFilePackage.write(seed, at: file, replacing: nil, writer: writer, position: nil,
                pdf: { _ in root }, image: { _ in root }, audio: { _ in root }, pageStructure: history)
            try await a.bind(id, at: file, writer: writer, digest: state.digest, revision: seed.revision,
                             fileDocumentID: id, external: true, metadata: doc)
        }
        let base = try NotebookFilePackage.read(file)
        let checkpoint = try await a.link(id)
        XCTAssertEqual(base.manifest.version, 16)
        XCTAssertEqual(base.manifest.pageInkClocks?[page.uuidString] != nil, scenario == .current)
        XCTAssertEqual(checkpoint?.inkClock != nil, scenario == .current)
        let other = root.appendingPathComponent("Two/com~apple~CloudDocs/" + file.lastPathComponent)
        try fm.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: file, to: other)
        let b = try NotebookStore(root: root.appendingPathComponent("B"))
        _ = try await b.openWorkingFile(other, external: true) { _ in [] }
        let removal: PageCommand
        switch scenario {
        case .undoAdd: removal = .undo
        case .wholeEraser:
            removal = .partialErase(page: page, trail: [Point(10, 30), Point(30, 45)], wholeIDs: [original.id])
        default: removal = .eraseStrokes(page: page, ids: [original.id])
        }
        _ = try await a.edit(doc, removal)
        let erased = try await a.strokes(on: page)
        XCTAssertTrue(erased.isEmpty)
        try await b.append(addition, to: page)
        if scenario == .insertedPage {
            _ = try await b.edit(doc, .insert(relativeTo: page, side: .after, template: .blank))
        }
        _ = try await b.publishWorkingFile(id)
        let remote = try NotebookFilePackage.read(other)
        XCTAssertNotNil(remote.manifest.pageInkClocks?[page.uuidString])
        try fm.removeItem(at: file)
        try fm.copyItem(at: other, to: file)
        if scenario == .missingEvidence {
            let db = try Database(library.appendingPathComponent("notes.sqlite"))
            try db.run("DELETE FROM operations WHERE doc=? AND command='eraseStrokes'", [.text(id.uuidString)])
            do {
                _ = try await a.publishWorkingFile(id)
                XCTFail("Cannot infer an erase from a missing stroke alone")
            } catch is SyncBlockedError {}
            let local = try await a.strokes(on: page)
            let link = try await a.link(id)
            let pending = try await a.loadPending(for: id)
            XCTAssertTrue(local.isEmpty)
            XCTAssertEqual(link?.digest, base.digest)
            XCTAssertNotNil(link?.blocked)
            XCTAssertNil(pending)
            XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), remote.digest)
            return
        }
        let restarted = try NotebookStore(root: library)
        _ = try await restarted.publishWorkingFile(id)
        let local = try await restarted.strokes(on: page)
        let dirty = try await restarted.hasUnpublishedEdits(id)
        XCTAssertEqual(local, [addition])
        XCTAssertFalse(dirty)
        let fresh = try NotebookStore(root: root.appendingPathComponent("Reader"))
        let reopened = try await fresh.openWorkingFile(file) { _ in [] }
        let published = try await fresh.snapshot(reopened.id)
        XCTAssertEqual(published.pages[0].strokes, [addition])
        XCTAssertEqual(published.pages.count, scenario == .insertedPage ? 2 : 1)
        let final = try await restarted.link(id)
        let clock = try await restarted.decodeClock(final?.inkClock, note: reopened)
        XCTAssertEqual(clock.strokes[page]?[original.id]?.visibility, 1)
        if scenario == .legacy {
            // Deliberately undoing the erase must still restore the original
            // mark in front of the newly received one.
            _ = try await restarted.edit(reopened, .undo)
            _ = try await restarted.publishWorkingFile(id)
            let restored = try await restarted.strokes(on: page)
            XCTAssertEqual(restored, [original, addition])
        }
    }

    func testInitialClockProtectsErasureBeforeFirstConcurrentPublication() async throws {
        try await firstErase(.current)
    }

    func testUnclockedErasureSurvivesFirstPeerPublicationAndRestart() async throws {
        try await firstErase(.legacy)
    }

    func testUnclockedWholeStrokeEraserSurvivesFirstPeerPublication() async throws {
        try await firstErase(.wholeEraser)
    }

    func testUnclockedMissingErasureEvidenceBlocksWithoutChangingEitherSide() async throws {
        try await firstErase(.missingEvidence)
    }

    func testUnclockedUndoOfOriginalStrokeSurvivesFirstPeerPublication() async throws {
        try await firstErase(.undoAdd)
    }

    func testUnclockedErasureSurvivesConcurrentPageInsertion() async throws {
        try await firstErase(.insertedPage)
    }

    // Publish the complete page structure before forking. Both replicas then
    // change only the ink on page one. Page two already has its own clock.
    private func conflict(in root: URL, third: URL? = nil) async throws -> (NotebookStore, Notebook, URL, [Stroke]) {
        let a = try NotebookStore(root: root.appendingPathComponent("A"))
        let blank = try await a.createBlank(title: "Ink")
        let page = blank.pages[0].id
        let doc = try await a.edit(blank, .insert(relativeTo: page, side: .after, template: .blank)).notebook
        let folder = root.appendingPathComponent("One/com~apple~CloudDocs")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = try await a.createWorkingFile(doc.id, in: folder, external: true)
        let base = try mark(10), left = try mark(40), right = try mark(70)
        try await a.append(base, to: page)
        try await a.append(mark(100), to: doc.pages[1].id)
        try await a.saveWorkingFile(doc.id)
        if let third {
            try fm.createDirectory(at: third.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: file, to: third)
        }

        let second = root.appendingPathComponent("Two/com~apple~CloudDocs/" + file.lastPathComponent)
        try fm.createDirectory(at: second.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: file, to: second)
        let b = try NotebookStore(root: root.appendingPathComponent("B"))
        let imported = try await b.openWorkingFile(second, external: true) { _ in [] }
        XCTAssertEqual(imported, doc)
        try await a.append(left, to: page)
        try await b.append(right, to: page)
        try await a.saveWorkingFile(doc.id)
        try await b.saveWorkingFile(doc.id)
        try fm.removeItem(at: file)
        try fm.copyItem(at: second, to: file)
        return (a, doc, file, [base, left, right])
    }

    private func inode(_ url: URL) throws -> NSNumber {
        try XCTUnwrap(fm.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)
    }

    private func interrupt(_ store: NotebookStore, _ id: UUID, at fault: NotebookStore.StructureFault) async throws {
        await store.setStructureFault(fault)
        do {
            _ = try await store.refreshExternalInk(id)
            XCTFail("Missing interruption at \(fault)")
        } catch {
            let remaining = await store.structureFault
            XCTAssertNil(remaining, "Merge failed before reaching \(fault): \(error)")
        }
    }

    private func checkRecovery(_ fault: NotebookStore.StructureFault) async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let (store, doc, file, expected) = try await conflict(in: root)
        let page = doc.pages[0].id, unchanged = doc.pages[1].id.uuidString
        let previous = try await store.link(doc.id)
        let disk = try NotebookFilePackage.read(file)
        XCTAssertEqual(disk.manifest.document, doc)
        let entry = try XCTUnwrap(disk.manifest.entries.first { $0.key == unchanged })
        let clock = try XCTUnwrap(disk.manifest.pageInkClocks?[unchanged])
        let pageURL = file.appendingPathComponent("Objects/" + entry.sha256)
        let clockURL = file.appendingPathComponent("Objects/" + clock.sha256)
        let pageInode = try inode(pageURL), clockInode = try inode(clockURL)

        try await interrupt(store, doc.id, at: fault)
        let cold = try NotebookStore(root: store.root)
        let pendingValue = try await cold.loadPending(for: doc.id)
        let pending = try XCTUnwrap(pendingValue)
        let committed = try await cold.snapshot(doc.id)
        let state = try await cold.mergeState(for: doc.id)
        XCTAssertEqual(committed.pages[0].strokes.count, expected.count)
        XCTAssertEqual(Set(committed.pages[0].strokes.map(\.id)), Set(expected.map(\.id)))
        XCTAssertEqual(pending.changed, [page])
        XCTAssertEqual(pending.targetRevision, committed.revision)
        XCTAssertEqual(pending.baseDigest, disk.digest)
        XCTAssertNotEqual(pending.targetDigest, disk.digest)
        let binding = try await cold.link(doc.id)
        XCTAssertEqual(binding?.digest, fault == .afterBindBeforeClear ? pending.targetDigest : previous?.digest)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file),
                       fault == .afterCommitBeforePublish ? disk.digest : pending.targetDigest)
        let manifestURL = file.appendingPathComponent("Manifest.ng")
        let manifestInode = try inode(manifestURL)

        let opened = try await cold.openWorkingFile(file, external: true) { _ in [] }
        XCTAssertEqual(opened, doc)
        try await cold.saveWorkingFile(doc.id)
        let after = try await cold.snapshot(doc.id)
        let stateAfter = try await cold.mergeState(for: doc.id)
        let remaining = try await cold.loadPending(for: doc.id)
        let bound = try await cold.link(doc.id)
        XCTAssertNil(remaining)
        XCTAssertEqual(after.pages, committed.pages)
        XCTAssertEqual(after.revision, committed.revision)
        XCTAssertEqual(stateAfter, state)
        XCTAssertEqual(bound?.digest, pending.targetDigest)
        XCTAssertEqual(bound?.revision, pending.targetRevision)
        let published = try NotebookFilePackage.read(file)
        try NotebookFilePackage.verifyObjects(published, in: file)
        XCTAssertEqual(published.digest, pending.targetDigest)
        XCTAssertEqual(published.manifest.revision, pending.targetRevision)
        XCTAssertEqual(published.manifest.pageStructure?.sha256, pending.structureHash)
        XCTAssertEqual(published.manifest.entries.first { $0.key == unchanged }?.sha256, entry.sha256)
        XCTAssertEqual(published.manifest.pageInkClocks?[unchanged], clock)
        XCTAssertEqual(try inode(pageURL), pageInode)
        XCTAssertEqual(try inode(clockURL), clockInode)
        if fault != .afterCommitBeforePublish {
            XCTAssertEqual(try inode(manifestURL), manifestInode, "Already published target was rewritten")
        }
        let clocks = try await cold.decodeClock(bound?.inkClock, note: doc)
        XCTAssertEqual(Set(clocks.strokes[page, default: [:]].keys), Set(expected.map(\.id)))
        let fresh = try NotebookStore(root: root.appendingPathComponent("Fresh"))
        _ = try await fresh.openWorkingFile(file, external: true) { _ in [] }
        let fromDisk = try await fresh.snapshot(doc.id)
        XCTAssertEqual(fromDisk.pages, committed.pages)
    }

    func testInkCommitBeforePublishRecoversExactTarget() async throws {
        try await checkRecovery(.afterCommitBeforePublish)
    }

    func testInkPublishBeforeBindReusesManifest() async throws {
        try await checkRecovery(.afterPublishBeforeBind)
    }

    func testInkBindBeforeClearAcknowledgesExistingTarget() async throws {
        try await checkRecovery(.afterBindBeforeClear)
    }

    func testRecoveringPendingWhileReceivingThirdVersionMergesBoth() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let peer = root.appendingPathComponent("Three/com~apple~CloudDocs/Ink.notegoose")
        let (store, doc, file, expected) = try await conflict(in: root, third: peer)
        let third = try NotebookStore(root: root.appendingPathComponent("C"))
        _ = try await third.openWorkingFile(peer, external: true) { _ in [] }
        let otherPage = doc.pages[1].id
        try await third.append(mark(160), to: otherPage)
        try await third.saveWorkingFile(doc.id)
        let peerStrokes = try await third.strokes(on: otherPage)
        let peerDigest = try NotebookFilePackage.verifiedDigest(peer)

        try await interrupt(store, doc.id, at: .afterCommitBeforePublish)
        let cold = try NotebookStore(root: store.root)
        let changed = try await cold.mergeCloudVersion(peer, into: doc.id)
        XCTAssertEqual(changed, Set(doc.pages.map(\.id)))
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(peer), peerDigest)
        let pending = try await cold.loadPending(for: doc.id)
        XCTAssertNil(pending)
        let merged = try await cold.snapshot(doc.id)
        XCTAssertEqual(Set(merged.pages[0].strokes.map(\.id)), Set(expected.map(\.id)))
        XCTAssertEqual(merged.pages[1].strokes, peerStrokes)
        let fresh = try NotebookStore(root: root.appendingPathComponent("Fresh"))
        _ = try await fresh.openWorkingFile(file, external: true) { _ in [] }
        let restored = try await fresh.snapshot(doc.id)
        XCTAssertEqual(restored.pages, merged.pages)
    }

    private func checkRejectedRetry(_ store: NotebookStore, file: URL, pending: PendingTarget) async throws {
        let digest = try NotebookFilePackage.verifiedDigest(file)
        let binding = try await store.link(pending.document)
        do {
            try await store.saveWorkingFile(pending.document)
            XCTFail("An unverified publication must not be acknowledged")
        } catch is NoteError {}
        let remaining = try await store.loadPending(for: pending.document)
        let unchanged = try await store.link(pending.document)
        XCTAssertEqual(remaining, pending)
        XCTAssertEqual(unchanged?.digest, binding?.digest)
        XCTAssertEqual(unchanged?.revision, binding?.revision)
        XCTAssertEqual(unchanged?.inkClock, binding?.inkClock)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), digest)
    }

    func testAlreadyPublishedTargetRejectsSameLengthClockCorruptionUntilRepaired() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let (store, doc, file, _) = try await conflict(in: root)
        try await interrupt(store, doc.id, at: .afterPublishBeforeBind)
        let cold = try NotebookStore(root: store.root)
        let value = try await cold.loadPending(for: doc.id)
        let pending = try XCTUnwrap(value)
        let disk = try NotebookFilePackage.read(file)
        XCTAssertEqual(disk.digest, pending.targetDigest)
        let ref = try XCTUnwrap(disk.manifest.pageInkClocks?[doc.pages[0].id.uuidString])
        let object = file.appendingPathComponent("Objects/" + ref.sha256)
        let original = try Data(contentsOf: object)
        var damaged = original
        damaged[0] ^= 1
        try damaged.write(to: object, options: .atomic)
        try await checkRejectedRetry(cold, file: file, pending: pending)

        try original.write(to: object, options: .atomic)
        try await cold.saveWorkingFile(doc.id)
        let remaining = try await cold.loadPending(for: doc.id)
        let bound = try await cold.link(doc.id)
        XCTAssertNil(remaining)
        XCTAssertEqual(bound?.digest, pending.targetDigest)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), pending.targetDigest)
    }

    func testSelfConsistentStageWithWrongDigestCannotReplaceBase() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let (store, doc, file, _) = try await conflict(in: root)
        try await interrupt(store, doc.id, at: .afterCommitBeforePublish)
        let cold = try NotebookStore(root: store.root)
        let value = try await cold.loadPending(for: doc.id)
        let pending = try XCTUnwrap(value)
        let generation = try XCTUnwrap(pending.stage)
        let stage = store.root.appendingPathComponent("PendingPublications/" + generation.uuidString)
        let record = stage.appendingPathComponent("Manifest.ng")
        let original = try Data(contentsOf: record)
        var manifest = try NotebookFilePackage.read(stage).manifest
        manifest.fileWriter = UUID()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let bytes = try encoder.encode(manifest)
        let digest = Data(SHA256.hash(data: bytes))
        try (digest + bytes).write(to: record, options: .atomic)
        XCTAssertEqual(try NotebookFilePackage.read(stage).digest, digest)
        XCTAssertNotEqual(digest, pending.targetDigest)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), pending.baseDigest)
        try await checkRejectedRetry(cold, file: file, pending: pending)

        try original.write(to: record, options: .atomic)
        try await cold.saveWorkingFile(doc.id)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), pending.targetDigest)
        XCTAssertFalse(fm.fileExists(atPath: stage.path))
    }

    func testRemoteReplacementDuringSparsePendingReusesBoundClock() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let (store, doc, file, _) = try await conflict(in: root)
        try await store.saveWorkingFile(doc.id)
        let peerFile = root.appendingPathComponent("Delayed/com~apple~CloudDocs/" + file.lastPathComponent)
        try fm.createDirectory(at: peerFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: file, to: peerFile)
        let peer = try NotebookStore(root: root.appendingPathComponent("Peer"))
        _ = try await peer.openWorkingFile(peerFile, external: true) { _ in [] }
        let localMark = try mark(160), other = try mark(210)
        try await store.append(localMark, to: doc.pages[0].id)
        await store.setStructureFault(.afterCommitBeforePublish)
        do { try await store.saveWorkingFile(doc.id); XCTFail("Expected interruption") } catch is NoteError {}
        let target = try await store.loadPending(for: doc.id)
        let generation = try XCTUnwrap(target?.stage)
        let stage = store.root.appendingPathComponent("PendingPublications/" + generation.uuidString)
        let clock = try XCTUnwrap(NotebookFilePackage.read(stage).manifest.pageInkClocks?[doc.pages[1].id.uuidString])
        XCTAssertFalse(fm.fileExists(atPath: stage.appendingPathComponent("Objects/" + clock.sha256).path))
        try await peer.append(other, to: doc.pages[1].id)
        try await peer.saveWorkingFile(doc.id)
        try fm.removeItem(at: file)
        try fm.copyItem(at: peerFile, to: file)
        let cold = try NotebookStore(root: store.root)
        try await cold.saveWorkingFile(doc.id)
        let merged = try await cold.snapshot(doc.id)
        XCTAssertEqual(merged.pages[0].strokes.last, localMark)
        XCTAssertEqual(merged.pages[1].strokes.last, other)
        let remaining = try await cold.loadPending(for: doc.id)
        XCTAssertNil(remaining)
        XCTAssertFalse(fm.fileExists(atPath: stage.path))
        let fresh = try NotebookStore(root: root.appendingPathComponent("Fresh"))
        _ = try await fresh.openWorkingFile(file, external: true) { _ in [] }
        let published = try await fresh.snapshot(doc.id)
        XCTAssertEqual(published.pages, merged.pages)
    }

    func testSaveAfterNewLocalInkDuringRecoveryPublishesBothGenerations() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let (store, doc, file, expected) = try await conflict(in: root)
        try await interrupt(store, doc.id, at: .afterCommitBeforePublish)
        let cold = try NotebookStore(root: store.root)
        let pendingValue = try await cold.loadPending(for: doc.id)
        let pending = try XCTUnwrap(pendingValue)
        let late = try mark(130)
        try await cold.append(late, to: doc.pages[0].id)
        let local = try await cold.snapshot(doc.id)
        XCTAssertGreaterThan(local.revision, pending.targetRevision)
        try await cold.saveWorkingFile(doc.id)
        let remaining = try await cold.loadPending(for: doc.id)
        let binding = try await cold.link(doc.id)
        let published = try NotebookFilePackage.read(file)
        XCTAssertNil(remaining)
        XCTAssertNotEqual(published.digest, pending.targetDigest)
        XCTAssertEqual(binding?.digest, published.digest)
        XCTAssertEqual(binding?.revision, local.revision)
        XCTAssertEqual(published.manifest.revision, local.revision)
        let fresh = try NotebookStore(root: root.appendingPathComponent("Fresh"))
        _ = try await fresh.openWorkingFile(file, external: true) { _ in [] }
        let restored = try await fresh.snapshot(doc.id)
        XCTAssertEqual(restored.pages, local.pages)
        XCTAssertEqual(Set(restored.pages[0].strokes.map(\.id)), Set((expected + [late]).map(\.id)))
    }

    func testExhaustedHybridClockBlocksWithoutWrappingOrPublishing() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let (store, doc, file, expected) = try await conflict(in: root)
        let old = try NotebookFilePackage.read(file)
        let data = try await store.bindingClock(for: old.manifest, in: file)
        var clocks = try await store.decodeClock(data, note: doc)
        let page = doc.pages[0].id
        clocks.strokes[page]?[expected[0].id]?.time = .max
        let archive = try await store.encodeClock(clocks.strokes, objects: clocks.objects)
        let exhausted = try NotebookFilePackage.update(old, at: file, pages: [], revision: old.manifest.revision,
            cues: nil, writer: UUID(), position: nil, pageInkClocks: archive.pages)
        let fresh = try NotebookStore(root: root.appendingPathComponent("Fresh"))
        _ = try await fresh.openWorkingFile(file, external: true) { _ in [] }
        let extra = try mark(230)
        try await fresh.append(extra, to: page)
        do { try await fresh.saveWorkingFile(doc.id); XCTFail("Clock should not wrap") } catch is SyncBlockedError {}
        let local = try await fresh.strokes(on: page)
        let pending = try await fresh.loadPending(for: doc.id)
        XCTAssertEqual(local.last, extra)
        XCTAssertNil(pending)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), exhausted.digest)
    }

    func testDeferredCommitFailureLeavesOriginalPackageAndLinkIntact() async throws {
        let root = try NativePackage.directory()
        defer { try? fm.removeItem(at: root) }
        let (store, doc, file, _) = try await conflict(in: root)
        let before = try await store.snapshot(doc.id)
        let state = try await store.mergeState(for: doc.id)
        let binding = try await store.link(doc.id)
        let digest = try NotebookFilePackage.verifiedDigest(file)
        // Fail COMMIT itself, after the transaction body has returned.
        let db = try Database(store.root.appendingPathComponent("notes.sqlite"))
        try db.run("CREATE TABLE fail_ink(owner TEXT REFERENCES docs(id) DEFERRABLE INITIALLY DEFERRED)")
        try db.run("CREATE TRIGGER fail_commit AFTER UPDATE OF revision ON docs BEGIN INSERT INTO fail_ink VALUES('missing'); END")
        do {
            _ = try await store.refreshExternalInk(doc.id)
            XCTFail("Expected deferred constraint violation")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("FOREIGN KEY"), error.localizedDescription)
        }
        let after = try await store.snapshot(doc.id)
        let current = try await store.link(doc.id)
        let pending = try await store.loadPending(for: doc.id)
        let currentState = try await store.mergeState(for: doc.id)
        XCTAssertEqual(after.revision, before.revision)
        XCTAssertEqual(after.pages, before.pages)
        XCTAssertEqual(currentState, state)
        XCTAssertNil(pending)
        XCTAssertEqual(current?.digest, binding?.digest)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), digest)
        try db.run("DROP TRIGGER fail_commit")
        let received = try await store.refreshExternalInk(doc.id)
        XCTAssertEqual(received, [doc.pages[0].id])
    }
}
