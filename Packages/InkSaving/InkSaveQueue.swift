// SPDX-License-Identifier: MPL-2.0
import Combine
import DocumentCore
import Foundation
import Persistence

/// The UI owns only the pending preview. Journal I/O and notebook commits
/// run on separate actors, with independent retries. Neither awaits a file.
@MainActor
public final class InkSaveQueue {
    typealias Append = @Sendable ([PendingInk]) async throws -> Void
    typealias Commit = @Sendable ([PendingInk]) async throws -> [QueuedInkResult]
    typealias Pause = @Sendable (Duration) async throws -> Void

    public struct Change: Sendable {
        public let items: [PendingInk]
        public let results: [QueuedInkResult]
    }
    public let files: InkPublicationQueue
    public let committed = PassthroughSubject<Change, Never>()
    @Published public private(set) var unsaved = 0
    @Published public private(set) var storageFull = false

    private let journal: InkJournal
    private let append: Append
    private let commit: Commit
    private let pause: Pause
    private var pending = [PendingInk]()
    private var staging = [PendingInk]()
    private var writing: Task<Void, Never>?
    private var draining: Task<Void, Never>?
    private var writeRetry: Task<Void, Never>?
    private var commitRetry: Task<Void, Never>?
    private var trashRetry: Task<Void, Never>?
    private var writeDelay = 1
    private var commitDelay = 1
    private var cursor: Int64 = 0
    private var restoreSubscription: AnyCancellable?
    private var rescued = Set<UUID>()
    private var scanAgain = false
    private var rewind = false
    private static let batchSize = 32

    public convenience init(store: NotebookStore) {
        self.init(journal: InkJournal(root: store.root), files: InkPublicationQueue(store: store),
                  commit: { try await store.commitQueuedInk($0) })
        restoreSubscription = NotificationCenter.default.publisher(for: NotebookStore.didRestoreNotebook)
            .filter { ($0.object as? URL) == store.root }
            .sink { [weak self] _ in Task { @MainActor in await self?.replay() } }
    }

    init(journal: InkJournal, files: InkPublicationQueue, append: Append? = nil, commit: @escaping Commit,
         pause: @escaping Pause = { try await Task.sleep(for: $0) }) {
        self.files = files
        self.journal = journal
        self.append = append ?? { try await journal.append($0) }
        self.commit = commit
        self.pause = pause
    }

    public func queuedInk(on page: UUID) -> [Stroke] {
        pending.compactMap { $0.page.id == page ? $0.stroke : nil }
    }

    public func enqueue(_ item: PendingInk) {
        guard !pending.contains(where: { $0.stroke.id == item.stroke.id }) else { return }
        pending.append(item)
        staging.append(item)
        unsaved = pending.count
        startWriter()
    }

    /// Make one immediate attempt, including after foregrounding. Never wait
    /// for a backoff timer, a trashed notebook, or file provider I/O.
    public func flush() async {
        writeRetry?.cancel()
        writeRetry = nil
        startWriter()
        await writing?.value
        commitRetry?.cancel()
        commitRetry = nil
        requestDrain()
        await draining?.value
    }

    /// On launch and after a restore include deferred rows before the cursor.
    public func replay() async {
        trashRetry?.cancel()
        trashRetry = nil
        rewind = true
        await flush()
    }

    private func startWriter() {
        guard writing == nil, writeRetry == nil, !staging.isEmpty else { return }
        writing = Task {
            defer { writing = nil }
            while !staging.isEmpty {
                let batch = Array(staging.prefix(Self.batchSize))
                do {
                    try await append(batch)
                } catch {
                    if Self.isOutOfSpace(error) { storageFull = true }
                    let delay = writeDelay
                    writeDelay = min(30, 2 * delay)
                    // Keep unlogged strokes alive even if the window closes.
                    writeRetry = Task {
                        do { try await pause(.seconds(delay)) } catch { return }
                        guard !Task.isCancelled else { return }
                        writeRetry = nil
                        startWriter()
                    }
                    return
                }
                staging.removeFirst(batch.count)
                if staging.isEmpty, storageFull { storageFull = false }
                writeDelay = 1
                requestDrain()
            }
        }
    }

    private func requestDrain() {
        scanAgain = true
        guard draining == nil, commitRetry == nil else { return }
        draining = Task {
            defer { draining = nil }
            do {
                while scanAgain {
                    scanAgain = false
                    if rewind { cursor = 0; rewind = false }
                    let batch = try await journal.read(after: cursor, limit: Self.batchSize)
                    guard batch.lastSequence > cursor else { continue }
                    let records = batch.records
                    let items = records.map(\.ink)
                    if !batch.damaged.isEmpty { recoverDamaged(batch.damaged) }
                    if records.isEmpty {
                        cursor = batch.lastSequence
                        scanAgain = true
                        continue
                    }
                    // A cold replay that encounters a database failure must
                    // still appear in the preview and guard edits and export.
                    var known = Set(pending.map { $0.stroke.id })
                    for item in items where known.insert(item.stroke.id).inserted {
                        pending.append(item)
                    }
                    if unsaved != pending.count { unsaved = pending.count }
                    let results = try await commit(items)
                    guard results.count == records.count else { throw CocoaError(.fileWriteUnknown) }
                    let ids = Set(items.map { $0.stroke.id })
                    pending.removeAll { ids.contains($0.stroke.id) }
                    rescued.subtract(ids)
                    unsaved = pending.count
                    committed.send(Change(items: items, results: results))
                    let documents = Set(results.compactMap { result -> UUID? in
                        switch result {
                        case .saved(let doc, _, _, _), .alreadySaved(let doc): return doc
                        case .isolated, .trashed: return nil
                        }
                    })
                    for document in documents { files.request(document) }
                    try await journal.acknowledge(records, results: results)
                    cursor = batch.lastSequence
                    if results.contains(.trashed) { scheduleTrashRetry() }
                    scanAgain = true
                }
                commitDelay = 1
            } catch {
                // This includes an acknowledgement interrupted after COMMIT.
                // The next pass uses the same IDs against the committed history.
                let delay = commitDelay
                commitDelay = min(30, 2 * delay)
                commitRetry = Task {
                    do { try await pause(.seconds(delay)) } catch { return }
                    guard !Task.isCancelled else { return }
                    commitRetry = nil
                    requestDrain()
                }
            }
        }
    }

    private func recoverDamaged(_ ids: Set<UUID>) {
        // Keep the damaged bytes for inspection. A still-live preview gives
        // us one independent copy to log again without an infinite loop.
        for item in pending where ids.contains(item.stroke.id) {
            if rescued.insert(item.stroke.id).inserted {
                staging.append(item)
            } else {
                pending.removeAll { $0.stroke.id == item.stroke.id }
                rescued.remove(item.stroke.id)
                unsaved = pending.count
            }
        }
        startWriter()
    }

    private func scheduleTrashRetry() {
        guard trashRetry == nil else { return }
        trashRetry = Task { [weak self, pause] in
            do { try await pause(.seconds(15)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.trashRetry = nil
            self.rewind = true
            self.requestDrain()
        }
    }

    static func isOutOfSpace(_ error: Error) -> Bool {
        var cause: NSError? = error as NSError
        for _ in 0..<8 {
            guard let e = cause else { return false }
            if e.domain == NSCocoaErrorDomain && e.code == CocoaError.fileWriteOutOfSpace.rawValue ||
                e.domain == NSPOSIXErrorDomain && e.code == Int(ENOSPC) { return true }
            cause = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}
