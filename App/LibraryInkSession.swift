// SPDX-License-Identifier: MPL-2.0
import Combine
import DocumentCore
import Foundation
import InkSaving
import Persistence

/// Each open library has one journal reader and one publisher, even when
/// multiple scenes have independent NotebookStore connections to the library.
@MainActor
final class LibraryInkSession {
    private static let sessions = NSMapTable<NSURL, LibraryInkSession>.strongToWeakObjects()
    static func session(for store: NotebookStore) -> LibraryInkSession {
        let key = store.root as NSURL
        if let current = sessions.object(forKey: key) { return current }
        let session = LibraryInkSession(store: store)
        sessions.setObject(session, forKey: key)
        return session
    }

    let queue: InkSaveQueue
    private let root: URL
    private var subscriptions = Set<AnyCancellable>()

    private init(store: NotebookStore) {
        root = store.root
        queue = InkSaveQueue(store: store)
        queue.files.resumeUnpublished(in: store)
        queue.committed.sink { [weak self] change in
            self?.didCommit(change)
        }.store(in: &subscriptions)
        queue.files.events.sink { [weak self] event in
            if case let .received(document, pages, structureChanged) = event {
                if structureChanged { self?.notify(document, page: nil, geometry: true) }
                for page in pages { self?.notify(document, page: page, geometry: false) }
            }
        }.store(in: &subscriptions)
    }

    private func didCommit(_ change: InkSaveQueue.Change) {
        var documents = [UUID: Set<UUID>]()
        var changedStructure = Set<UUID>()
        for (item, result) in zip(change.items, change.results) {
            switch result {
            case let .saved(document, page, recovered, _):
                documents[document, default: []].insert(page)
                if recovered { changedStructure.insert(document) }
                if document != item.document { changedStructure.insert(item.document) }
            case .alreadySaved(let document):
                changedStructure.insert(document)
            case .isolated, .trashed:
                documents[item.document, default: []].insert(item.page.id)
            }
        }
        for doc in changedStructure { notify(doc, page: nil, geometry: true) }
        for (doc, pages) in documents {
            for page in pages { notify(doc, page: page, geometry: false) }
        }
    }

    private func notify(_ document: UUID, page: UUID?, geometry: Bool) {
        LibraryModel.windowEdits.send(.init(source: ObjectIdentifier(self), library: root,
                                           document: document, page: page, geometry: geometry))
    }
}

extension LibraryModel {
    func attachInkSession(_ next: NotebookStore?) {
        inkSubscriptions.removeAll()
        inkSession = next.map(LibraryInkSession.session(for:))
        unsaved = 0
        inkStorageFull = false
        pendingFiles.removeAll()
        syncBlocked.removeAll()
        guard let queue = inkSession?.queue else { return }
        queue.$unsaved.removeDuplicates().sink { [weak self] count in
            self?.unsaved = count
            if count == 0 { self?.schedulePeerRefresh() }
        }.store(in: &inkSubscriptions)
        queue.$storageFull.removeDuplicates().sink { [weak self] full in
            self?.inkStorageFull = full
        }.store(in: &inkSubscriptions)
        queue.files.$pending.removeDuplicates().sink { [weak self] documents in
            self?.pendingFiles = documents
        }.store(in: &inkSubscriptions)
        queue.files.events.sink { [weak self] event in
            switch event {
            case .blocked(let document): self?.syncBlocked.insert(document)
            case .finished(let document): self?.syncBlocked.remove(document)
            case .received: break
            }
        }.store(in: &inkSubscriptions)
        queue.committed.sink { [weak self] change in
            guard let self, let id = self.active?.id else { return }
            for case let .saved(document, _, _, true) in change.results where document == id {
                self.audioPlayback.stop()
                break
            }
        }.store(in: &inkSubscriptions)
    }

    func queuedInk(on page: UUID) -> [Stroke] { inkSession?.queue.queuedInk(on: page) ?? [] }

    func addStroke(_ page: NotePage, _ stroke: Stroke, in document: UUID) {
        guard permissions.editable, let queue = inkSession?.queue else { return }
        queue.enqueue(PendingInk(page: page, stroke: stroke, document: document,
                                 stamp: audioCapture.stamp ?? audioPlayback.stamp))
        readerViewport?.presentPending(stroke, on: page.id)
    }

    func flush() async { await inkSession?.queue.flush() }

    func publishFile(_ id: UUID, in store: NotebookStore) {
        guard self.store === store else { return }
        inkSession?.queue.files.request(id)
    }

    func updateSyncStatus(_ id: UUID, blocked: String?, unpublished: Bool) {
        if blocked != nil {
            if !syncBlocked.contains(id) { syncBlocked.insert(id) }
        } else {
            if syncBlocked.contains(id) { syncBlocked.remove(id) }
            if unpublished && !pendingFiles.contains(id) { inkSession?.queue.files.request(id) }
        }
    }

    func retryWorkingFile(_ id: UUID) async {
        inkSession?.queue.files.request(id, immediately: true)
    }
}
