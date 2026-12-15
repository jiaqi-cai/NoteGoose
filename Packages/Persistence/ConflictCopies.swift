// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import DocumentCore
import Foundation
import NativeDocumentIO
import NativeDocumentReader

extension NotebookStore {
    /// Keep provider reads, hashing, and copy publication off the editor connection.
    /// The caller supplies the library's local Documents folder, never a provider sibling.
    public nonisolated func preserveConflict(_ id: UUID, in home: URL,
        allowsPDF: @escaping @Sendable (URL) throws -> Bool,
        inspectPDF: @escaping @Sendable (URL) throws -> [NotePage]) async throws -> Notebook? {
        let worker = try await publicationConnection.store(at: root)
        return try await worker.preserveIncomingBranch(id, in: home, allowsPDF: allowsPDF, inspectPDF: inspectPDF)
    }

    /// A reason can stay the same when the provider replaces the branch.
    public func conflictIdentifier(for id: UUID) throws -> UUID? {
        guard let current = try link(id), current.isPausedExternal(id),
              let digest = current.conflictDigest, digest.count == 32, digest != current.digest else { return nil }
        return conflictReceipt(id, binding: current, incoming: digest).id
    }

    // A delivery receipt is committed atomically with the remapped notebook.
    // A crash before publishing its file resumes that same row and creation intent.
    private func conflictReceipt(_ id: UUID, binding: FileLink, incoming: Data) -> Delivery {
        var hash = SHA256()
        hash.update(data: Data("NoteGoose.conflict.v1/\(id.uuidString)".utf8))
        // Our own revision may advance while an OS conflict is still
        // downloading. A continuing binding must reuse the first receipt.
        hash.update(data: Data(binding.writer.uuidString.utf8))
        hash.update(data: incoming)
        let bytes = Array(hash.finalize())
        let key = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        return Delivery(id: key, hash: incoming.map { String(format: "%02x", $0) }.joined(),
                        title: String(localized: "冲突副本"))
    }

