// SPDX-License-Identifier: MPL-2.0
import Combine
import Foundation
import OSLog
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
    private let retryPublication: Publish
    private var explicitRetries = Set<UUID>()
    private let retryDelay: Duration
    private var running = [UUID: Task<Void, Never>]()
    private var retry = [UUID: Task<Void, Never>]()
    private var dirty = Set<UUID>()
    public let events = PassthroughSubject<Event, Never>()
    @Published public private(set) var pending = Set<UUID>()
    @Published public private(set) var blockedReasons: [UUID: String] = [:]
    private var scan: Task<Void, Never>?
    private var changedDuringScan = Set<UUID>()
    private static let log = Logger(subsystem: "io.github.jiaqi-cai.NoteGoose", category: "Publication")

    public func updateBlock(_ id: UUID, reason: String?) {
        if scan != nil { changedDuringScan.insert(id) }
        if blockedReasons[id] != reason { blockedReasons[id] = reason }
    }

    convenience init(store: NotebookStore) {
        self.init(retryPublication: { id in try await store.publishAndCheck(id, retryBlocked: true) },
                  publish: { id in try await store.publishAndCheck(id) })
    }

    /// Pending file updates outlive their journal rows. Inspect only local
    /// checkpoints here, including documents with no open editor.
    public func resumeUnpublished(in store: NotebookStore) {
        guard scan == nil else { return }
        scan = Task { [weak self] in
            while !Task.isCancelled && self != nil {
                do {
                    let checkpoints = try await store.publicationCheckpoints()
                    guard let self else { return }
                    // A publication or a newer read may have finished while
                    // the startup snapshot was being loaded on the other actor.
                    var reasons = checkpoints.blocked
                    for id in self.changedDuringScan { reasons[id] = self.blockedReasons[id] }
                    self.scan = nil
                    self.blockedReasons = reasons
                    for id in checkpoints.unpublished where !self.changedDuringScan.contains(id) {
                        self.request(id)
                    }
                    self.changedDuringScan.removeAll()
                    return
                } catch is CancellationError { return }
                catch {
                    Self.log.error("Publication scan failed, retrying. Code=\((error as NSError).code)")
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                }
            }
        }
    }

    init(retryDelay: Duration = .seconds(15), retryPublication: Publish? = nil, publish: @escaping Publish) {
        self.retryPublication = retryPublication ?? publish
        self.publish = publish
        self.retryDelay = retryDelay
    }

    /// Stronger than waking an ordinary retry on foreground/background.
    public func retryBlocked(_ id: UUID) {
        explicitRetries.insert(id)
        request(id, immediately: true)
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
                    let attempt = explicitRetries.remove(id) != nil ? retryPublication : publish
                    let receipt = try await attempt(id)
                    if !receipt.pages.isEmpty || receipt.structureChanged {
                        events.send(.received(document: id, pages: receipt.pages,
                                              structureChanged: receipt.structureChanged))
                    }
                    if dirty.contains(id) { continue }
                    if receipt.unpublished { scheduleRetry(id); return }
                    pending.remove(id)
                    updateBlock(id, reason: nil)
                    events.send(.finished(document: id))
                } catch let error as SyncBlockedError {
                    if dirty.contains(id) { continue }
                    pending.remove(id)
                    updateBlock(id, reason: error.reason)
                    events.send(.blocked(document: id))
                } catch {
                    Self.log.error("File update failed, retrying. Code=\((error as NSError).code)")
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
