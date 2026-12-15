// SPDX-License-Identifier: MPL-2.0
import Combine
import DocumentCore
import Foundation
import OSLog
import Persistence

/// The UI owns only the pending preview. Journal I/O and notebook commits
/// run on separate actors, with independent retries. Neither awaits a file.
@MainActor
public final class InkSaveQueue {
    typealias Append = @Sendable ([PendingInk]) async throws -> Void
    typealias Commit = @Sendable ([PendingInk]) async throws -> [QueuedInkResult]
    typealias Pause = @Sendable (Duration) async throws -> Void
    typealias Isolate = @Sendable (PendingInk) async throws -> Void

    public enum Risk: Sendable, Equatable { case memoryOnly, journaled }
    public enum Health: Sendable, Equatable { case healthy, degraded(Risk) }
    public struct Recovery: Sendable {
        public let items: [PendingInk]
        public let isPartial: Bool
    }

    public struct Change: Sendable {
        public let items: [PendingInk]
        public let results: [QueuedInkResult]
    }
    public let files: InkPublicationQueue
    public let committed = PassthroughSubject<Change, Never>()
    @Published public private(set) var unsaved = 0
    @Published public private(set) var storageFull = false
    /// Inhibit starting new strokes only. A stroke already in flight must
    /// still reach enqueue even if this changes before the user lifts the pen.
    @Published public private(set) var capturePaused = false
    @Published public private(set) var health = Health.healthy
    @Published public private(set) var quarantinedCount = 0
    @Published public private(set) var atRiskDocuments = Set<UUID>()

    private let journal: InkJournal
    private let append: Append
    private let appendEmergency: Append
    private let reclaimSpace: (@Sendable () async -> Void)?
    private var reclaimedSpace = false
    private let commit: Commit
    private let pause: Pause
    private let isolate: Isolate
    private let warningDelay: Duration
    private var pending = [PendingInk]()
    private var staging = [PendingInk]()
    private var awaitingIsolation = [UUID: PendingInk]()
    private var writing: Task<Void, Never>?
    private var draining: Task<Void, Never>?
    private var isolating: Task<Void, Never>?
    private var trashRetry: Task<Void, Never>?
    private enum Stage: String { case write, commit, isolation }
    private struct Failure {
        let incident = UUID().uuidString
        var attempts = 0
        var degraded = false
        var full = false
        var deadline: Task<Void, Never>?
    }
    private var failures = [Stage: Failure]()
    private var retries = [Stage: Task<Void, Never>]()
    private var cursor: Int64 = 0
    private var restoreSubscription: AnyCancellable?
    private var rescued = Set<UUID>()
    private var checkOrphans = false
    private var quarantined = Set<String>()
    private var checkQuarantine = true
    private var scanAgain = false
    private var readBlocked = false
    private var rewind = false
    private static let batchSize = 32
    private static let logger = Logger(subsystem: "io.github.jiaqi-cai.NoteGoose", category: "InkSaving")

    public convenience init(store: NotebookStore, reclaimSpace: (@Sendable () async -> Void)? = nil) {
        self.init(journal: InkJournal(root: store.root), files: InkPublicationQueue(store: store),
                  commit: { try await store.commitQueuedInk($0) }, reclaimSpace: reclaimSpace)
        restoreSubscription = NotificationCenter.default.publisher(for: NotebookStore.didRestoreNotebook)
            .filter { ($0.object as? URL) == store.root }
            .sink { [weak self] _ in Task { @MainActor in await self?.replay() } }
    }

    init(journal: InkJournal, files: InkPublicationQueue, append: Append? = nil, commit: @escaping Commit,
         isolate: Isolate? = nil, appendEmergency: Append? = nil,
         reclaimSpace: (@Sendable () async -> Void)? = nil, warningDelay: Duration = .seconds(60),
         pause: @escaping Pause = { try await Task.sleep(for: $0) }) {
        self.files = files
        self.journal = journal
        self.append = append ?? { try await journal.append($0) }
        self.appendEmergency = appendEmergency ?? { try await journal.appendEmergency($0) }
        self.reclaimSpace = reclaimSpace
        self.commit = commit
        self.pause = pause
        self.isolate = isolate ?? { try await journal.isolate($0) }
        self.warningDelay = warningDelay
    }

    public func queuedInk(on page: UUID) -> [Stroke] {
        pending.compactMap { $0.page.id == page ? $0.stroke : nil }
    }