    private func preserveIncomingBranch(_ id: UUID, in home: URL,
        allowsPDF: @escaping @Sendable (URL) throws -> Bool,
        inspectPDF: @escaping @Sendable (URL) throws -> [NotePage]) async throws -> Notebook? {
        guard let binding = try link(id), binding.isPausedExternal(id),
              let digest = binding.conflictDigest, digest.count == 32, digest != binding.digest,
              let local = try pausedNotebook(id) else { return nil }
        let receipt = conflictReceipt(id, binding: binding, incoming: digest)
        let destination = home.appendingPathComponent(receipt.title, isDirectory: true)
        guard LocalDocuments.contains(destination, in: home),
              (try? destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
        else { throw NativePackage.invalid }

        let archive = root.appendingPathComponent("ConflictOriginals", isDirectory: true)
        let frozen = archive.appendingPathComponent(receipt.id.uuidString + NotebookFileKind.working.suffix,
                                                    isDirectory: true)
        let marker = archive.appendingPathComponent(receipt.id.uuidString + ".published")
        let fm = FileManager.default
        let existing = try delivered(receipt)
        if let existing, let link = try link(existing.id) {
            guard link.fileDocumentID == existing.id, link.external != true,
                  let url = link.availableURL(), LocalDocuments.contains(url, in: home),
                  try NotebookFilePackage.read(url).manifest.document.id == existing.id else { return nil }
            try confirmCopy(existing.id, marker: marker)
            return existing
        }
        // A removed file must not reappear every time its parent pauses.
        guard !fm.fileExists(atPath: marker.path) else { return nil }
        try Task.checkCancellation()
        var hashes = Set(local.pages.compactMap(local.hash(for:)))
        if let primary = local.sourceHash { hashes.insert(primary) }
        if let state = try loadMergeState(for: id) {
            for resource in state.tombstones.values.flatMap(\.resources) where resource.kind == "pdf" {
                hashes.insert(resource.hash)
            }
        }
        for hash in hashes {
            guard NativePackage.validHash(hash), try allowsPDF(asset(hash)) else { return nil }
        }
        let copy: Notebook
        if let existing {
            // Previous run committed the receipt but may have stopped before
            // the file was published. Re-check permissions in this session.
            let previous = try NotebookFilePackage.read(frozen)
            guard previous.digest == digest, previous.manifest.document.id == id else { throw NativePackage.invalid }
            for entry in previous.manifest.entries where entry.kind == .pdf {
                guard try allowsPDF(asset(entry.key)) else { return nil }
            }
            copy = existing
        } else {
            if !fm.fileExists(atPath: frozen.path) {
                let target = try binding.url()
                guard LocalDocuments.isOutsideDocuments(target), !LocalDocuments.contains(target, in: home)
                else { return nil }
                let access = target.startAccessingSecurityScopedResource()
                defer { if access { target.stopAccessingSecurityScopedResource() } }
                let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: target) ?? []
                let sources = [target] + versions.filter { $0.isConflict && !$0.isResolved }.map(\.url) + Self.additionalConflictVersions
                try fm.createDirectory(at: archive, withIntermediateDirectories: true)
                var failure: Error?
                for source in sources {
                    try Task.checkCancellation()
                    do {
                        if try freezeBranch(source, document: id, digest: digest, at: frozen, allowsPDF: allowsPDF) {
                            break
                        }
                    } catch is CancellationError { throw CancellationError() }
                    catch { failure = error }
                }
                guard fm.fileExists(atPath: frozen.path) else {
                    throw failure ?? CocoaError(.fileReadNoSuchFile)
                }
            }
            let frozenState = try NotebookFilePackage.read(frozen)
            guard frozenState.digest == digest, frozenState.manifest.document.id == id,
                  let current = try link(id), current.isPausedExternal(id), current.writer == binding.writer,
                  current.digest == binding.digest, current.conflictDigest == digest else { return nil }
            let name = receipt.title + " · " + frozenState.manifest.document.title
            copy = try await importConflict(frozen, original: id, title: name, receipt: receipt) { url in
                guard try allowsPDF(url) else { throw CocoaError(.fileReadNoPermission) }
                return try inspectPDF(url)
            }
        }
        try Task.checkCancellation()
        guard copy.id != id else { throw NativePackage.invalid }
        guard try conflictIdentifier(for: id) == receipt.id else { return nil }
        if try link(copy.id) == nil {
            _ = try createWorkingFile(copy.id, in: destination)
        }
        guard let url = try link(copy.id)?.availableURL(), LocalDocuments.contains(url, in: home),
              try NotebookFilePackage.read(url).manifest.document.id == copy.id else { return nil }
        try confirmCopy(copy.id, marker: marker)
        return copy
    }

    private func confirmCopy(_ id: UUID, marker: URL) throws {
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        try Data(id.uuidString.utf8).write(to: marker, options: .atomic)
        try NativePackage.syncDirectory(marker.deletingLastPathComponent())
    }

    private func freezeBranch(_ source: URL, document: UUID, digest: Data, at frozen: URL,
                              allowsPDF: @Sendable (URL) throws -> Bool) throws -> Bool {
        try Self.readSelectedFile(source) { file in
            let incoming = try NotebookFilePackage.read(file)
            guard incoming.digest == digest, incoming.manifest.document.id == document else { return false }
            try NotebookFilePackage.verifyObjects(incoming, in: file)
            let objects = try NotebookFilePackage.objects(file)
            for entry in incoming.manifest.entries where entry.kind == .pdf {
                guard try allowsPDF(objects.appendingPathComponent(entry.sha256)) else {
                    throw CocoaError(.fileReadNoPermission)
                }
            }
            _ = try bindingClock(for: incoming.manifest, in: file)
            _ = try Self.readStructure(incoming.manifest, in: file)
            let fm = FileManager.default
            let archive = frozen.deletingLastPathComponent()
            let temp = archive.appendingPathComponent("." + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: temp, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: temp) }
            try NotebookFilePackage.copyPublication(incoming, from: file, to: temp)
            try NotebookFilePackage.verifyPublication(incoming, in: temp)
            do { try fm.moveItem(at: temp, to: frozen) }
            catch CocoaError.fileWriteFileExists { /* Another window won. */ }
            try NativePackage.syncDirectory(archive)
            return true
        }
    }
}
