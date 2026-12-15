// SPDX-License-Identifier: MPL-2.0
import CSQLite
import CryptoKit
import DocumentCore
import Foundation
import OSLog

/// A private write-ahead log per library. Neither its actor nor its SQLite
/// write lock is shared with notes.sqlite, file coordination or imports.
package actor InkJournal {
    package struct Record: Sendable {
        package let sequence: Int64
        package let ink: PendingInk
        var emergencyFile: URL? = nil
    }

    private let url: URL
    private let notes: URL
    private let recovery: InkRecoveryStore
    private var emergency: InkEmergencyLog
    private static let logger = Logger(subsystem: "io.github.jiaqi-cai.NoteGoose", category: "InkJournal")
    private var connection: Database?

    package init(root: URL) {
        url = root.appendingPathComponent("ink-journal.sqlite")
        notes = root.appendingPathComponent("notes.sqlite")
        recovery = InkRecoveryStore(root: root)
        emergency = InkEmergencyLog(root: root)
    }

    private func open() throws -> Database {
        if let connection { return connection }
        let db = try Database(url)
        try db.run("PRAGMA journal_mode=WAL")
        try db.run("PRAGMA synchronous=FULL")
        try db.run("""
            CREATE TABLE IF NOT EXISTS ink(
                seq INTEGER PRIMARY KEY AUTOINCREMENT,
                stroke TEXT NOT NULL,
                payload BLOB NOT NULL,
                digest BLOB NOT NULL,
                quarantine TEXT)
            """)
        try db.run("CREATE INDEX IF NOT EXISTS isolated_ink ON ink(stroke) WHERE quarantine IS NOT NULL")
        connection = db
        return db
    }

    package func append(_ items: [PendingInk]) throws {
        guard !items.isEmpty else { return }
        let db = try open()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try db.transaction {
            for item in items {
                let data = try encoder.encode(item)
                // Use a distinct sequence even for a retry. An isolated record
                // must not shadow a later valid capture with the same ID.
                try db.run("INSERT INTO ink(stroke,payload,digest) VALUES(?,?,?)", [.text(item.stroke.id.uuidString), .blob(data), .blob(Data(SHA256.hash(data: data)))])
            }
        }
    }

    /// Scan in capture order, in bounded batches. Quarantine damaged rows
    /// verbatim so decoding one stroke can never prevent replay of the next.
    package struct Batch: Sendable {
        package let records: [Record]
        package let damaged: Set<UUID>
        package let hasDamage: Bool
        package let lastSequence: Int64
        package var emergency = false
    }

    package func rewindEmergency() { emergency.rewind() }

    package func hasEmergencyBacklog() -> Bool {
        // A damaged emergency folder must not preclude ordinary journaling.
        (try? emergency.hasPending()) == true
    }

    package func appendEmergency(_ items: [PendingInk]) throws {
        try emergency.append(items)
    }

    /// Drain the older SQLite prefix before the emergency tail. If the
    /// SQLite file itself cannot be opened, still replay verified files.
    package func readPending(after cursor: Int64, limit: Int) throws -> Batch {
        let normal: Batch
        do {
            normal = try read(after: cursor, limit: limit)
        } catch {
            if let batch = try emergency.read(limit: limit) { return batch }
            throw error
        }
        if normal.lastSequence > cursor { return normal }
        if let batch = try emergency.read(limit: limit) { return batch }
        return normal
    }

    private static func verified(_ data: Data, _ hash: Data) -> PendingInk? {
        guard Data(SHA256.hash(data: data)) == hash else { return nil }
        return try? PropertyListDecoder().decode(PendingInk.self, from: data)
    }

    package func read(after cursor: Int64, limit: Int) throws -> Batch {
        let db = try open()
        let rows = try db.query("""
            SELECT seq,stroke,payload,digest FROM ink
            WHERE seq > ? AND quarantine IS NULL ORDER BY seq LIMIT ?
            """, [.int(cursor), .int(Int64(limit))]) { row in
            (sqlite3_column_int64(row, 0), String(cString: sqlite3_column_text(row, 1)),
             Database.data(row, 2), Database.data(row, 3))
        }
        var damaged = Set<UUID>(), invalid = [(sequence: Int64, verifiedID: UUID?)]()
        var records = [Record]()
        for (seq, id, data, hash) in rows {
            guard let item = Self.verified(data, hash) else {
                invalid.append((seq, nil))
                if let stroke = UUID(uuidString: id) { damaged.insert(stroke) }
                continue
            }
            // The redundant SQLite index is outside the checksum. Even a
            // syntactically valid UUID might point at another live stroke.
            guard item.stroke.id.uuidString == id else {
                invalid.append((seq, item.stroke.id))
                damaged.insert(item.stroke.id)
                continue
            }
            records.append(Record(sequence: seq, ink: item))
        }
        if !invalid.isEmpty {
            // A partially failed batch must not hide a row from the retry.
            try db.transaction {
                for (seq, verifiedID) in invalid {
                    if let verifiedID {
                        try db.run("UPDATE ink SET stroke=?, quarantine='invalid-index' WHERE seq=? AND quarantine IS NULL",
                                   [.text(verifiedID.uuidString), .int(seq)])
                    } else {
                        try db.run("UPDATE ink SET quarantine='invalid-record' WHERE seq=? AND quarantine IS NULL", [.int(seq)])
                    }
                }
            }
            Self.logger.error("Quarantined invalid journal rows: \(invalid.count, privacy: .public)")
        }
        return Batch(records: records, damaged: damaged, hasDamage: !invalid.isEmpty, lastSequence: rows.last?.0 ?? cursor)
    }

    /// The notebook transaction has already committed. A crash here can
    /// only cause an idempotent replay, never a missing stroke.
    @discardableResult
    package func acknowledge(_ records: [Record], results: [QueuedInkResult]) throws -> Bool {
        precondition(records.count == results.count)
        if records.first?.emergencyFile != nil {
            return try emergency.acknowledge(records, results: results)
        }
        let db = try open()
        return try db.transaction {
            var changed = false
            for (record, result) in zip(records, results) {
                switch result {
                case .saved, .alreadySaved:
                    // Retain damaged bytes but never warn about a stroke that
                    // was successfully recovered. A rejected capture with the
                    // same ID but different bytes must remain independently accessible.
                    let repaired = try db.query("""
                        UPDATE ink SET quarantine='resolved' WHERE stroke=?
                        AND quarantine IS NOT NULL AND quarantine!='resolved'
                        AND (quarantine IN ('invalid-record','recovery-copy') OR digest=(SELECT digest FROM ink WHERE seq=?))
                        RETURNING seq
                        """, [.text(record.ink.stroke.id.uuidString), .int(record.sequence)]) { _ in true }
                    if !repaired.isEmpty { changed = true }
                    try db.run("DELETE FROM ink WHERE seq=?", [.int(record.sequence)])
                case .isolated(let reason):
                    try db.run("UPDATE ink SET quarantine=? WHERE seq=?", [.text("rejected:" + reason), .int(record.sequence)])
                    changed = true
                case .trashed:
                    break
                }
            }
            return changed
        }
    }

    package func isolate(_ item: PendingInk) throws {
        try recovery.save(item)
        try open().run("UPDATE ink SET quarantine='recovery-copy' WHERE stroke=? AND quarantine='invalid-record'",
                       [.text(item.stroke.id.uuidString)])
    }

    private func resolved(_ db: Database) throws -> Set<String> {
        Set(try db.query("SELECT DISTINCT stroke FROM ink WHERE quarantine='resolved'") {
            String(cString: sqlite3_column_text($0, 0))
        })
    }

    /// Include undecodable originals even if no trusted notebook ID survives.
    /// A raw row and an independent recovery file describe the same stroke.
    package func quarantinedIDs() -> (ids: Set<String>, complete: Bool) {
        var ids = Set<String>(), complete = true
        do {
            ids = try unresolvedRows()
        } catch {
            complete = false
            Self.logger.error("Unable to enumerate isolated journal records")
        }
        do {
            let files = try recovery.ids()
            if !files.isEmpty {
                let repaired = complete ? try resolved(open()) : []
                ids.formUnion(Set(files.map(\.uuidString)).subtracting(repaired))
            }
        } catch {
            complete = false
            Self.logger.error("Unable to enumerate independent recovery copies")
        }
        do {
            let files = try emergency.quarantineIDs()
            ids.formUnion(files.rejected)
            if !files.damaged.isEmpty {
                do {
                    let receipts = try Database(notes, readOnly: true, create: false)
                    for id in files.damaged where try !Self.hasReceipt(id, in: receipts) { ids.insert(id) }
                } catch { ids.formUnion(files.damaged) }
            }
        } catch {
            complete = false
            Self.logger.error("Unable to enumerate quarantined emergency files")
        }
        return (ids, complete)
    }

    private func unresolvedRows() throws -> Set<String> {
        let db = try open()
        var ids = Set(try db.query("""
            SELECT DISTINCT stroke FROM ink WHERE quarantine IS NOT NULL
            AND quarantine NOT IN ('invalid-record','invalid-index','resolved')
            """) {
            String(cString: sqlite3_column_text($0, 0))
        })
        let damaged = try db.query("SELECT DISTINCT stroke FROM ink WHERE quarantine='invalid-record'") {
            String(cString: sqlite3_column_text($0, 0))
        }
        // The index can be damaged after the notebook commit, before its
        // acknowledgement. An ID alone cannot rule out a different capture.
        let mismatches = try db.query("SELECT stroke,payload,digest FROM ink WHERE quarantine='invalid-index'") { row in
            (String(cString: sqlite3_column_text(row, 0)), Self.verified(Database.data(row, 1), Database.data(row, 2)))
        }
        if !damaged.isEmpty || !mismatches.isEmpty {
            do {
                let receipts = try Database(notes, readOnly: true, create: false)
                for id in damaged where try !Self.hasReceipt(id, in: receipts) { ids.insert(id) }
                for (id, item) in mismatches {
                    if let item, try Self.hasReceipt(item, in: receipts) { continue }
                    ids.insert(id)
                }
            } catch {
                ids.formUnion(damaged)
                ids.formUnion(mismatches.map(\.0))
                Self.logger.error("Unable to verify receipts for damaged rows")
            }
        }
        return ids
    }

    package struct Snapshot: Sendable {
        package var items = [PendingInk]()
        package var damaged = Set<String>()
        package var unreadable = false
    }

    /// Read only verified captures, without advancing the queue or consuming
    /// rows. A broken SQLite log must not prevent access to independent files.
    package func snapshot(including memory: [PendingInk]) -> Snapshot {
        var snapshot = Snapshot()
        var acknowledged = Set<String>()
        do {
            let db = try open()
            acknowledged = try resolved(db)
            let _: [Void] = try db.query("""
                SELECT stroke,payload,digest FROM ink
                WHERE quarantine IS NULL OR quarantine!='resolved' ORDER BY seq
                """) { row in
                let id = String(cString: sqlite3_column_text(row, 0))
                if let item = Self.verified(Database.data(row, 1), Database.data(row, 2)) {
                    snapshot.items.append(item)
                } else {
                    snapshot.damaged.insert(id)
                }
            }
        } catch {
            snapshot.unreadable = true
            Self.logger.error("Unable to inspect the ink journal for recovery")
        }
        do {
            for id in try recovery.ids() where !acknowledged.contains(id.uuidString) {
                do { snapshot.items.append(try recovery.read(id)) }
                catch { snapshot.damaged.insert(id.uuidString) }
            }
        } catch {
            snapshot.unreadable = true
            Self.logger.error("Unable to list independent recovery copies")
        }
        do { try emergency.include(in: &snapshot) }
        catch {
            snapshot.unreadable = true
            Self.logger.error("Unable to inspect emergency log")
        }
        snapshot.items.append(contentsOf: memory)
        if !snapshot.items.isEmpty || !snapshot.damaged.isEmpty {
            do {
                // An independent reader sees receipts after an interrupted
                // acknowledgement. It never needs the writer or a file provider.
                let receipts = try Database(notes, readOnly: true, create: false)
                try receipts.transaction(write: false) {
                    snapshot.items = try snapshot.items.filter { try !Self.hasReceipt($0, in: receipts) }
                    for id in snapshot.damaged where try Self.hasReceipt(id, in: receipts) {
                        snapshot.damaged.remove(id)
                    }
                }
            } catch {
                // Emergency export is still useful when the library is unreadable.
                snapshot.unreadable = true
                Self.logger.error("Cannot verify prior commits during recovery export")
            }
        }
        return snapshot
    }

    private static func hasReceipt(_ stroke: String, in db: Database) throws -> Bool {
        try !db.query("SELECT 1 FROM operations WHERE id=? AND command='addStroke'",
                      [.text(stroke)], read: { _ in true }).isEmpty
    }

    private static func hasReceipt(_ item: PendingInk, in db: Database) throws -> Bool {
        let id = Value.text(item.stroke.id.uuidString)
        if let receipt = try db.query("SELECT doc,detail FROM operations WHERE id=? AND command='addStroke'", [id], read: {
            (sqlite3_column_text($0, 0).map { String(cString: $0) }, Database.data($0, 1))
        }).first {
            // Match the pre-transform receipt used by commitQueuedInk. It
            // survives undo, deletion and transfer to a different notebook.
            if receipt.1.isEmpty { return receipt.0 == item.document.uuidString }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try Data(SHA256.hash(data: encoder.encode(item))) == receipt.1
        }
        // Imported stroke history can predate the addStroke receipt.
        return try db.query("SELECT payload FROM strokes WHERE id=? AND page=?",
                            [id, .text(item.page.id.uuidString)]) {
            try PropertyListDecoder().decode(Stroke.self, from: Database.data($0)) == item.stroke
        }.first ?? false
    }
}
