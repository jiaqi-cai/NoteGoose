// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import Foundation
import NativeDocumentIO
import NativeDocumentReader

/// Local provenance only. Keep the changed objects, not a second copy of
/// every page descriptor. A peer may replace these before our next write.
struct ObjectPublicationReceipt: Codable, Equatable {
    let clock: SyncVersionVector?
    let introduced: [NativePackage.Entry]
    // Give a reactivated generation one additional save, independently of
    // later undo/redo cycles that reactivate a different generation.
    let deferred: [NativePackage.Entry]
}

struct PublicationRetention: Codable, Equatable {
    let retired: [NativePackage.Entry]
    let publication: ObjectPublicationReceipt?
    let expired: [NativePackage.Entry]

    init(binding: NotebookStore.FileLink, disk: NotebookFilePackage.State, target: NotebookFilePackage.State,
         baseClock: SyncVersionVector? = nil, targetClock: SyncVersionVector? = nil, conflict: Bool = false) {
        // A higher revision or another writer's word alone cannot prove
        // ancestry. Never let a fork authorize deleting its sibling's data.
        let follows: Bool
        if conflict || binding.blocked != nil {
            follows = false
        } else if binding.digest == disk.digest {
            follows = true
        } else if let prior = binding.publication?.clock, !prior.values.isEmpty, let baseClock {
            follows = baseClock != prior && baseClock.includes(prior)
        } else {
            follows = false
        }
        let previous = follows ? binding.retired ?? [] : []
        let receipt = follows ? binding.publication : nil
        let removed = NotebookFilePackage.replacedObjects(from: disk, by: target)
        if removed.isEmpty {
            // Accepting another writer's changes or moving an anchor must
            // neither collect objects nor forget a previous local publication.
            retired = NotebookFilePackage.unreferenced(previous, by: target)
            publication = receipt.map {
                ObjectPublicationReceipt(clock: baseClock ?? $0.clock, introduced: $0.introduced, deferred: $0.deferred)
            }
            expired = []
            return
        }
        retired = removed
        // The old manifest may still be in use on a lagging device. Undo
        // can even bring an object from our own retirement list back to it.
        let candidates = previous + (receipt?.introduced ?? [])
        let older = NotebookFilePackage.unreferenced(candidates, by: disk)
        let unused = NotebookFilePackage.unreferenced(older, by: target)
        let reused = unused.count != older.count
        let deferred = NotebookFilePackage.unreferenced(receipt?.deferred ?? [], by: disk)
        expired = NotebookFilePackage.unreferenced(deferred, by: target) + (reused ? [] : unused)
        let introduced = targetClock == nil ? [] : NotebookFilePackage.replacedObjects(from: target, by: disk)
        publication = targetClock == nil && !reused ? nil : ObjectPublicationReceipt(
            clock: targetClock, introduced: introduced, deferred: reused ? unused : [])
    }
}

extension NotebookStore {
    // A generation is private to this library. A remote manifest can never
    // supply a path, and another writer cannot overwrite an in-flight stage.
    private func stageURL(_ generation: UUID) -> URL {
        root.appendingPathComponent("PendingPublications", isDirectory: true)
            .appendingPathComponent(generation.uuidString, isDirectory: true)
    }

    private func interruptPublication(_ point: StructureFault) throws {
        if structureFault == point {
            structureFault = nil
            throw NoteError.invalid("模拟同步中断 \(point.rawValue)")
        }
    }

    /// Called under the coordinated write grant. Only the private stage is
    /// written before COMMIT. The same bytes are used on the first try and
    /// after a crash, even for pages containing unordered sets.
    func commitPublication(_ id: UUID, at url: URL, actual: URL, binding: FileLink,
                           disk: NotebookFilePackage.State, local: Int, revision: Int,
                           clock: Data?, changed: Set<UUID>, replacing old: PendingTarget?,
                           baseClock: SyncVersionVector? = nil, targetClock: SyncVersionVector? = nil,
                           resolvingConflict: Bool = false,
                           prepare: (URL) throws -> NotebookFilePackage.State,
                           apply: () throws -> Void) throws -> Set<UUID> {
        let generation = UUID(), folder = stageURL(generation)
        var keepStage = false
        defer { if !keepStage { try? FileManager.default.removeItem(at: folder) } }
        let target = try prepare(folder)
        let staged = target.digest != disk.digest
        if staged {
            guard target.manifest.document.id == id, target.manifest.revision == revision else {
                throw NativePackage.invalid
            }
            try NativePackage.syncDirectory(folder.deletingLastPathComponent())
            try NativePackage.syncDirectory(root)
        }
        let affected = changed.union(old?.changed ?? [])
        let retention = PublicationRetention(binding: binding, disk: disk, target: target,
            baseClock: baseClock, targetClock: targetClock, conflict: resolvingConflict || old != nil)
        let pending = PendingTarget(document: id, writer: binding.writer, baseDigest: disk.digest,
                                    targetDigest: target.digest, targetRevision: revision,
                                    structureHash: target.manifest.pageStructure?.sha256 ?? "",
                                    inkClock: staged ? nil : clock,
                                    changed: affected.sorted { $0.uuidString < $1.uuidString },
                                    stage: staged ? generation : nil, retention: retention)
        guard try NotebookFilePackage.verifiedDigest(actual) == disk.digest else {
            throw NoteError.invalid("文稿在合并期间改变，请重试")
        }
        try db.transaction {
            guard try self.revision(id) == local, try loadPending(for: id) == old else {
                throw NoteError.invalid("另一窗口已更新文稿，请重试")
            }
            try apply()
            try savePending(pending, for: id)
        }
        keepStage = staged
        if let obsolete = old?.stage { try? FileManager.default.removeItem(at: stageURL(obsolete)) }
        try interruptPublication(.afterCommitBeforePublish)
        try finishPublication(pending, at: url, actual: actual, binding: binding, disk: disk, clock: clock)
        return affected
    }

