// SPDX-License-Identifier: MPL-2.0
import CSQLite
import CryptoKit
import Foundation

/// A private write-ahead log per library. Neither its actor nor its SQLite
/// write lock is shared with notes.sqlite, file coordination or imports.
package actor InkJournal {
    package struct Record: Sendable {
        package let sequence: Int64
        package let ink: PendingInk
    }

    private let url: URL
    private var connection: Database?

    package init(root: URL) {
        url = root.appendingPathComponent("ink-journal.sqlite")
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
        package let lastSequence: Int64
    }

    package func read(after cursor: Int64, limit: Int) throws -> Batch {
        let db = try open()
        let decoder = PropertyListDecoder()
        let rows = try db.query("""
            SELECT seq,stroke,payload,digest FROM ink
            WHERE seq > ? AND quarantine IS NULL ORDER BY seq LIMIT ?
            """, [.int(cursor), .int(Int64(limit))]) { row in
            (sqlite3_column_int64(row, 0), String(cString: sqlite3_column_text(row, 1)),
             Database.data(row, 2), Database.data(row, 3))
        }
        var damaged = Set<UUID>()
        var records = [Record]()
        for (seq, id, data, hash) in rows {
            guard Data(SHA256.hash(data: data)) == hash,
                  let item = try? decoder.decode(PendingInk.self, from: data),
                  item.stroke.id.uuidString == id else {
                try db.run("UPDATE ink SET quarantine='invalid-record' WHERE seq=?", [.int(seq)])
                if let stroke = UUID(uuidString: id) { damaged.insert(stroke) }
                continue
            }
            records.append(Record(sequence: seq, ink: item))
        }
        return Batch(records: records, damaged: damaged, lastSequence: rows.last?.0 ?? cursor)
    }

    /// The notebook transaction has already committed. A crash here can
    /// only cause an idempotent replay, never a missing stroke.
    package func acknowledge(_ records: [Record], results: [QueuedInkResult]) throws {
        precondition(records.count == results.count)
        let db = try open()
        try db.transaction {
            for (record, result) in zip(records, results) {
                switch result {
                case .saved, .alreadySaved:
                    try db.run("DELETE FROM ink WHERE seq=?", [.int(record.sequence)])
                case .isolated(let reason):
                    try db.run("UPDATE ink SET quarantine=? WHERE seq=?", [.text(reason), .int(record.sequence)])
                case .trashed:
                    break
                }
            }
        }
    }
}
