// SPDX-License-Identifier: MPL-2.0
import Foundation
import NativeDocumentIO

/// Replayable independent files used only when SQLite cannot accept a capture.
/// Owned by the journal actor. Sequence is local to this directory. A random
/// suffix prevents a retry or a second connection replacing an existing file.
struct InkEmergencyLog {
    private struct Entry {
        let sequence: Int64
        let stroke: UUID
        let file: URL

        init?(file: URL) {
            let parts = file.lastPathComponent.split(separator: ".")
            guard parts.count == 4, let sequence = Int64(parts[0]), sequence > 0,
                  UUID(uuidString: String(parts[1])) != nil,
                  let stroke = UUID(uuidString: String(parts[2])) else { return nil }
            self.sequence = sequence
            self.stroke = stroke
            self.file = file
        }
    }

    private let store: InkRecoveryStore
    private var ready: [Entry]?
    private var sequence: Int64 = 0

    init(root: URL) {
        store = InkRecoveryStore(root: root, folder: "InkEmergency")
    }

    mutating func rewind() { ready = nil }

    /// After the first scan a healthy journal incurs no filesystem work.
    /// A trashed notebook's captures rejoin the list on restore or cold open.
    mutating func hasPending() throws -> Bool {
        if ready == nil {
            let entries = try store.files().filter { $0.pathExtension == "ink" }
                .compactMap(Entry.init).sorted { $0.sequence < $1.sequence }
            sequence = max(sequence, entries.last?.sequence ?? 0)
            ready = entries
        }
        return ready?.isEmpty == false
    }

    mutating func append(_ items: [PendingInk]) throws {
        _ = try hasPending()
        for item in items {
            // A previous write may have stopped half way through this batch.
            // Never overwrite a different capture that merely shares the ID.
            let id = item.stroke.id
            if let existing = ready?.last(where: { $0.stroke == id }),
               (try? store.read(id, at: existing.file)) == item { continue }
            guard sequence < Int64.max else { throw CocoaError(.fileWriteUnknown) }
            sequence += 1
            let name = "\(sequence).\(UUID().uuidString).\(id.uuidString).ink"
            let url = store.directory.appendingPathComponent(name)
            try store.save(item, at: url)
            guard let entry = Entry(file: url) else { throw CocoaError(.fileWriteInvalidFileName) }
            ready?.append(entry)
        }
    }

    private func quarantine(_ url: URL, as suffix: String) throws {
        let target = url.deletingPathExtension().appendingPathExtension(suffix)
        try FileManager.default.moveItem(at: url, to: target)
        try NativePackage.syncDirectory(store.directory)
    }

    mutating func read(limit: Int) throws -> InkJournal.Batch? {
        guard limit > 0, try hasPending(), let entries = ready else { return nil }
        var records = [InkJournal.Record]()
        var damaged = Set<UUID>()
        var unavailable: Error?
        for entry in entries {
            if records.count + damaged.count >= limit { break }
            do {
                let item = try store.read(entry.stroke, at: entry.file)
                records.append(.init(sequence: entry.sequence, ink: item, emergencyFile: entry.file))
            } catch {
                let code = (error as? POSIXError)?.code
                if error is DecodingError || (error as? CocoaError)?.code == .fileReadCorruptFile || code == .ELOOP {
                    try quarantine(entry.file, as: "damaged")
                } else if code != .ENOENT {
                    // Retry a temporary access error after the other captures.
                    // A missing file may already have been acknowledged.
                    unavailable = error
                    continue
                }
                ready?.removeAll { $0.file == entry.file }
                damaged.insert(entry.stroke)
            }
        }
        if let unavailable, records.isEmpty, damaged.isEmpty { throw unavailable }
        return .init(records: records, damaged: damaged, hasDamage: !damaged.isEmpty,
                     lastSequence: 0, emergency: true)
    }

    /// Each file remains the recovery source until the notebook transaction
    /// commits. Interrupted removal is safe because commit checks the receipt.
    mutating func acknowledge(_ records: [InkJournal.Record], results: [QueuedInkResult]) throws -> Bool {
        var changed = false
        var removed = false
        var processed = Set<URL>()
        defer { ready?.removeAll { processed.contains($0.file) } }
        for (record, result) in zip(records, results) {
            guard let file = record.emergencyFile else { throw CocoaError(.fileReadCorruptFile) }
            switch result {
            case .saved, .alreadySaved:
                try FileManager.default.removeItem(at: file)
                removed = true
            case .isolated:
                try quarantine(file, as: "rejected")
                changed = true
            case .trashed:
                break
            }
            processed.insert(file)
        }
        if removed { try NativePackage.syncDirectory(store.directory) }
        return changed
    }

    func quarantineIDs() throws -> (rejected: Set<String>, damaged: Set<String>) {
        var rejected = Set<String>(), damaged = Set<String>()
        for file in try store.files() {
            guard let entry = Entry(file: file) else {
                if ["ink", "rejected", "damaged"].contains(file.pathExtension) {
                    damaged.insert(file.lastPathComponent)
                }
                continue
            }
            if file.pathExtension == "rejected" { rejected.insert(entry.stroke.uuidString) }
            if file.pathExtension == "damaged" { damaged.insert(entry.stroke.uuidString) }
        }
        return (rejected, damaged)
    }

    func include(in snapshot: inout InkJournal.Snapshot) throws {
        let files = try store.files().filter { ["ink", "rejected", "damaged"].contains($0.pathExtension) }
        let entries = files.compactMap(Entry.init).sorted { $0.sequence < $1.sequence }
        if files.count != entries.count { snapshot.unreadable = true }
        for entry in entries {
            switch entry.file.pathExtension {
            case "ink", "rejected":
                do { snapshot.items.append(try store.read(entry.stroke, at: entry.file)) }
                catch { snapshot.damaged.insert(entry.stroke.uuidString) }
            case "damaged": snapshot.damaged.insert(entry.stroke.uuidString)
            default: continue
            }
        }
    }
}
