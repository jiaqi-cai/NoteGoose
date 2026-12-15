// SPDX-License-Identifier: MPL-2.0
import Foundation

/// The worker owns a separate WAL connection and its own caches. Its synchronous
/// operations serialize saves and receives without occupying the editor actor,
/// including while a file provider is waiting for a coordinated access grant.
actor PublicationConnection {
    private var worker: NotebookStore?

    func store(at root: URL) throws -> NotebookStore {
        if let worker { return worker }
        let connection = try NotebookStore(publicationRoot: root)
        worker = connection
        return connection
    }

    func workingCheckpoints(at root: URL) async throws -> NotebookStore.WorkingCheckpoints {
        // A startup journal replay may already be publishing. Keep the
        // one-shot scan off that worker while a provider holds its grant.
        let reader = try NotebookStore(publicationRoot: root, readOnly: true)
        return try await reader.workingCheckpoints()
    }
}

extension NotebookStore {
    // Scoped to a single caller so fault-injection tests can pause the actual
    // publish boundary without interfering with another window or library.
    @TaskLocal static var beforeWorkingFileWrite: (@Sendable () throws -> Void)?

    /// A save acknowledges only the revision it captured. A caller draining a
    /// queue should check hasUnpublishedEdits after success for subsequent edits.
    public nonisolated func publishWorkingFile(_ id: UUID) async throws -> Set<UUID> {
        try Task.checkCancellation()
        return try await publicationConnection.store(at: root).saveWorkingFileReceivingInk(id)
    }

    package struct PublicationReceipt: Sendable {
        package let pages: Set<UUID>
        package let structureChanged: Bool
        package let unpublished: Bool

        package init(pages: Set<UUID>, structureChanged: Bool, unpublished: Bool) {
            self.pages = pages
            self.structureChanged = structureChanged
            self.unpublished = unpublished
        }
    }

    package nonisolated func publishAndCheck(_ id: UUID, retryBlocked: Bool = false) async throws -> PublicationReceipt {
        try Task.checkCancellation()
        return try await publicationConnection.store(at: root).publishWithReceipt(id, retryBlocked: retryBlocked)
    }

    private func publishWithReceipt(_ id: UUID, retryBlocked: Bool) throws -> PublicationReceipt {
        // Journal replay and scene transitions may arrive before the async
        // startup scan. Always check the persisted reason on this worker.
        if !retryBlocked, let reason = try syncBlockedReason(for: id) {
            throw SyncBlockedError(reason)
        }
        let before = try notebook(id)
        let changed = try saveWorkingFileReceivingInk(id)
        let after = try notebook(id)
        return PublicationReceipt(pages: changed, structureChanged: before != after,
                                  unpublished: try hasUnpublishedEdits(id))
    }

    public nonisolated func observedWorkingFile(for id: UUID) async throws -> URL? {
        try Task.checkCancellation()
        return try await publicationConnection.store(at: root).externalWorkingFile(for: id)
    }

    public nonisolated func refreshExternalInkInBackground(_ id: UUID) async throws -> Set<UUID> {
        try Task.checkCancellation()
        return try await publicationConnection.store(at: root).refreshExternalInk(id)
    }

    /// Recover commits that reached SQLite before the process stopped. This
    /// scan only inspects the local checkpoints, including for offline files.
    package nonisolated func unpublishedWorkingDocuments() async throws -> [UUID] {
        try Task.checkCancellation()
        return try await publicationCheckpoints().unpublished
    }

    package nonisolated func publicationCheckpoints() async throws -> WorkingCheckpoints {
        try Task.checkCancellation()
        return try await publicationConnection.workingCheckpoints(at: root)
    }

    public nonisolated func createWorkingFileInBackground(_ id: UUID, in folder: URL,
                                                          external: Bool = false) async throws -> URL {
        try Task.checkCancellation()
        return try await publicationConnection.store(at: root).createWorkingFile(id, in: folder, external: external)
    }
}