    /// When another writer replaced the base, merge from the last accepted
    /// clock, including tombstones that never made it into the old FileLink.
    func pendingMetadata(_ pending: PendingTarget) throws -> DocumentMetadata? {
        guard let generation = pending.stage else { return pending.snapshot.map { DocumentMetadata($0.value.document) } }
        let target = try NotebookFilePackage.read(stageURL(generation))
        guard target.digest == pending.targetDigest, target.manifest.document.id == pending.document else {
            throw NativePackage.invalid
        }
        return DocumentMetadata(target.manifest.document)
    }

    func pendingClock(_ pending: PendingTarget, binding: FileLink) throws -> Data? {
        guard let generation = pending.stage else { return pending.inkClock }
        let folder = stageURL(generation)
        let target = try NotebookFilePackage.read(folder)
        guard target.digest == pending.targetDigest, target.manifest.document.id == pending.document else {
            throw NativePackage.invalid
        }
        return try clockData(target.manifest, in: folder, retained: bindingClockPages(binding.inkClock))
    }

    private func clockData(_ manifest: NativePackage.Manifest, in folder: URL,
                           retained: [String: Data]? = nil) throws -> Data? {
        guard let blobs = try NotebookFilePackage.readClocks(manifest, in: folder, retained: retained) else {
            return manifest.inkClock
        }
        return Self.clockMagic + (try encoder.encode(blobs))
    }

    func finishPublication(_ pending: PendingTarget, at url: URL, actual: URL, binding: FileLink,
                           disk: NotebookFilePackage.State, clock: Data? = nil) throws {
        let id = pending.document
        guard disk.manifest.document.id == id, try revision(id) >= pending.targetRevision else {
            throw NativePackage.invalid
        }
        let published: NotebookFilePackage.State
        if disk.digest == pending.targetDigest {
            published = disk
        } else {
            guard disk.digest == pending.baseDigest else { throw NativePackage.invalid }
            try Self.beforeWorkingFileWrite?()
            if let generation = pending.stage {
                published = try NotebookFilePackage.installStaged(stageURL(generation), digest: pending.targetDigest,
                                                                 replacing: disk, at: actual)
            } else if let snapshot = pending.snapshot {
                // Compatibility with an interrupted inline v33 publication.
                let temp = try NativePackage.directory()
                defer { try? FileManager.default.removeItem(at: temp) }
                let archive = try decoder.decode(PageStructureArchive.self, from: snapshot.structureData)
                let resources = try structurePublicationData(for: archive, audio: snapshot.audio).resources
                _ = try NotebookFilePackage.write(snapshot.value, at: temp, replacing: nil, writer: pending.writer,
                    position: snapshot.readingPosition, pdf: asset, image: imageURL, audio: audioURL,
                    pageInkClocks: snapshot.inkClockPages, pageStructure: snapshot.structureData,
                    extraResources: resources, stagingAgainst: disk)
                published = try NotebookFilePackage.installStaged(temp, digest: pending.targetDigest,
                                                                 replacing: disk, at: actual)
            } else { throw NativePackage.invalid }
        }
        guard published.digest == pending.targetDigest,
              (published.manifest.pageStructure?.sha256 ?? "") == pending.structureHash else {
            throw NativePackage.invalid
        }
        try NotebookFilePackage.verifyPublication(published, in: actual)
        try interruptPublication(.afterPublishBeforeBind)
        // Older pending rows do not have a receipt. Only use the objects
        // we can still account for from the two verified manifests.
        let retention = pending.retention ?? PublicationRetention(binding: binding, disk: disk, target: published)
        let inkClock = try clock ?? pending.inkClock ?? clockData(published.manifest, in: actual)
        try bind(id, at: url, writer: pending.writer, digest: published.digest, revision: pending.targetRevision,
                 fileDocumentID: id, fileRevision: published.manifest.revision,
                 retired: retention.retired.isEmpty ? nil : retention.retired, external: true, inkClock: inkClock,
                 metadata: published.manifest.document, publication: retention.publication)
        try interruptPublication(.afterBindBeforeClear)
        guard try clearPending(for: id, expectedDigest: pending.targetDigest) else {
            throw NoteError.invalid("有更新的待发布文稿，请重试")
        }
        if let generation = pending.stage { try? FileManager.default.removeItem(at: stageURL(generation)) }
        retireExternalObjects(retention, after: published, in: actual, binding: binding)
    }

    func retireExternalObjects(_ retention: PublicationRetention, after published: NotebookFilePackage.State,
                               in actual: URL, binding: FileLink) {
        guard !retention.expired.isEmpty, binding.blocked == nil, Self.additionalConflictVersions.isEmpty,
              (NSFileVersion.unresolvedConflictVersionsOfItem(at: actual) ?? []).isEmpty else { return }
        NotebookFilePackage.retire(retention.expired, after: published, in: actual)
    }
}

extension PendingSnapshot {
    var value: DocumentSnapshot {
        DocumentSnapshot(document: document, revision: revision, pages: pages, audio: audio, cues: cues, tags: tags)
    }
}