    /// The caller must check the chosen document's export permission. Never
    /// expose another notebook's strokes through the selected notebook.
    public func recoveryInk(for document: UUID) async -> Recovery {
        let snapshot = await recoverySnapshot()
        return Recovery(items: snapshot.items.filter { $0.document == document }, isPartial: snapshot.isPartial)
    }

    public func recoveryDocuments() async -> [UUID: Int] {
        let snapshot = await recoverySnapshot()
        return snapshot.items.reduce(into: [:]) { $0[$1.document, default: 0] += 1 }
    }

    private func recoverySnapshot() async -> Recovery {
        let snapshot = await journal.snapshot(including: pending)
        var seen = [UUID: [Int]]()
        var damaged = snapshot.damaged
        var items = [PendingInk]()
        for item in snapshot.items {
            // A collision can be why the capture was rejected. Preserve all
            // distinct candidates, including when the first one is malformed.
            let id = item.stroke.id
            if seen[id]?.contains(where: { items[$0] == item }) == true { continue }
            seen[id, default: []].append(items.count)
            damaged.remove(item.stroke.id.uuidString)
            items.append(item)
        }
        return Recovery(items: items, isPartial: snapshot.unreadable || !damaged.isEmpty)
    }

    public func enqueue(_ item: PendingInk) {
        guard !pending.contains(where: { $0.stroke.id == item.stroke.id }) else { return }
        pending.append(item)
        staging.append(item)
        unsaved = pending.count
        if !atRiskDocuments.contains(item.document) { atRiskDocuments.insert(item.document) }
        refreshCapturePause()
        startWriter()
    }

    /// Make one immediate attempt, including after foregrounding. Never wait
    /// for a backoff timer, a trashed notebook, or file provider I/O.
    public func flush() async {
        retries.removeValue(forKey: .write)?.cancel()
        retries.removeValue(forKey: .isolation)?.cancel()
        startIsolation()
        startWriter()
        await writing?.value
        retries.removeValue(forKey: .commit)?.cancel()
        requestDrain()
        await draining?.value
        await isolating?.value
    }

    /// On launch and after a restore include deferred rows before the cursor.
    public func replay() async {
        trashRetry?.cancel()
        trashRetry = nil
        rewind = true
        checkQuarantine = true
        await flush()
    }

    /// One bounded reclamation attempt per incident, off the main actor. Only
    /// declare the capture volatile after both durable paths have failed.
    private func attempt(_ write: Append, _ batch: [PendingInk]) async throws {
        do { try await write(batch) }
        catch {
            guard !reclaimedSpace, let reclaimSpace, Self.isOutOfSpace(error) else { throw error }
            reclaimedSpace = true
            await reclaimSpace()
            try await write(batch)
        }
    }

    private func persist(_ batch: [PendingInk]) async throws {
        // Keep appending behind the existing emergency tail until it drains,
        // so a transient SQLite recovery cannot reorder consecutive strokes.
        let emergencyFirst = await journal.hasEmergencyBacklog()
        do {
            try await attempt(emergencyFirst ? appendEmergency : append, batch)
            if !emergencyFirst { reclaimedSpace = false }
        } catch let first {
            do {
                try await attempt(emergencyFirst ? append : appendEmergency, batch)
                if emergencyFirst { reclaimedSpace = false }
            } catch {
                if Self.isOutOfSpace(error) { throw error }
                throw first
            }
        }
    }

    private func startWriter() {
        guard writing == nil, retries[.write] == nil, !staging.isEmpty else { return }
        writing = Task {
            defer { writing = nil }
            while !staging.isEmpty {
                let batch = Array(staging.prefix(Self.batchSize))
                do {
                    try await InkDatabaseFailure.$reporting.withValue(true) { try await persist(batch) }
                } catch {
                    failed(.write, error)
                    return
                }
                staging.removeFirst(batch.count)
                refreshRisk()
                succeeded(.write)
                // An unreadable SQLite journal may already be in backoff.
                // Newly verified emergency files can make progress now.
                // Leave a notebook transaction's own backoff untouched.
                if readBlocked { retries.removeValue(forKey: .commit)?.cancel() }
                requestDrain()
            }
        }
    }

