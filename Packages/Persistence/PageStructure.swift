// SPDX-License-Identifier: MPL-2.0
import CSQLite
import CryptoKit
import DocumentCore
import Foundation
import NativeDocumentIO

public struct SyncBlockedError: LocalizedError, Equatable, Sendable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
    public var errorDescription: String? { reason }
}

/// The document clock and per-page metadata are committed alongside the
/// notebook. PageStructureMerge.swift defines the merge policy.
struct StructureClock: Codable, Equatable {
    var values: [String: Int]
    init(_ values: [String: Int] = [:]) { self.values = values }
    subscript(replica: String) -> Int {
        get { values[replica] ?? 0 }
        set { values[replica] = newValue }
    }
    @discardableResult
    mutating func bump(_ replica: String) -> Int {
        let next = self[replica] + 1
        self[replica] = next
        return next
    }
}

struct StructureContentStamp: Codable, Equatable {
    var clock: StructureClock
    var hash: String
}

struct StructureResource: Codable, Equatable, Hashable {
    var kind: String
    var hash: String
}

struct StructurePageEntry: Codable, Equatable {
    var id: UUID
    var page: NotePage
    var order: String
    var contentHash: String
    var resources: [StructureResource]
    var clock: StructureClock
}

struct StructureTombstone: Codable, Equatable {
    var pageID: UUID
    var page: NotePage
    var order: String
    var contentHash: String
    var recovery: CommittedPage
    var resources: [StructureResource]
    var deletedAtRevision: Int
    var deletedAtClock: StructureClock
}

struct PageStructureArchive: Codable, Equatable {
    var format: Int
    var document: UUID
    var revision: Int
    var clock: StructureClock
    var pages: [StructurePageEntry]
    var tombstones: [StructureTombstone]
    var state: SyncDocumentState? = nil
}

struct PendingSnapshot: Codable, Equatable {
    var document: Notebook
    var revision: Int
    var pages: [CommittedPage]
    var audio: [DocumentAudio]
    var cues: [AudioCue]
    var tags: [String]
    var structureData: Data
    var inkClockPages: [String: Data]
    var readingPosition: ReadingPosition?
}

struct PendingTarget: Codable, Equatable {
    var document: UUID
    var writer: UUID
    var baseDigest: Data
    var targetDigest: Data
    var targetRevision: Int
    var structureHash: String
    var inkClock: Data?
    var changed: [UUID]
    // Early v33 builds stored the entire notebook inline. Keep these decodable
    // until the interrupted publication has been acknowledged.
    var snapshot: PendingSnapshot? = nil
    var stage: UUID? = nil
}

private struct StructurePageContent: Codable {
    var strokes: [Stroke]
    var textBoxes: [TextBox]
    var images: [PageImage]
    var shapes: [PageShape]
    var layerOrder: [LayerRef]
    var lockedRefs: [LayerRef]
}

extension NotebookStore {
    private var structureEncoder: PropertyListEncoder {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return encoder
    }

    static func installStructureSchema(_ db: Database) throws {
        try db.run("""
            CREATE TABLE IF NOT EXISTS doc_sync(
                doc TEXT PRIMARY KEY REFERENCES docs(id) ON DELETE CASCADE,
                replica TEXT NOT NULL,
                clock BLOB NOT NULL,
                tombstones BLOB NOT NULL,
                metadata BLOB NOT NULL,
                pending BLOB)
            """)
        try db.run("""
            CREATE TABLE IF NOT EXISTS page_sync(
                page TEXT PRIMARY KEY REFERENCES pages(id) ON DELETE CASCADE,
                geometry BLOB NOT NULL,
                content BLOB NOT NULL,
                ordering BLOB NOT NULL)
            """)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let emptyClock = try encoder.encode(StructureClock())
        let emptyStamp = try encoder.encode(StructureContentStamp(clock: StructureClock(), hash: ""))
        let docs = try db.query("SELECT id FROM docs") { String(cString: sqlite3_column_text($0,0)) }
        for doc in docs {
            try db.run("""
                INSERT OR IGNORE INTO doc_sync(doc,replica,clock,tombstones,metadata,pending)
                VALUES(?,?,?,?,?,NULL)
                """, [.text(doc), .text(UUID().uuidString), .blob(emptyClock),
                      .blob(Data()), .blob(Data())])
        }
        let pages = try db.query("SELECT id FROM pages") { String(cString: sqlite3_column_text($0,0)) }
        for page in pages {
            try db.run("""
                INSERT OR IGNORE INTO page_sync(page,geometry,content,ordering)
                VALUES(?,?,?,?)
                """, [.text(page), .blob(Data()), .blob(emptyStamp), .blob(Data())])
        }
    }

