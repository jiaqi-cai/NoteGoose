// SPDX-License-Identifier: MPL-2.0
import CSQLite
import CryptoKit
import DocumentCore
import Foundation
import NativeDocumentIO

public enum QueuedInkResult: Equatable, Sendable {
    case saved(document: UUID, page: UUID, recovered: Bool, audioDropped: Bool)
    case alreadySaved(document: UUID)
    case trashed
    case isolated(String)
}

private struct InvalidQueuedInk: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

private struct QueuedInkRun {
    let source: UUID
    let captured: NotePage
    let owner: UUID
    let page: UUID
    var deferred = 0
}

extension NotebookStore {
    /// Results correspond one-to-one to the submitted records. Only return
    /// them after COMMIT. An outer transaction failure leaves the log retryable.
    public func commitQueuedInk(_ items: [PendingInk]) throws -> [QueuedInkResult] {
        guard !items.isEmpty else { return [] }
        return try db.transaction {
            // The first accepted stroke establishes the page's initial dots.
            // For further writes to that same page, only the final content
            // hash is observable outside this transaction. Keep every tick.
            var run: QueuedInkRun?
            func finishRun() throws {
                if let run, run.deferred > 0 {
                    try bumpStructure(document: run.owner, page: run.page, advances: run.deferred)
                }
                run = nil
            }
            var results = [QueuedInkResult]()
            results.reserveCapacity(items.count)
            for item in items {
                try Task.checkCancellation()
                if let run, run.source != item.document || run.captured != item.page {
                    try finishRun()
                }
                try db.run("SAVEPOINT queued_ink")
                let result: QueuedInkResult
                do {
                    do {
                        result = try commitQueuedStroke(item, time: item.stamp, continuing: run)
                    } catch AudioLinkError.missing {
                        try db.run("ROLLBACK TO queued_ink")
                        result = try commitQueuedStroke(item, time: nil, continuing: run)
                    }
                } catch {
                    // Busy, I/O, quota, cancellation and transaction-wide
                    // rollback errors must never become bad-record decisions.
                    let message: String
                    if let invalid = error as? InvalidQueuedInk { message = invalid.reason }
                    else if db.canRollbackConstraint { message = error.localizedDescription }
                    else { throw error }
                    try db.run("ROLLBACK TO queued_ink")
                    result = .isolated(message)
                }
                try db.run("RELEASE queued_ink")
                if case .saved(let owner, let page, _, _) = result {
                    if run == nil {
                        run = QueuedInkRun(source: item.document, captured: item.page, owner: owner, page: page)
                    } else {
                        run?.deferred += 1
                    }
                }
                results.append(result)
            }
            try finishRun()
            return results
        }
    }