    private func requestDrain() {
        scanAgain = true
        guard draining == nil, retries[.commit] == nil else { return }
        draining = Task {
            defer {
                draining = nil
                if scanAgain, retries[.commit] == nil { requestDrain() }
            }
            do {
                while scanAgain {
                    scanAgain = false
                    if rewind {
                        cursor = 0
                        rewind = false
                        await journal.rewindEmergency()
                    }
                    let batch: InkJournal.Batch
                    do {
                        batch = try await InkDatabaseFailure.$reporting.withValue(true) {
                            try await journal.readPending(after: cursor, limit: Self.batchSize)
                        }
                        readBlocked = false
                    } catch {
                        readBlocked = true
                        throw error
                    }
                    guard batch.emergency || batch.lastSequence > cursor else {
                        if checkOrphans, !scanAgain {
                            checkOrphans = false
                            // If neither the payload nor the index identified a
                            // damaged row, rescue only previews left without a
                            // matching row after all healthy batches committed.
                            let missing = Set(pending.map { $0.stroke.id })
                                .subtracting(staging.map { $0.stroke.id })
                                .subtracting(awaitingIsolation.keys)
                            if !missing.isEmpty { recoverDamaged(missing) }
                        }
                        await refreshQuarantineIfNeeded()
                        continue
                    }
                    let records = batch.records
                    let items = records.map(\.ink)
                    if batch.hasDamage {
                        checkQuarantine = true
                        checkOrphans = true
                        recoverDamaged(batch.damaged.subtracting(items.map { $0.stroke.id }))
                    }
                    if records.isEmpty {
                        if !batch.emergency { cursor = batch.lastSequence }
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
                    let results = try await InkDatabaseFailure.$reporting.withValue(true) { try await commit(items) }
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
                    let changed = try await InkDatabaseFailure.$reporting.withValue(true) {
                        try await journal.acknowledge(records, results: results)
                    }
                    if changed { checkQuarantine = true }
                    if !batch.emergency { cursor = batch.lastSequence }
                    if results.contains(.trashed) { scheduleTrashRetry() }
                    scanAgain = true
                }
                succeeded(.commit)
            } catch {
                // This includes an acknowledgement interrupted after COMMIT.
                // The next pass uses the same IDs against the committed history.
                failed(.commit, error)
                await refreshQuarantineIfNeeded()
            }
        }
    }

    /// A failed commit or damaged journal must not hide earlier isolation
    /// files. An unavailable folder must not hold up later, healthy batches.
    private func refreshQuarantineIfNeeded() async {
        guard checkQuarantine else { return }
        checkQuarantine = false
        let result = await journal.quarantinedIDs()
        if result.complete {
            quarantined = result.ids
        } else {
            quarantined.formUnion(result.ids)
            checkQuarantine = true
        }
        refreshCount()
    }

    private func recoverDamaged(_ ids: Set<UUID>) {
        // Keep the damaged bytes for inspection. A still-live preview gives
        // us one independent copy to log again without an infinite loop.
        for item in pending where ids.contains(item.stroke.id) {
            if rescued.insert(item.stroke.id).inserted {
                staging.append(item)
            } else {
                awaitingIsolation[item.stroke.id] = item
                Self.logger.error("Repeated journal damage for stroke \(item.stroke.id.uuidString, privacy: .private(mask: .hash)) page \(item.page.id.uuidString, privacy: .private(mask: .hash))")
            }
        }
        refreshRisk()
        startWriter()
        startIsolation()
    }

    private func startIsolation() {
        guard isolating == nil, retries[.isolation] == nil, !awaitingIsolation.isEmpty else { return }
        isolating = Task {
            defer { isolating = nil }
            while !awaitingIsolation.isEmpty {
                var failure: Error?
                for (id, item) in awaitingIsolation {
                    do {
                        try await InkDatabaseFailure.$reporting.withValue(true) { try await isolate(item) }
                        // Never withdraw the only usable preview until the
                        // independent copy has been synced and read back.
                        awaitingIsolation[id] = nil
                        pending.removeAll { $0.stroke.id == id }
                        rescued.remove(id)
                        quarantined.insert(id.uuidString)
                        refreshCount()
                        refreshRisk()
                        unsaved = pending.count
                        committed.send(Change(items: [item], results: [.isolated("recovery-copy")]))
                    } catch {
                        if failure == nil || Self.isOutOfSpace(error) { failure = error }
                    }
                }
                if let failure {
                    failed(.isolation, failure)
                    return
                }
            }
            succeeded(.isolation)
        }
    }

    private func refreshCount() {
        let count = quarantined.subtracting(rescued.map(\.uuidString)).count
        if quarantinedCount != count { quarantinedCount = count }
    }

    private func refreshRisk() {
        var documents = Set(staging.map(\.document))
        documents.formUnion(awaitingIsolation.values.map(\.document))
        if atRiskDocuments != documents { atRiskDocuments = documents }
        refreshCapturePause()
    }

    /// Only count captures that lack a durable copy on a failed write path.
    /// Neither a slow but functioning writer nor a blocked notebook commit
    /// is evidence of lost protection. Stay paused until all staging drains.
    private func refreshCapturePause() {
        if capturePaused {
            if staging.isEmpty && awaitingIsolation.isEmpty { capturePaused = false }
            return
        }
        let failedWrite = failures[.write] != nil
        let failedIsolation = failures[.isolation] != nil
        guard failedWrite || failedIsolation else { return }
        let count = (failedWrite ? staging.count : 0) + (failedIsolation ? awaitingIsolation.count : 0)
        if count >= 512 { capturePaused = true; return }
        var budget = 16 * 1024 * 1024
        func exhausted(_ item: PendingInk) -> Bool {
            let stroke = item.stroke
            budget -= stroke.raw.count * MemoryLayout<Sample>.stride
            budget -= (stroke.outline.count + stroke.center.count) * MemoryLayout<Point>.stride
            budget -= (stroke.highlightGlyphs?.count ?? 0) * MemoryLayout<HighlightGlyph>.stride
            for contour in stroke.additionalContours ?? [] {
                budget -= contour.count * MemoryLayout<Point>.stride
                if budget <= 0 { return true }
            }
            return budget <= 0
        }
        if (failedWrite && staging.contains(where: exhausted)) ||
            (failedIsolation && awaitingIsolation.values.contains(where: exhausted)) {
            capturePaused = true
        }
    }

    private func updateHealth() {
        let atRisk = [failures[.write], failures[.isolation]].compactMap { $0 }
        let full = atRisk.contains { $0.full }
        if storageFull != full { storageFull = full }
        let next: Health
        if atRisk.contains(where: { $0.degraded }) {
            next = .degraded(.memoryOnly)
        } else if failures[.commit]?.degraded == true {
            next = .degraded(atRisk.isEmpty ? .journaled : .memoryOnly)
        } else {
            next = .healthy
        }
        if health != next { health = next }
    }

    private func failed(_ stage: Stage, _ error: Error) {
        var failure = failures[stage] ?? Failure()
        failure.attempts += 1
        failure.full = failure.full || Self.isOutOfSpace(error)
        let database = error as? InkDatabaseFailure
        let urgent = database?.requiresAttention == true || error is DecodingError || error is EncodingError ||
            (error as? CocoaError)?.code == .fileReadCorruptFile
        if urgent || failure.attempts >= 3 {
            failure.degraded = true
            failure.deadline?.cancel()
        } else if failure.deadline == nil {
            // A second attempt may itself stall. Measure elapsed time from
            // the first failure independently of the retry loop.
            failure.deadline = Task { [weak self, warningDelay] in
                do { try await Task.sleep(for: warningDelay) } catch { return }
                guard let self, !Task.isCancelled else { return }
                failures[stage]?.degraded = true
                updateHealth()
            }
        }
        if failure.attempts == 1 || failure.attempts == 3 {
            let code = database.map { Int($0.code) } ?? (error as NSError).code
            let kind = database == nil ? "system" : "sqlite"
            Self.logger.error("Ink \(stage.rawValue, privacy: .public) incident=\(failure.incident, privacy: .public) \(kind, privacy: .public)=\(code, privacy: .public) attempts=\(failure.attempts, privacy: .public) full=\(failure.full, privacy: .public)")
        }
        failures[stage] = failure
        refreshCapturePause()
        updateHealth()
        let delay = min(30, 1 << min(5, failure.attempts - 1))
        // A retry owns the queue even if its last window closes.
        retries[stage] = Task {
            do { try await pause(.seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            retries[stage] = nil
            switch stage {
            case .write: startWriter()
            case .commit: requestDrain()
            case .isolation: startIsolation()
            }
        }
    }

    private func succeeded(_ stage: Stage) {
        guard let previous = failures.removeValue(forKey: stage) else { return }
        previous.deadline?.cancel()
        updateHealth()
        Self.logger.info("Ink \(stage.rawValue, privacy: .public) resumed")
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
