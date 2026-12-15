// SPDX-License-Identifier: MPL-2.0
import Combine
import DocumentCore
import Persistence
import UIKit

/// A .notegoose document is a file package. File coordination also delivers
/// changes to its contents (including a replaced manifest) to this presenter.
/// Never read or save synchronously while the provider is coordinating a write.
private final class ExternalInkPresenter: NSObject, NSFilePresenter {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()
    private let notify: @MainActor @Sendable (Bool) -> Void

    init(url:URL, notify:@escaping @MainActor @Sendable (Bool) -> Void) {
        presentedItemURL = url
        self.notify = notify
        super.init()
        presentedItemOperationQueue.maxConcurrentOperationCount = 1
    }
    func presentedItemDidChange() {
        Task { @MainActor [notify] in notify(false) }
    }
    func presentedItemDidGain(_ version:NSFileVersion) { presentedItemDidChange() }
    func presentedSubitemDidChange(at url:URL) { presentedItemDidChange() }
    func presentedSubitemDidAppear(at url:URL) { presentedItemDidChange() }
    func presentedItemDidMove(to newURL:URL) {
        // Resolve the saved bookmark again instead of trusting an arbitrary URL.
        Task { @MainActor [notify] in notify(true) }
    }
}

/// Provider reads can suspend indefinitely. They must not occupy the
/// window's local refresh loop or delay the preview of a committed stroke.
@MainActor
final class InkFileMonitor {
    private weak var library: LibraryModel?
    private let store: NotebookStore
    private let document: UUID
    private var observation: AnyCancellable?
    private var setup: Task<Void, Never>?
    private var polling: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    private var requested = false

    init(library: LibraryModel, store: NotebookStore, document: UUID) {
        self.library = library
        self.store = store
        self.document = document
    }

    private var active: Bool {
        library?.store === store && library?.active?.id == document &&
            library?.presentingScene?.activationState == .foregroundActive
    }

    func start() {
        setup = Task { [weak self, store, document] in
            guard let url = try? await store.observedWorkingFile(for: document),
                  !Task.isCancelled, let self, active else { return }
            let access = url.startAccessingSecurityScopedResource()
            let presenter = ExternalInkPresenter(url: url) { [weak self] moved in
                guard let self, active else { return }
                if moved { library?.observeExternalInk() }
                else { request() }
            }
            NSFileCoordinator.addFilePresenter(presenter)
            observation = AnyCancellable {
                NSFileCoordinator.removeFilePresenter(presenter)
                if access { url.stopAccessingSecurityScopedResource() }
            }
            request()
            // The manifest can arrive before its objects with no second event.
            if url.pathComponents.contains("com~apple~CloudDocs") {
                polling = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(3)) } catch { return }
                        guard let self, active else { return }
                        if library?.syncBlocked.contains(document) != true { request() }
                    }
                }
            }
        }
    }

    func stop() {
        setup?.cancel()
        polling?.cancel()
        reading?.cancel()
        observation = nil
        library = nil
    }

    private func request() {
        requested = true
        guard reading == nil else { return }
        reading = Task { [weak self] in
            guard let self else { return }
            defer { reading = nil }
            while requested && active && !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                guard active, !Task.isCancelled else { return }
                guard library?.canRefreshPeer == true else { continue }
                requested = false
                await receive()
            }
        }
    }

    private func receive() async {
        let before = library?.active?.pages
        do {
            let pages = try await store.refreshExternalInkInBackground(document)
            let after = try await store.notebook(document).pages
            guard active else { return }
            for page in pages { notify(page: page, geometry: false) }
            if before != after { notify(page: nil, geometry: true) }
            if library?.syncBlocked.contains(document) == true {
                let unpublished = try await store.hasUnpublishedEdits(document)
                let blocked = try await store.syncBlockedReason(for: document)
                guard active else { return }
                library?.updateSyncStatus(document, blocked: blocked, unpublished: unpublished)
            }
        } catch let error as SyncBlockedError {
            if active { library?.updateSyncStatus(document, blocked: error.reason, unpublished: true) }
        } catch {
            // An incomplete transfer is retried on the next event or poll.
        }
    }

    private func notify(page: UUID?, geometry: Bool) {
        LibraryModel.windowEdits.send(.init(source: ObjectIdentifier(self), library: store.root,
                                           document: document, page: page, geometry: geometry))
    }
}
