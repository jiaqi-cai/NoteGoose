import CSQLite
import DocumentCore
import Foundation

enum Value { case text(String), blob(Data), int(Int64), null }

/// Only the save queue needs a machine-readable diagnosis. All other callers
/// retain the existing NoteError and CocoaError interfaces.
package struct InkDatabaseFailure: Error, Sendable {
    package let code: Int32
    package let requiresAttention: Bool

    @TaskLocal package static var reporting = false

    static func classify(_ code: Int32, preparing: Bool = false) -> Self? {
        guard reporting else { return nil }
        switch code & 0xff {
        case SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_FORMAT, SQLITE_SCHEMA:
            return Self(code: code, requiresAttention: true)
        // These are fixed application statements. Missing tables and columns
        // fail at prepare time, unlike a per-row RAISE or a busy database.
        case SQLITE_ERROR where preparing: return Self(code: code, requiresAttention: true)
        default: return Self(code: code, requiresAttention: false)
        }
    }
}

final class Database {
    private let db: OpaquePointer
    init(_ url: URL?, readOnly:Bool = false, create:Bool = true) throws {
        var handle: OpaquePointer?
        let access = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0)
        let opened = sqlite3_open_v2(url?.path ?? ":memory:", &handle, access | SQLITE_OPEN_FULLMUTEX, nil)
        guard opened == SQLITE_OK, let handle else {
            let reason = handle.map { String(cString: sqlite3_errmsg($0)) } ?? String(localized: "无法打开数据库")
            let space = handle.map { Self.outOfSpace(sqlite3_errcode($0),system:sqlite3_system_errno($0)) } ?? false
            sqlite3_close(handle)
            if space { throw CocoaError(.fileWriteOutOfSpace) }
            if let failure = InkDatabaseFailure.classify(opened) { throw failure }
            throw NoteError.invalid(reason)
        }
        db = handle
        sqlite3_busy_timeout(db, 5000)
    }
    deinit { sqlite3_close(db) }
    // Read before another statement resets the error code. RAISE(ROLLBACK)
    // aborts the whole batch and leaves no item savepoint to recover.
    var canRollbackConstraint: Bool {
        sqlite3_get_autocommit(db) == 0 && sqlite3_errcode(db) == SQLITE_CONSTRAINT
    }
    /// Constrain only the connection inspecting an untrusted SQLite snapshot.
    func limitReadSize(_ bytes:Int) {
        sqlite3_limit(db,SQLITE_LIMIT_LENGTH,Int32(bytes))
    }
    private func check(_ result: Int32, preparing: Bool = false) throws {
        guard result != SQLITE_OK else { return }
        if Self.outOfSpace(result, system: sqlite3_system_errno(db)) {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        if let failure = InkDatabaseFailure.classify(result, preparing: preparing) { throw failure }
        throw NoteError.invalid(String(cString: sqlite3_errmsg(db)))
    }

    func query<T>(_ sql: String, _ values: [Value] = [], read: (OpaquePointer) throws -> T) throws -> [T] {
        var handle: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &handle, nil), preparing: true)
        guard let statement = handle else { throw NoteError.invalid("空的数据库命令") }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .text(let string): try check(sqlite3_bind_text(statement, index, string, -1, transient))
            case .blob(let data):
                try data.withUnsafeBytes { bytes in
                    try check(sqlite3_bind_blob64(statement, index, bytes.baseAddress, UInt64(bytes.count), transient))
                }
            case .int(let integer): try check(sqlite3_bind_int64(statement,index,integer))
            case .null: try check(sqlite3_bind_null(statement, index))
            }
        }
        var rows = [T]()
        while true {
            let step = sqlite3_step(statement)
            switch step {
            case SQLITE_ROW: rows.append(try read(statement))
            case SQLITE_DONE: return rows
            default: try check(step)
            }
        }
    }
    func run(_ sql: String, _ values: [Value] = []) throws {
        _ = try query(sql, values) { _ in () }
    }
    func transaction<T>(write: Bool = true, _ operation: () throws -> T) throws -> T {
        try run(write ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let value = try operation()
            try run("COMMIT")
            return value
        } catch {
            // SQLite can abort the whole transaction itself (including on
            // SQLITE_FULL). A second rollback would hide the original error.
            if sqlite3_get_autocommit(db) == 0 { try run("ROLLBACK") }
            throw error
        }
    }
    static func outOfSpace(_ code:Int32, system:Int32) -> Bool {
        let primary = code & 0xff
        return primary == SQLITE_FULL ||
            ((primary == SQLITE_IOERR || primary == SQLITE_CANTOPEN) && system == ENOSPC)
    }

    func backup(to destination: URL,progress:Progress? = nil) throws {
        let temp = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".import")
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            let target = try Database(temp)
            guard let copy = sqlite3_backup_init(target.db, "main", db, "main") else {
                if Self.outOfSpace(sqlite3_errcode(target.db),system:sqlite3_system_errno(target.db)) {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                throw NoteError.invalid(String(cString: sqlite3_errmsg(target.db)))
            }
            var step: Int32
            repeat {
                if Task.isCancelled || progress?.isCancelled == true {
                    sqlite3_backup_finish(copy)
                    throw CancellationError()
                }
                step = sqlite3_backup_step(copy,256)
            } while step == SQLITE_OK
            let system = sqlite3_system_errno(target.db)
            let finish = sqlite3_backup_finish(copy)
            guard step == SQLITE_DONE, finish == SQLITE_OK else {
                if Self.outOfSpace(step,system:system) || Self.outOfSpace(finish,system:sqlite3_system_errno(target.db)) {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                throw NoteError.invalid(String(localized: "SQLite 备份失败（\(step) / \(finish)）"))
            }
            // A standalone snapshot must open read-only before it has WAL sidecars.
            try target.run("PRAGMA journal_mode=DELETE")
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temp)
        } else { try FileManager.default.moveItem(at: temp, to: destination) }
    }
    static func data(_ row: OpaquePointer, _ column: Int32 = 0) -> Data {
        guard let pointer = sqlite3_column_blob(row, column) else { return Data() }
        return Data(bytes: pointer, count: Int(sqlite3_column_bytes(row, column)))
    }
}