    func structureClock(for document: UUID) throws -> StructureClock {
        guard let data = try db.query("SELECT clock FROM doc_sync WHERE doc=?",
                                      [.text(document.uuidString)],
                                      read: { Database.data($0) }).first else { return StructureClock() }
        return data.isEmpty ? StructureClock() : try decoder.decode(StructureClock.self, from: data)
    }

    func structureReplica(for document: UUID) throws -> String? {
        try db.query("SELECT replica FROM doc_sync WHERE doc=?",
                     [.text(document.uuidString)],
                     read: { String(cString: sqlite3_column_text($0,0)) }).first
    }

    func ensureStructureRows(document: UUID, pages: [UUID]) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let emptyClock = try encoder.encode(StructureClock())
        let emptyStamp = try encoder.encode(StructureContentStamp(clock: StructureClock(), hash: ""))
        try db.run("""
            INSERT OR IGNORE INTO doc_sync(doc,replica,clock,tombstones,metadata,pending)
            VALUES(?,?,?,?,?,NULL)
            """, [.text(document.uuidString), .text(UUID().uuidString), .blob(emptyClock),
                  .blob(Data()), .blob(Data())])
        for page in pages {
            try db.run("""
                INSERT OR IGNORE INTO page_sync(page,geometry,content,ordering)
                VALUES(?,?,?,?)
                """, [.text(page.uuidString), .blob(Data()), .blob(emptyStamp), .blob(Data())])
        }
    }

    func structureContentHash(_ page: CommittedPage) throws -> String {
        let content = StructurePageContent(
            strokes: page.strokes,
            textBoxes: page.textBoxes,
            images: page.images,
            shapes: page.shapes,
            layerOrder: page.layerOrder,
            lockedRefs: Array(page.lockedRefs ?? []).sorted {
                $0.kind.rawValue == $1.kind.rawValue ? $0.id.uuidString < $1.id.uuidString : $0.kind.rawValue < $1.kind.rawValue
            })
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(content)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func structureResources(for page: NotePage, content: CommittedPage, document: UUID) throws -> [StructureResource] {
        var resources = Set<StructureResource>()
        let note = try notebook(document)
        if page.sourceIndex != nil {
            if let hash = page.assetHash ?? note.sourceHash {
                resources.insert(StructureResource(kind: "pdf", hash: hash))
            }
        } else if let hash = page.assetHash {
            resources.insert(StructureResource(kind: "pdf", hash: hash))
        }
        for image in content.images {
            resources.insert(StructureResource(kind: "image", hash: image.resource.hash))
        }
        for clip in try audioClips(in: document) {
            for cue in try audioCues(for: clip.id) where cue.page == page.id {
                resources.insert(StructureResource(kind: "audio", hash: clip.resource.hash))
            }
        }
        return resources.sorted { $0.kind == $1.kind ? $0.hash < $1.hash : $0.kind < $1.kind }
    }

    private func structureOrderString(_ index: Int) -> String {
        String(format: "%08d", index)
    }

    func loadMergeState(for document: UUID) throws -> SyncDocumentState? {
        guard let data = try db.query("SELECT metadata FROM doc_sync WHERE doc=?",
                                      [.text(document.uuidString)],
                                      read: { Database.data($0) }).first, !data.isEmpty else { return nil }
        return try decoder.decode(SyncDocumentState.self, from: data)
    }

    func saveMergeState(_ state: SyncDocumentState, for document: UUID) throws {
        try ensureStructureRows(document: document, pages: [])
        let tombstones = state.tombstones.values.sorted { $0.pageID.uuidString < $1.pageID.uuidString }
        try db.run("UPDATE doc_sync SET metadata=?,clock=?,tombstones=? WHERE doc=?",
                   [.blob(try encoder.encode(state)),
                    .blob(try encoder.encode(StructureClock(state.clock.values))),
                    .blob(try encoder.encode(tombstones)),
                    .text(document.uuidString)])
    }

    private func initialOrderKey(_ index: Int) -> SyncOrderKey {
        SyncOrderKey(fraction: [5], path: [structureOrderString(index)])
    }

    func ensureMergeState(for document: UUID, note: Notebook? = nil, advanceClock: Bool = true,
                          persist: Bool = true) throws -> SyncDocumentState {
        if let existing = try loadMergeState(for: document) { return existing }
        let resolvedNote: Notebook
        if let note { resolvedNote = note } else { resolvedNote = try notebook(document) }
        let replica = try structureReplica(for: document) ?? UUID().uuidString
        var clock = SyncVersionVector(try structureClock(for: document).values)
        var state = SyncDocumentState(document: document)
        for (index, page) in resolvedNote.pages.enumerated() {
            let seq: Int
            if advanceClock {
                seq = clock.bump(replica)
            } else {
                seq = max(1, clock[replica])
            }
            let dot = SyncDot(replica: replica, seq: seq)
            let content = try committedPage(page)
            let hash = try structureContentHash(content)
            let context = SyncVersionVector(clock.values)
            var record = SyncPageState()
            record.visibility.write(.live, dot: dot, context: context)
            record.geometry.write(page, dot: dot, context: context)
            record.content.write(hash, dot: dot, context: context)
            record.order.write(initialOrderKey(index), dot: dot, context: context)
            record.receivedContent.write(hash, dot: dot, context: context)
            state.pages[page.id.uuidString] = record
        }
        state.clock = clock
        let tombstoneData = try db.query("SELECT tombstones FROM doc_sync WHERE doc=?",
                                         [.text(document.uuidString)],
                                         read: { Database.data($0) }).first ?? Data()
        if !tombstoneData.isEmpty {
            let tombstones = try decoder.decode([StructureTombstone].self, from: tombstoneData)
            for tombstone in tombstones { state.tombstones[tombstone.pageID.uuidString] = tombstone }
        }
        if persist { try saveMergeState(state, for: document) }
        return state
    }

    func mergeState(for document: UUID) throws -> SyncDocumentState {
        try ensureMergeState(for: document)
    }

    private static func lcs(_ a: [String], _ b: [String]) -> Set<String> {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var result = Set<String>()
        var i = 0, j = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] {
                result.insert(a[i]); i += 1; j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return result
    }

    private func orderKeysForEdit(before: Notebook, after: Notebook, state: SyncDocumentState,
                                  idPrefix: String, movedTargets: Set<UUID>) -> [String: SyncOrderKey] {
        let beforeIDs = before.pages.map(\.id.uuidString)
        let afterIDs = after.pages.map(\.id.uuidString)
        let beforeCommon = beforeIDs.filter { afterIDs.contains($0) }
        let afterCommon = afterIDs.filter { beforeIDs.contains($0) }
        let stable = Self.lcs(beforeCommon, afterCommon)
        let beforeSet = Set(beforeIDs)
        let movedKeys = Set(movedTargets.map(\.uuidString))
        let needsNew = afterIDs.filter { key in
            if !beforeSet.contains(key) { return true }
            if movedKeys.contains(key) { return true }
            if state.pages[key]?.order.display == nil { return true }
            return movedKeys.isEmpty && !stable.contains(key)
        }
        let needsNewSet = Set(needsNew)
        func existingKey(_ key: String) -> SyncOrderKey? {
            guard !needsNewSet.contains(key) else { return nil }
            return state.pages[key]?.order.display
        }
        var result = [String: SyncOrderKey]()
        for (index, key) in afterIDs.enumerated() {
            if let old = existingKey(key) {
                result[key] = old
                continue
            }
            let left = index > 0 ? result[afterIDs[index - 1]] : nil
            var right: SyncOrderKey?
            if index + 1 < afterIDs.count {
                for next in afterIDs[(index + 1)...] {
                    if let value = existingKey(next) { right = value; break }
                }
            }
            result[key] = SyncOrderKey.between(left, right, id: "\(idPrefix):\(key)")
        }
        return result
    }

    private func updateMergeStateAfterEdit(document: UUID, before: Notebook, after: Notebook,
                                          movedTargets: Set<UUID>) throws {
        var state = try ensureMergeState(for: document, note: before, advanceClock: false)
        let clock = try structureClock(for: document)
        let replica = try structureReplica(for: document) ?? ""
        let seq = clock[replica]
        let dot = SyncDot(replica: replica, seq: seq)
        let context = SyncVersionVector(clock.values)
        state.clock = context
        let orderKeys = orderKeysForEdit(before: before, after: after, state: state,
                                         idPrefix: "\(replica)#\(seq)", movedTargets: movedTargets)
        let beforeIDs = Set(before.pages.map(\.id.uuidString))
        let afterIDs = Set(after.pages.map(\.id.uuidString))

        for page in after.pages {
            let key = page.id.uuidString
            let content = try committedPage(page)
            let hash = try structureContentHash(content)
            if var record = state.pages[key] {
                var touched = false
                if record.content.display != hash {
                    record.content.write(hash, dot: dot, context: context)
                    record.receivedContent.write(hash, dot: dot, context: context)
                    touched = true
                }
                if record.geometry.display != page {
                    record.geometry.write(page, dot: dot, context: context)
                    touched = true
                }
                if let order = orderKeys[key], record.order.display != order {
                    record.order.write(order, dot: dot, context: context)
                    touched = true
                }
                if touched {
                    record.visibility.write(.live, dot: dot, context: context)
                }
                state.pages[key] = record
            } else {
                var record = SyncPageState()
                record.visibility.write(.live, dot: dot, context: context)
                record.geometry.write(page, dot: dot, context: context)
                record.content.write(hash, dot: dot, context: context)
                record.order.write(orderKeys[key]!, dot: dot, context: context)
                record.receivedContent.write(hash, dot: dot, context: context)
                state.pages[key] = record
            }
        }
        for key in beforeIDs where !afterIDs.contains(key) {
            guard var record = state.pages[key] else { continue }
            record.visibility.write(.deleted, dot: dot, context: context)
            state.pages[key] = record
        }
        let tombstoneData = try db.query("SELECT tombstones FROM doc_sync WHERE doc=?",
                                         [.text(document.uuidString)],
                                         read: { Database.data($0) }).first ?? Data()
        if !tombstoneData.isEmpty {
            let tombstones = try decoder.decode([StructureTombstone].self, from: tombstoneData)
            for tombstone in tombstones { state.tombstones[tombstone.pageID.uuidString] = tombstone }
        }
        try saveMergeState(state, for: document)
    }

    private func updateMergeStateStroke(document: UUID, page: NotePage) throws {
        var state = try ensureMergeState(for: document, advanceClock: false)
        let clock = try structureClock(for: document)
        let replica = try structureReplica(for: document) ?? ""
        let dot = SyncDot(replica: replica, seq: clock[replica])
        let context = SyncVersionVector(clock.values)
        state.clock = context
        let key = page.id.uuidString
        let hash = try structureContentHash(try committedPage(page))
        var record = state.pages[key] ?? SyncPageState()
        record.visibility.write(.live, dot: dot, context: context)
        record.content.write(hash, dot: dot, context: context)
        record.receivedContent.write(hash, dot: dot, context: context)
        if record.geometry.display == nil { record.geometry.write(page, dot: dot, context: context) }
        if record.order.display == nil {
            let index = (try notebook(document).pages.firstIndex { $0.id == page.id }) ?? 0
            record.order.write(initialOrderKey(index), dot: dot, context: context)
        }
        state.pages[key] = record
        try saveMergeState(state, for: document)
    }

    func structureArchive(for document: UUID) throws -> PageStructureArchive {
        try ensureStructureRows(document: document, pages: [])
        let note = try notebook(document)
        let clock = try structureClock(for: document)
        let revision = try self.revision(document)
        let tombstoneData = try db.query("SELECT tombstones FROM doc_sync WHERE doc=?",
                                         [.text(document.uuidString)],
                                         read: { Database.data($0) }).first ?? Data()
        let tombstones: [StructureTombstone] = tombstoneData.isEmpty ? [] :
            try decoder.decode([StructureTombstone].self, from: tombstoneData)

        var entries = [StructurePageEntry]()
        for (index, page) in note.pages.enumerated() {
            let content = try committedPage(page)
            let hash = try structureContentHash(content)
            let stored = try db.query("""
                SELECT geometry,content,ordering FROM page_sync WHERE page=?
                """, [.text(page.id.uuidString)], read: { row in
                    (Database.data(row,0), Database.data(row,1), Database.data(row,2))
                }).first
            var contentData = try structureEncoder.encode(StructureContentStamp(clock: clock, hash: hash))
            var ordering = Data(structureOrderString(index).utf8)
            if let stored {
                if !stored.1.isEmpty { contentData = stored.1 }
                if !stored.2.isEmpty { ordering = stored.2 }
            }
            let pageClock = (try? decoder.decode(StructureContentStamp.self, from: contentData))?.clock ?? clock
            let resources = try structureResources(for: page, content: content, document: document)
            entries.append(StructurePageEntry(id: page.id, page: page,
                                              order: String(data: ordering, encoding: .utf8) ?? structureOrderString(index),
                                              contentHash: hash, resources: resources, clock: pageClock))
        }
        return PageStructureArchive(format: 1, document: document, revision: revision,
                                    clock: clock, pages: entries, tombstones: tombstones,
                                    state: try ensureMergeState(for: document, note: note))
    }

    func structureArchiveData(for document: UUID) throws -> Data {
        let data = try structureEncoder.encode(try structureArchive(for: document))
        guard data.count <= NativePackage.maxPage else {
            throw SyncBlockedError("页面结构归档超过单对象大小上限")
        }
        return data
    }

    func hasPending(for document: UUID) throws -> Bool {
        try db.query("SELECT pending IS NOT NULL FROM doc_sync WHERE doc=?", [.text(document.uuidString)],
                     read: { sqlite3_column_int($0, 0) != 0 }).first == true
    }

    func loadPending(for document: UUID) throws -> PendingTarget? {
        guard let data = try db.query("SELECT pending FROM doc_sync WHERE doc=?",
                                      [.text(document.uuidString)],
                                      read: { Database.data($0) }).first, !data.isEmpty else { return nil }
        return try decoder.decode(PendingTarget.self, from: data)
    }

    func savePending(_ pending: PendingTarget, for document: UUID) throws {
        try ensureStructureRows(document: document, pages: [])
        try db.run("UPDATE doc_sync SET pending=? WHERE doc=?",
                   [.blob(try encoder.encode(pending)), .text(document.uuidString)])
    }

    @discardableResult
    func clearPending(for document: UUID, expectedDigest: Data) throws -> Bool {
        // Re-encoding a decoded Set or Dictionary may produce different bytes.
        guard let blob = try db.query("SELECT pending FROM doc_sync WHERE doc=?", [.text(document.uuidString)],
                                      read: { Database.data($0) }).first, !blob.isEmpty,
              try decoder.decode(PendingTarget.self, from: blob).targetDigest == expectedDigest else { return false }
        try db.run("UPDATE doc_sync SET pending=NULL WHERE doc=? AND pending=?",
                   [.text(document.uuidString), .blob(blob)])
        return try db.query("SELECT changes()", read: { sqlite3_column_int($0, 0) }).first == 1
    }

    /// Reuse the verified descriptors for untouched pages on addStroke saves.
    /// Never read the database's pre-merge content for an incoming replacement.
    func projectedStructureArchive(note: Notebook, revision: Int, state: SyncDocumentState,
                                   pages: [CommittedPage], audio: [DocumentAudio], cues: [AudioCue],
                                   reusing base: PageStructureArchive? = nil,
                                   allowLegacyLocalOrder: Bool = false) throws -> PageStructureArchive {
        let clock = StructureClock(state.clock.values)
        var entries = [UUID: StructurePageEntry]()
        for entry in base?.pages ?? [] { entries[entry.id] = entry }
        let clips = Dictionary(uniqueKeysWithValues: audio.map { ($0.id, $0.resource.hash) })
        let pageCues = Dictionary(grouping: cues, by: \.page)
        for (index, content) in pages.enumerated() {
            let page = content.page
            let order: String
            if let key = state.pages[page.id.uuidString]?.order.display {
                order = key.canonical
            } else {
                // Older page transfers could omit a new page's order on the
                // receiving notebook. Only a complete local snapshot can
                // supply the same positional fallback as projectStructureRows.
                guard allowLegacyLocalOrder, pages.count == note.pages.count, note.pages[index] == page else {
                    throw NativePackage.invalid
                }
                order = structureOrderString(index)
            }
            var resources = Set(content.images.map { StructureResource(kind: "image", hash: $0.resource.hash) })
            if let hash = page.assetHash ?? note.hash(for: page) {
                resources.insert(StructureResource(kind: "pdf", hash: hash))
            }
            for cue in pageCues[page.id] ?? [] {
                guard let hash = clips[cue.time.clip] else { throw NativePackage.invalid }
                resources.insert(StructureResource(kind: "audio", hash: hash))
            }
            entries[page.id] = StructurePageEntry(id: page.id, page: page, order: order,
                contentHash: try structureContentHash(content),
                resources: resources.sorted { $0.kind == $1.kind ? $0.hash < $1.hash : $0.kind < $1.kind },
                clock: clock)
        }
        let pageEntries = try note.pages.map { page -> StructurePageEntry in
            guard let entry = entries[page.id], entry.page == page else { throw NativePackage.invalid }
            return entry
        }
        let tombstones = state.tombstones.values.sorted { $0.pageID.uuidString < $1.pageID.uuidString }
        return PageStructureArchive(format: 1, document: note.id, revision: revision, clock: clock,
                                    pages: pageEntries, tombstones: tombstones, state: state)
    }

    func structurePublicationData(for archive: PageStructureArchive, audio: [DocumentAudio]? = nil) throws -> (data: Data, resources: [(kind: String, hash: String)]) {
        let visibleAudio = Set(try (audio ?? audioClips(in: archive.document)).map { $0.resource.hash })
        let unsupported = archive.tombstones.flatMap(\.resources).contains {
            $0.kind == "audio" && !visibleAudio.contains($0.hash)
        }
        guard !unsupported else { throw SyncBlockedError("恢复分支中的音频资源暂未支持") }
        var resources = Set<StructureResource>()
        for page in archive.pages { resources.formUnion(page.resources) }
        for tombstone in archive.tombstones { resources.formUnion(tombstone.resources) }
        let list = resources.sorted { $0.kind == $1.kind ? $0.hash < $1.hash : $0.kind < $1.kind }
            .map { (kind: $0.kind, hash: $0.hash) }
        let data = try structureEncoder.encode(archive)
        guard data.count <= NativePackage.maxPage else {
            throw SyncBlockedError("页面结构归档超过单对象大小上限")
        }
        return (data, list)
    }

    /// Install the structure state carried by a v16 package into the rows
    /// created for the imported document. Caller owns the SQLite transaction.
    func installStructureArchive(_ archive: PageStructureArchive, for document: UUID) throws {
        try ensureStructureRows(document: document, pages: archive.pages.map(\.id))
        try db.run("UPDATE doc_sync SET clock=?,tombstones=? WHERE doc=?",
                   [.blob(try encoder.encode(archive.clock)),
                    .blob(try encoder.encode(archive.tombstones)),
                    .text(document.uuidString)])
        for entry in archive.pages {
            guard try db.query("SELECT 1 FROM pages WHERE id=? AND doc=?",
                               [.text(entry.id.uuidString), .text(document.uuidString)],
                               read: { _ in true }).first == true else { continue }
            let stamp = StructureContentStamp(clock: entry.clock, hash: entry.contentHash)
            try db.run("UPDATE page_sync SET geometry=?,content=?,ordering=? WHERE page=?",
                       [.blob(try structureEncoder.encode(entry.page)),
                        .blob(try encoder.encode(stamp)),
                        .blob(Data(entry.order.utf8)),
                        .text(entry.id.uuidString)])
        }
        if let state = archive.state { try saveMergeState(state, for: document) }
    }

    func structurePublication(for document: UUID) throws -> (data: Data, resources: [(kind: String, hash: String)]) {
        let archive = try structureArchive(for: document)
        return try structurePublicationData(for: archive)
    }

    /// Advance the document clock and record the page's content stamp in the
    /// same SQLite transaction as the edit.
    func bumpStructure(document: UUID, page: UUID? = nil, advances: Int = 1) throws {
        try ensureStructureRows(document: document, pages: page.map { [$0] } ?? [])
        guard let row = try db.query("SELECT replica,clock FROM doc_sync WHERE doc=?",
                                     [.text(document.uuidString)],
                                     read: { (String(cString: sqlite3_column_text($0,0)),
                                              Database.data($0,1)) }).first else {
            throw NoteError.invalid("页面同步记录缺失")
        }
        var clock = row.1.isEmpty ? StructureClock() : try decoder.decode(StructureClock.self, from: row.1)
        guard advances > 0, clock[row.0] <= Int.max - advances else { throw NativePackage.invalid }
        clock[row.0] += advances
        try db.run("UPDATE doc_sync SET clock=? WHERE doc=?",
                   [.blob(try encoder.encode(clock)), .text(document.uuidString)])
        if let page {
            let note = try notebook(document)
            guard let pageValue = note.pages.first(where: { $0.id == page }) else {
                throw NoteError.invalid("页面同步记录缺失")
            }
            let content = try committedPage(pageValue)
            let hash = try structureContentHash(content)
            let stamp = StructureContentStamp(clock: clock, hash: hash)
            try db.run("""
                UPDATE page_sync SET content=?,geometry=?,ordering=? WHERE page=?
                """, [.blob(try encoder.encode(stamp)),
                      .blob(try structureEncoder.encode(pageValue)),
                      .blob(Data(structureOrderString(note.pages.firstIndex(where: { $0.id == page }) ?? 0).utf8)),
                      .text(page.uuidString)])
            try updateMergeStateStroke(document: document, page: pageValue)
        }
    }

    func bumpStructure(page: UUID) throws {
        guard let document = try db.query("SELECT doc FROM pages WHERE id=?",
                                          [.text(page.uuidString)],
                                          read: { UUID(uuidString: String(cString: sqlite3_column_text($0,0))) }).first ?? nil else {
            return
        }
        try bumpStructure(document: document, page: page)
    }

    /// Called before a page row is cascaded away. The tombstone keeps the full
    /// recovery page and its resource list so those objects remain referenced.
    func recordStructureTombstone(document: UUID, page: NotePage) throws {
        try ensureStructureRows(document: document, pages: [])
        let note = try notebook(document)
        let content = try committedPage(page)
        let hash = try structureContentHash(content)
        let resources = try structureResources(for: page, content: content, document: document)
        let order = String(format: "%08d", note.pages.firstIndex(where: { $0.id == page.id }) ?? 0)
        let clock = try structureClock(for: document)
        let revision = try self.revision(document)
        let data = try db.query("SELECT tombstones FROM doc_sync WHERE doc=?",
                                [.text(document.uuidString)],
                                read: { Database.data($0) }).first ?? Data()
        var tombstones: [StructureTombstone] = data.isEmpty ? [] :
            try decoder.decode([StructureTombstone].self, from: data)
        tombstones.removeAll { $0.pageID == page.id }
        tombstones.append(StructureTombstone(pageID: page.id, page: page, order: order,
                                             contentHash: hash, recovery: content,
                                             resources: resources, deletedAtRevision: revision,
                                             deletedAtClock: clock))
        try db.run("UPDATE doc_sync SET tombstones=? WHERE doc=?",
                   [.blob(try encoder.encode(tombstones)), .text(document.uuidString)])
    }

    /// After every PageCommand, synchronize geometry, order and content hashes
    /// for all pages. One operation bumps the document clock once even when it
    /// changes multiple pages. Remote installation must not call this helper.
    func syncStructureAfterEdit(document: UUID, before: Notebook, after: Notebook,
                                movedTargets: Set<UUID> = []) throws {
        try ensureStructureRows(document: document, pages: after.pages.map(\.id))
        let orderChanged = before.pages.map(\.id) != after.pages.map(\.id)
        var changed = orderChanged
        var rows = [(UUID, NotePage, Data, Data, Data)]()
        for (index, page) in after.pages.enumerated() {
            let content = try committedPage(page)
            let hash = try structureContentHash(content)
            let stored = try db.query("SELECT geometry,content,ordering FROM page_sync WHERE page=?",
                                      [.text(page.id.uuidString)],
                                      read: { (Database.data($0,0), Database.data($0,1), Database.data($0,2)) }).first
            let storedHash = stored.flatMap { try? decoder.decode(StructureContentStamp.self, from: $0.1) }?.hash
            let storedGeometry = stored.flatMap { try? decoder.decode(NotePage.self, from: $0.0) }
            let storedOrder = stored.flatMap { String(data: $0.2, encoding: .utf8) }
            let order = structureOrderString(index)
            if storedHash != hash || storedGeometry != page || storedOrder != order { changed = true }
            rows.append((page.id, page,
                         try structureEncoder.encode(page),
                         try encoder.encode(StructureContentStamp(clock: try structureClock(for: document), hash: hash)),
                         Data(order.utf8)))
        }
        guard changed else { return }
        try bumpStructure(document: document, page: nil)
        let clock = try structureClock(for: document)
        for row in rows {
            let stamp = StructureContentStamp(clock: clock, hash: try {
                let content = try committedPage(row.1)
                return try structureContentHash(content)
            }())
            try db.run("UPDATE page_sync SET geometry=?,content=?,ordering=? WHERE page=?",
                       [.blob(row.2), .blob(try encoder.encode(stamp)), .blob(row.4), .text(row.0.uuidString)])
        }
        try updateMergeStateAfterEdit(document: document, before: before, after: after,
                                      movedTargets: movedTargets)
    }

    /// Rebuild the page_sync projection from a chosen merged state without
    /// advancing the clock or manufacturing a local edit event.
    func projectStructureRows(for document: UUID, state: SyncDocumentState) throws {
        let note = try notebook(document)
        try ensureStructureRows(document: document, pages: note.pages.map(\.id))
        let clock = StructureClock(state.clock.values)
        for (index, page) in note.pages.enumerated() {
            let content = try committedPage(page)
            let hash = try structureContentHash(content)
            let stamp = StructureContentStamp(clock: clock, hash: hash)
            let order = state.pages[page.id.uuidString]?.order.display?.canonical ?? structureOrderString(index)
            try db.run("UPDATE page_sync SET geometry=?,content=?,ordering=? WHERE page=?",
                       [.blob(try structureEncoder.encode(page)),
                        .blob(try encoder.encode(stamp)),
                        .blob(Data(order.utf8)),
                        .text(page.id.uuidString)])
        }
        // Deleted pages cascade through page_sync.page. Other documents keep their projections.
    }
}