    private func commitQueuedStroke(_ item: PendingInk, time: AudioStamp?,
                                    continuing run: QueuedInkRun?) throws -> QueuedInkResult {
        let source = Value.text(item.document.uuidString), key = Value.text(item.page.id.uuidString)
        let stroke = Value.text(item.stroke.id.uuidString)
        let conflict = InvalidQueuedInk("笔画 ID 冲突")
        guard let trashed = try db.query("SELECT trashed FROM library WHERE doc=?", [source], read: {
            sqlite3_column_int($0, 0) != 0
        }).first else { throw InvalidQueuedInk("笔记本已移除或在回收站中") }
        if trashed { return .trashed }

        // The receipt belongs to the original capture, before any rotation,
        // audio fallback or recovery. It survives undo, erasure and page deletion.
        let signature: Data
        do {
            let json = JSONEncoder()
            json.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            signature = Data(SHA256.hash(data: try json.encode(item)))
        } catch is EncodingError { throw InvalidQueuedInk("笔迹记录无效") }
        if let prior = try db.query("""
            SELECT doc,command,detail FROM operations WHERE id=?
            """, [stroke], read: {
                (sqlite3_column_text($0, 0).flatMap { UUID(uuidString: String(cString: $0)) },
                 sqlite3_column_text($0, 1).map { String(cString: $0) }, Database.data($0, 2))
            }).first {
            guard let owner = prior.0, prior.1 == "addStroke",
                  prior.2.isEmpty ? owner == item.document : prior.2 == signature else { throw conflict }
            return .alreadySaved(document: owner)
        }

        let destination = try db.query("""
            SELECT doc,trashed FROM pages JOIN library USING(doc) WHERE pages.id=?
            """, [key]) {
                (UUID(uuidString: String(cString: sqlite3_column_text($0, 0))), sqlite3_column_int($0, 1) != 0)
            }.first
        let owner = destination?.0 ?? item.document
        if owner != item.document {
            // A coincident page UUID from another library is insufficient.
            guard try Self.detachedPageIDs(in: db, document: item.document).contains(item.page.id) else {
                throw InvalidQueuedInk("页面不在本文档中")
            }
            if destination?.1 == true { return .trashed }
        }
        if let existing = try db.query("""
            SELECT s.page,s.payload FROM stroke_order o LEFT JOIN strokes s ON s.id=o.stroke WHERE o.stroke=?
            """, [stroke], read: {
                (sqlite3_column_text($0, 0).map { String(cString: $0) }, Database.data($0, 1))
            }).first {
            guard existing.0 == item.page.id.uuidString,
                  try decoder.decode(Stroke.self, from: existing.1) == item.stroke else { throw conflict }
            return .alreadySaved(document: owner)
        }
        guard try db.query("""
            SELECT 1 FROM pages WHERE id=?1 UNION ALL SELECT 1 FROM text_boxes WHERE id=?1
            UNION ALL SELECT 1 FROM page_shapes WHERE id=?1 UNION ALL SELECT 1 FROM page_images WHERE id=?1
            LIMIT 1
            """, [stroke], read: { _ in true }).isEmpty else { throw conflict }

        // Validate before creating a page. Use a blank descriptor to check
        // geometry without requiring the deleted page's PDF or annotations.
        let captured = NotePage(id: item.page.id, mapping: item.page.mapping, sourceIndex: nil,
                                originalMapping: item.page.originalMapping, retainedCrop: item.page.retainedCrop)
        let paper = Notebook(id: owner, title: "Ink", sourceHash: nil, pages: [captured])
        let note = try notebook(owner)
        let target: NotePage
        do {
            var validation = try DocumentValidation(paper, images: [:])
            try validation.validate(.ink(item.stroke), on: captured)
        } catch { throw InvalidQueuedInk("笔迹记录无效") }
        if let page = note.pages.first(where: { $0.id == item.page.id }) {
            target = page
        } else {
            guard destination == nil else { throw InvalidQueuedInk("页面不在本文档中") }
            let deleted = try loadMergeState(for: owner)?.tombstones[item.page.id.uuidString]
            if let deleted {
                guard deleted.page.physicalMapping == captured.physicalMapping else {
                    throw InvalidQueuedInk("笔迹目标页的原始坐标系已改变")
                }
            } else if try !Self.detachedPageIDs(in: db, document: owner).contains(item.page.id) {
                throw InvalidQueuedInk("页面不在本文档中")
            }
            target = try inkRecoveryPage(for: captured, in: note)
        }
        let placed: Stroke
        do { placed = try placedInk(item, on: target) }
        catch { throw InvalidQueuedInk(error.localizedDescription) }
        guard try encoder.encode(placed).count <= NativePackage.maxPage else {
            throw InvalidQueuedInk("单页笔记数据超过 128 MiB")
        }
        if let run, run.owner != owner || run.page != target.id { throw InvalidQueuedInk("页面不在本文档中") }
        try insert(placed, on: target.id, time: time, queuedReceipt: signature, deferStructure: run != nil)
        return .saved(document: owner, page: target.id, recovered: target.id != item.page.id,
                      audioDropped: item.stamp != nil && time == nil)
    }
}
