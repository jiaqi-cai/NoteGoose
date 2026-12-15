// SPDX-License-Identifier: MPL-2.0
import Combine
import Foundation
import Persistence

/// Coalesce requests per notebook. A request made during an upload always
/// leaves another pass pending, even if the first upload reports success.
@MainActor
public final class InkPublicationQueue {
    public enum Event: Sendable {
        case received(document: UUID, pages: Set<UUID>, structureChanged: Bool)
        case blocked(document: UUID)
        case finished(document: UUID)
    }

    typealias Receipt = NotebookStore.PublicationReceipt
    typealias Publish = @Sendable (UUID) async throws -> Receipt
    private let publish: Publish
    private let retryDelay: Duration
    private var running = [UUID: Task<Void, Never>]()
    private var retry = [UUID: Task<Void, Never>]()
    private var dirty = Set<UUID>()
    public let events = PassthroughSubject<Event, Never>()
    @Published public private(set) var pending = Set<UUID>()

    convenience init(store: NotebookStore) {
        self.init { id in try await store.publishAndCheck(id) }
    }

    /// Pending file updates outlive their journal rows. Inspect only local
    /// checkpoints here, including documents with no open editor.
    public func resumeUnpublished(in store: NotebookStore) {
        Task { [weak self] in
            guard let ids = try? await store.unpublishedWorkingDocuments() else { return }
            for id in ids { self?.request(id) }
        }
    }

    init(retryDelay: Duration = .seconds(15), publish: @escaping Publish) {
        self.publish = publish
        self.retryDelay = retryDelay
    }

    public func request(_ id: UUID, immediately: Bool = false) {
        if immediately { retry.removeValue(forKey: id)?.cancel() }
        if !pending.contains(id) { pending.insert(id) }
        if running[id] != nil { dirty.insert(id); return }
        guard retry[id] == nil else { return }
        running[id] = Task {
            defer { running[id] = nil }
            repeat {
                dirty.remove(id)
                do {
                    let receipt = try await publish(id)
                    if !receipt.pages.isEmpty || receipt.structureChanged {
                        events.send(.received(document: id, pages: receipt.pages,
                                              structureChanged: receipt.structureChanged))
                    }
                    if dirty.contains(id) { continue }
                    if receipt.unpublished { scheduleRetry(id); return }
                    pending.remove(id)
                    events.send(.finished(document: id))
                } catch is SyncBlockedError {
                    if dirty.contains(id) { continue }
                    pending.remove(id)
                    events.send(.blocked(document: id))
                } catch {
                    scheduleRetry(id)
                    return
                }
            } while dirty.contains(id)
        }
    }

    private func scheduleRetry(_ id: UUID) {
        retry[id] = Task { [weak self, retryDelay] in
            do { try await Task.sleep(for: retryDelay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.retry[id] = nil
            self.request(id)
        }
    }

    /// Only a lifecycle task holding a background execution grant should
    /// wait for in-flight publications. A normal editor flush never does.
    public func waitForCurrentAttempts() async {
        for task in Array(running.values) { await task.value }
    }
}
