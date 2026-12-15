// SPDX-License-Identifier: MPL-2.0
import AudioEngine
import DocumentCore
import InkEngine
import NativeDocumentIO
import NativeDocumentReader
@testable import Persistence
import XCTest

final class PageStructureLegacyTests: XCTestCase {
    private func mark(_ x: Double) throws -> Stroke {
        try NativePenModel().stroke([Sample(Point(x, 30), 0), Sample(Point(x + 20, 45), 0.12)], brush: Brush())
    }

    // Use genuine per-page clocks for the existing ink. Publish a separate
    // legacy package without any v16 archive, even among its unused objects.
    private func legacyFile(in root: URL) async throws -> (NotebookStore, DocumentSnapshot, URL) {
        let seed = try NotebookStore(root: root.appendingPathComponent("Seed"))
        let source = try NotebookStore.blankWorkingFile(in: root.appendingPathComponent("Source/com~apple~CloudDocs"))
        let book = try await seed.openWorkingFile(source, external: true) { _ in [] }
        try await seed.append(mark(20), to: book.pages[0].id)
        try await seed.saveWorkingFile(book.id)
        let initial = try await seed.snapshot(book.id)
        let sourceState = try NotebookFilePackage.read(source)
        let clocks = try XCTUnwrap(NotebookFilePackage.readClocks(sourceState.manifest, in: source))
        let file = root.appendingPathComponent("Local/com~apple~CloudDocs/" + source.lastPathComponent)
        let old = try NotebookFilePackage.write(initial, at: file, replacing: nil, writer: UUID(), position: nil,
                                                pdf: { _ in root }, image: { _ in root }, audio: { _ in root },
                                                pageInkClocks: clocks)
        XCTAssertEqual(old.manifest.version, 15)
        XCTAssertNil(old.manifest.pageStructure)
        let store = try NotebookStore(root: root.appendingPathComponent("Library"))
        let opened = try await store.openWorkingFile(file, external: true) { _ in [] }
        XCTAssertEqual(opened, book)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), old.digest)
        return (store, initial, file)
    }

    func testLocalPageInsertionUpgradesBoundV15WithInkAndHistory() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, initial, file) = try await legacyFile(in: root)
        let doc = initial.document, first = doc.pages[0].id
        let updated = try await store.edit(doc, .insert(relativeTo: first, side: .after, template: .grid)).notebook
        let added = try mark(80)
        try await store.append(added, to: updated.pages[1].id)
        let before = try await store.mergeState(for: doc.id)
        try await store.saveWorkingFile(doc.id)

        let upgraded = try NotebookFilePackage.read(file)
        XCTAssertEqual(upgraded.manifest.version, 16)
        XCTAssertEqual(upgraded.manifest.document, updated)
        try NotebookFilePackage.verifyObjects(upgraded, in: file)
        let data = try XCTUnwrap(NotebookFilePackage.readPageStructure(upgraded.manifest, in: file))
        let archive = try PropertyListDecoder().decode(PageStructureArchive.self, from: data)
        XCTAssertEqual(archive.state, before)
        XCTAssertEqual(archive.revision, upgraded.manifest.revision)
        let clocks = try XCTUnwrap(NotebookFilePackage.readClocks(upgraded.manifest, in: file))
        XCTAssertEqual(Set(clocks.keys), Set(updated.pages.map { $0.id.uuidString }))
        let fresh = try NotebookStore(root: root.appendingPathComponent("Fresh"))
        _ = try await fresh.openWorkingFile(file, external: true) { _ in [] }
        let imported = try await fresh.snapshot(doc.id)
        XCTAssertEqual(imported.pages[0], initial.pages[0])
        XCTAssertEqual(imported.pages[1].strokes, [added])
        let importedState = try await fresh.mergeState(for: doc.id)
        XCTAssertEqual(importedState, before)
    }

    func testDivergentV15StructureBlocksUntilOriginalReturnsAcrossRestart() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, initial, file) = try await legacyFile(in: root)
        let doc = initial.document
        try await store.append(mark(100), to: doc.pages[0].id)
        let local = try await store.snapshot(doc.id)
        let localState = try await store.mergeState(for: doc.id)
        let original = try NotebookFilePackage.read(file)
        let index = file.appendingPathComponent("Manifest.ng")
        let originalIndex = try Data(contentsOf: index)
        let clocks = try XCTUnwrap(NotebookFilePackage.readClocks(original.manifest, in: file))

        // An older writer adds a page at the same numerical revision as our ink.
        let extra = NotePage(mapping: doc.pages[0].mapping, sourceIndex: nil)
        let remote = Notebook(id: doc.id, title: doc.title, sourceHash: nil, pages: doc.pages + [extra])
        let branch = DocumentSnapshot(document: remote, revision: local.revision,
                                      pages: initial.pages + [CommittedPage(page: extra, strokes: [])])
        let other = try NotebookFilePackage.write(branch, at: file, replacing: original, writer: UUID(),
                                                  position: nil, pdf: { _ in root }, image: { _ in root },
                                                  audio: { _ in root }, pageInkClocks: clocks)
        XCTAssertEqual(other.manifest.version, 15)
        let reason: String
        do {
            try await store.saveWorkingFile(doc.id)
            return XCTFail("Cannot infer a page insertion or deletion without shared structure history")
        } catch let blocked as SyncBlockedError {
            reason = blocked.localizedDescription
            XCTAssertFalse(reason.isEmpty)
            // Mirror LibraryModel's response to a permanent publication error.
            try await store.markSyncBlocked(doc.id, reason: reason)
        }
        let cold = try NotebookStore(root: root.appendingPathComponent("Library"))
        let blockedReason = try await cold.syncBlockedReason(for: doc.id)
        let binding = try await cold.link(doc.id)
        let saved = try await cold.snapshot(doc.id)
        let savedState = try await cold.mergeState(for: doc.id)
        let pending = try await cold.loadPending(for: doc.id)
        XCTAssertEqual(blockedReason, reason)
        XCTAssertEqual(binding?.digest, original.digest)
        XCTAssertEqual(saved.revision, local.revision)
        XCTAssertEqual(saved.pages, local.pages)
        XCTAssertEqual(savedState, localState)
        XCTAssertNil(pending)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), other.digest)
        try NotebookFilePackage.verifyObjects(other, in: file)

        // A provider can restore the previous manifest, whose objects still exist.
        try originalIndex.write(to: index, options: .atomic)
        try await cold.saveWorkingFile(doc.id)
        let unblocked = try await cold.syncBlockedReason(for: doc.id)
        let unpublished = try await cold.hasUnpublishedEdits(doc.id)
        XCTAssertNil(unblocked)
        XCTAssertFalse(unpublished)
        XCTAssertEqual(try NotebookFilePackage.read(file).manifest.version, 16)
        let fresh = try NotebookStore(root: root.appendingPathComponent("Fresh"))
        _ = try await fresh.openWorkingFile(file, external: true) { _ in [] }
        let retried = try await fresh.snapshot(doc.id)
        XCTAssertEqual(retried.pages, local.pages)
    }

    func testChangedV15WriterWithIdenticalPageListCannotReplaceHistory() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, initial, file) = try await legacyFile(in: root)
        let id = initial.document.id, page = initial.document.pages[0].id
        let old = try NotebookFilePackage.read(file)
        try await store.append(mark(140), to: page)
        let before = try await store.snapshot(id)
        let fork = try NotebookFilePackage.update(old, at: file, pages: [], revision: old.manifest.revision,
                                                   cues: nil, writer: UUID(), position: nil)
        XCTAssertEqual(fork.manifest.document, old.manifest.document)
        XCTAssertNotEqual(fork.digest, old.digest)
        do { try await store.saveWorkingFile(id); XCTFail("Unexpected v15 merge") } catch is SyncBlockedError {}
        let binding = try await store.link(id)
        let local = try await store.snapshot(id)
        XCTAssertEqual(binding?.digest, old.digest)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), fork.digest)
        XCTAssertEqual(local.pages, before.pages)
    }

    func testDeleteAfterReceivingInkSurvivesReplayOfObservedPublication() async throws {
        let root = try NativePackage.directory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let a = try NotebookStore(root: root.appendingPathComponent("A"))
        let b = try NotebookStore(root: root.appendingPathComponent("B"))
        let original = try await a.createBlank(title: "Replay")
        let first = original.pages[0].id
        let book = try await a.edit(original, .insert(relativeTo: first, side: .after, template: .blank)).notebook
        let second = book.pages[1].id
        let folder = root.appendingPathComponent("com~apple~CloudDocs")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = try await a.createWorkingFile(book.id, in: folder, external: true)
        _ = try await b.openWorkingFile(file, external: true) { _ in [] }
        let stroke = try mark(55)
        try await b.append(stroke, to: second)
        try await b.saveWorkingFile(book.id)
        let stale = root.appendingPathComponent("BeforeDelete.notegoose")
        try fm.copyItem(at: file, to: stale)

        // B changed only ink. Its edit becomes part of A's causal history
        // before the user deliberately deletes that page.
        let received = try await a.refreshExternalInk(book.id)
        XCTAssertEqual(received, [second])
        let observed = try await a.strokes(on: second)
        XCTAssertEqual(observed, [stroke])
        _ = try await a.edit(book, .deletePages([second]))
        try await a.saveWorkingFile(book.id)
        XCTAssertEqual(try NotebookFilePackage.read(file).manifest.document.pages.map(\.id), [first])

        try fm.removeItem(at: file)
        try fm.copyItem(at: stale, to: file)
        let cold = try NotebookStore(root: root.appendingPathComponent("A"))
        _ = try await cold.refreshExternalInk(book.id)
        let after = try await cold.snapshot(book.id)
        XCTAssertEqual(after.pages.map(\.page.id), [first])
        let state = try await cold.mergeState(for: book.id)
        XCTAssertEqual(state.pages[second.uuidString]?.isLive, false)
        XCTAssertEqual(state.tombstones[second.uuidString]?.recovery.strokes, [stroke])
        let published = try NotebookFilePackage.read(file)
        XCTAssertEqual(published.manifest.document.pages.map(\.id), [first])
        try NotebookFilePackage.verifyObjects(published, in: file)
        _ = try await b.refreshExternalInk(book.id)
        let onB = try await b.snapshot(book.id)
        XCTAssertEqual(onB.pages, after.pages)
        XCTAssertEqual(onB.pages.map(\.page.id), [first])
    }

    func testTimedInsertPublishesSingleWriterAudioAndRemainsMergeable() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("com~apple~CloudDocs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let a = try NotebookStore(root: root.appendingPathComponent("Local"))
        let doc = try await a.createBlank(title: "OneWriter")
        let page = doc.pages[0].id
        let sound = try audioFixture(root)
        _ = try await a.edit(doc, .attachAudio(page: page, clip: sound.clip), audio: sound)
        let file = try await a.createWorkingFile(doc.id, in: folder, external: true)
        let base = try NotebookFilePackage.read(file)
        let stamp = AudioStamp(clip: sound.clip.id, offsetMS: 73)
        _ = try await a.edit(doc, .insert(relativeTo: page, side: .after, template: .blank), time: stamp)
        let local = try await a.snapshot(doc.id)
        XCTAssertEqual(local.cues.count, 1)
        // A pause written by an earlier build must recover too.
        try await a.markSyncBlocked(doc.id, reason: "previous build")
        try await a.saveWorkingFile(doc.id)
        let saved = try NotebookFilePackage.read(file)
        XCTAssertNotEqual(saved.digest, base.digest)
        XCTAssertEqual(saved.manifest.cues, local.cues)
        XCTAssertNotNil(saved.manifest.pageInkClocks?[NotebookStore.audioClockPage.uuidString])
        try NotebookFilePackage.verifyObjects(saved, in: file)
        let block = try await a.syncBlockedReason(for: doc.id)
        XCTAssertNil(block)
        try await a.saveWorkingFile(doc.id)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), saved.digest)
        let b = try NotebookStore(root: root.appendingPathComponent("Fresh"))
        let reopened = try await b.openWorkingFile(file, external: true) { _ in [] }
        XCTAssertEqual(reopened.pages.count, 2)
        let received = try await b.snapshot(doc.id)
        XCTAssertEqual(received.cues, local.cues)
        XCTAssertEqual(received.audio, local.audio)
        XCTAssertEqual(received.pages, local.pages)
        try await b.append(mark(45), to: reopened.pages[1].id, time: stamp)
        try await b.saveWorkingFile(doc.id)
        _ = try await a.refreshExternalInk(doc.id)
        let updated = try await a.snapshot(doc.id)
        XCTAssertEqual(updated.cues.count, 2)
        XCTAssertEqual(updated.audio, local.audio)

        // A tag change takes the full writer. Its checkpoint must keep the
        // clip and cue history established by the two incremental writes.
        let key = NotebookStore.audioClockPage.uuidString
        let previous = try NotebookFilePackage.read(file)
        let clock = try XCTUnwrap(NotebookFilePackage.readClocks(previous.manifest, in: file)?[key])
        try await a.perform(.addTag(doc.id, "Playback"))
        try await a.saveWorkingFile(doc.id)
        let full = try NotebookFilePackage.read(file)
        XCTAssertEqual(full.manifest.tags, ["Playback"])
        let retained = try XCTUnwrap(NotebookFilePackage.readClocks(full.manifest, in: file)?[key])
        let decoder = PropertyListDecoder()
        XCTAssertEqual(try decoder.decode(PageClocks.self, from: retained).objects,
                       try decoder.decode(PageClocks.self, from: clock).objects)
    }

    func testPageStructureMergeBlocksAudioDifferenceWithoutLosingTimedInk() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try NotebookStore.blankWorkingFile(in: root.appendingPathComponent("com~apple~CloudDocs"))
        let local = try NotebookStore(root: root.appendingPathComponent("Local"))
        let doc = try await local.openWorkingFile(file, external: true) { _ in [] }
        let first = doc.pages[0].id
        let stroke = try NativePenModel().stroke([Sample(Point(20, 30), 0), Sample(Point(60, 45), 0.12)], brush: Brush())
        try await local.append(stroke, to: first)
        try await local.saveWorkingFile(doc.id)
        let peer = try NotebookStore(root: root.appendingPathComponent("Peer"))
        _ = try await peer.openWorkingFile(file, external: true) { _ in [] }
        let sound = try audioFixture(root)
        _ = try await local.edit(doc, .attachAudio(page: first, clip: sound.clip), audio: sound)
        let timed = try NativePenModel().stroke([Sample(Point(40, 30), 0), Sample(Point(90, 45), 0.12)], brush: Brush())
        try await local.append(timed, to: first, time: AudioStamp(clip: sound.clip.id, offsetMS: 73))
        let before = try await local.snapshot(doc.id)
        XCTAssertEqual(before.cues.count, 1)
        let remote = try await peer.edit(doc, .insert(relativeTo: first, side: .after, template: .blank)).notebook
        let remoteSound = try audioFixture(root)
        let added = remote.pages[1].id
        _ = try await peer.edit(remote, .attachAudio(page: added, clip: remoteSound.clip), audio: remoteSound)
        let remoteInk = try mark(117)
        try await peer.append(remoteInk, to: added, time: AudioStamp(clip: remoteSound.clip.id, offsetMS: 51))
        try await peer.saveWorkingFile(doc.id)
        let publication = try NotebookFilePackage.read(file)
        XCTAssertEqual(publication.manifest.document, remote)
        do {
            try await local.saveWorkingFile(doc.id)
            XCTFail("Structural reconciliation must protect the local recording")
        } catch is SyncBlockedError {}
        let cold = try NotebookStore(root: root.appendingPathComponent("Local"))
        let after = try await cold.snapshot(doc.id)
        let pending = try await cold.loadPending(for: doc.id)
        XCTAssertNil(pending)
        XCTAssertEqual(after.revision, before.revision)
        XCTAssertEqual(after.pages, before.pages)
        XCTAssertEqual(after.audio, before.audio)
        XCTAssertEqual(after.cues, before.cues)
        let hash = sound.clip.resource.hash
        XCTAssertEqual(try NotebookStore.hash(cold.audioURL(hash)), hash)
        let home = root.appendingPathComponent("Home")
        let preserved = try await cold.preserveConflict(doc.id, in: home, allowsPDF: { _ in true }) { _ in [] }
        let copy = try XCTUnwrap(preserved)
        let stored = try await cold.snapshot(copy.id)
        let recording = try XCTUnwrap(stored.audio.first)
        XCTAssertEqual(stored.audio.count, 1)
        XCTAssertEqual(recording.resource, remoteSound.clip.resource)
        XCTAssertNotEqual(recording.id, remoteSound.clip.id)
        let cue = try XCTUnwrap(stored.cues.first)
        XCTAssertEqual(stored.cues.count, 1)
        XCTAssertEqual(cue.time, AudioStamp(clip: recording.id, offsetMS: 51))
        let lastPage = try XCTUnwrap(stored.pages.last)
        XCTAssertEqual(cue.page, lastPage.page.id)
        XCTAssertEqual(cue.stroke, lastPage.strokes.first?.id)
        XCTAssertEqual(lastPage.strokes.first?.raw, remoteInk.raw)
        let written = try XCTUnwrap(LocalDocuments.workingPackages(in: home).first)
        try NotebookFilePackage.verifyObjects(NotebookFilePackage.read(written), in: written)
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), publication.digest)
        try NotebookFilePackage.verifyObjects(publication, in: file)
    }
}
