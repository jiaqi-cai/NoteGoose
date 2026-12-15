import CSQLite
import CryptoKit
import DocumentCore
import Foundation
import NativeDocumentIO

public struct NotebookVersion: Identifiable, Sendable {
    public let id:UUID
    public let label:String
    public let created:Date
    public let revision:Int
    public let pageCount:Int
}

private struct VersionHeader:Codable, Equatable {
    let document:Notebook
    let revision:Int
    let audio:[DocumentAudio]
    let cues:[AudioCue]
    let tags:[String]
    /// The ordered digests bind each historical page to its position and document metadata.
    let pages:[String]
}

extension NotebookStore {
    static func installHistorySchema(_ db:Database) throws {
        try db.run("""
            CREATE TABLE IF NOT EXISTS notebook_versions(
                id TEXT PRIMARY KEY, doc TEXT NOT NULL REFERENCES docs(id), label TEXT NOT NULL, created INTEGER NOT NULL,
                revision INTEGER NOT NULL, pageCount INTEGER NOT NULL, digest TEXT NOT NULL, metadata BLOB NOT NULL)
            """)
        try db.run("CREATE INDEX IF NOT EXISTS notebook_versions_by_doc ON notebook_versions(doc,created DESC)")
        try db.run("CREATE TABLE IF NOT EXISTS version_payloads(hash TEXT PRIMARY KEY,content BLOB NOT NULL)")
        try db.run("""
            CREATE TABLE IF NOT EXISTS version_pages(
                version TEXT NOT NULL REFERENCES notebook_versions(id) ON DELETE CASCADE,
                position INTEGER NOT NULL, hash TEXT NOT NULL REFERENCES version_payloads(hash),PRIMARY KEY(version,position))
            """)
        try db.run("""
            CREATE TABLE IF NOT EXISTS version_assets(
                version TEXT NOT NULL REFERENCES notebook_versions(id) ON DELETE CASCADE,
                kind TEXT NOT NULL,hash TEXT NOT NULL,PRIMARY KEY(version,kind,hash))
            """)
    }

    public func versions(of document:UUID) throws -> [NotebookVersion] {
        try db.query("SELECT id,label,created,revision,pageCount FROM notebook_versions WHERE doc=? ORDER BY created DESC,rowid DESC",[.text(document.uuidString)]) { row in
            guard let id = UUID(uuidString:String(cString:sqlite3_column_text(row,0))) else { throw NoteError.invalid("版本身份损坏") }
            return NotebookVersion(id:id,label:String(cString:sqlite3_column_text(row,1)),
                created:Date(timeIntervalSince1970:Double(sqlite3_column_int64(row,2))/1000),
                revision:Int(sqlite3_column_int64(row,3)),pageCount:Int(sqlite3_column_int64(row,4)))
        }
    }

    private static func digest(_ data:Data) -> String {
        SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
    }

    private static func versionAssets(_ book:Notebook,images:Set<String>,audio:[DocumentAudio]) -> [String:Set<String>] {
        var pdf = Set(book.pages.compactMap(book.hash(for:)))
        if let primary = book.sourceHash { pdf.insert(primary) }
        return ["pdf":pdf,"image":images,"audio":Set(audio.map { $0.resource.hash })]
    }

    @discardableResult public nonisolated func createVersion(of document:UUID,label:String) async throws -> UUID {
        let name = label.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty,!name.contains("\0") else { throw NoteError.invalid("请输入版本名称") }
        let captured = try await snapshot(document)
        let images = Set(captured.pages.flatMap { $0.images.map { $0.resource.hash } })
        let required = Self.versionAssets(captured.document,images:images,audio:captured.audio)
        try await Task.detached {
            for (kind,hashes) in required {
                for hash in hashes {
                    try Task.checkCancellation()
                    guard NativePackage.validHash(hash) else { throw NoteError.invalid("版本资源标识无效") }
                    let file:URL
                    switch kind {
                    case "pdf": file = self.asset(hash)
                    case "image": file = self.imageURL(hash)
                    case "audio": file = self.audioURL(hash)
                    default: throw NoteError.invalid("版本资源类型无效")
                    }
                    guard try Self.hash(file) == hash else { throw NoteError.invalid("笔记原件或附件损坏，请先恢复资源") }
                }
            }
        }.value
        return try await persistVersion(captured,name:name,assets:required)
    }

    private func persistVersion(_ captured:DocumentSnapshot,name:String,assets:[String:Set<String>]) throws -> UUID {
        try db.transaction {
            let pages = try captured.pages.map { try retainVersionPage(encoder.encode($0)) }
            return try recordVersion(captured.document,revision:captured.revision,audio:captured.audio,cues:captured.cues,
                                     tags:captured.tags,pageHashes:pages,name:name,assets:assets)
        }
    }

    func retainVersionPage(_ bytes:Data) throws -> String {
        try Task.checkCancellation()
        let hash = Self.digest(bytes)
        try db.run("INSERT OR IGNORE INTO version_payloads(hash,content) VALUES(?,?)",[.text(hash),.blob(bytes)])
        return hash
    }

    /// Keep the entire displaced branch, including images and audio. The merge
    /// transaction owns the history rows. A replay must not duplicate them.
    func recordMergeVersion(_ branch: DocumentSnapshot) throws {
        let name = String(localized: "同步前的笔迹")
        let pages = try branch.pages.map { try retainVersionPage(encoder.encode($0)) }
        let header = VersionHeader(document: branch.document, revision: branch.revision, audio: branch.audio,
                                   cues: branch.cues, tags: branch.tags, pages: pages)
        let existing = try db.query("""
            SELECT metadata FROM notebook_versions WHERE doc=? AND label=? AND revision=? AND pageCount=?
            """, [.text(branch.document.id.uuidString), .text(name), .int(Int64(branch.revision)), .int(Int64(pages.count))]) {
                try decoder.decode(VersionHeader.self, from: Database.data($0)) == header
            }
        guard !existing.contains(true) else { return }
        let images = Set(branch.pages.flatMap { $0.images.map(\.resource.hash) })
        _ = try recordVersion(branch.document, revision: branch.revision, audio: branch.audio, cues: branch.cues,
                              tags: branch.tags, pageHashes: pages, name: name,
                              assets: Self.versionAssets(branch.document, images: images, audio: branch.audio))
    }

    /// The caller owns the transaction publishing the version, ordered page hashes and resource references.
    func recordVersion(_ document:Notebook,revision:Int,audio:[DocumentAudio],cues:[AudioCue],tags:[String],
                       pageHashes:[String],name:String,assets:[String:Set<String>]) throws -> UUID {
        let id = UUID(), key = Value.text(id.uuidString)
        guard try db.query("SELECT 1 FROM library WHERE doc=? AND trashed=0",[.text(document.id.uuidString)],read:{ _ in true }).first == true else {
            throw NoteError.invalid("这本笔记已移入回收站")
        }
        let header = VersionHeader(document:document,revision:revision,audio:audio,cues:cues,tags:tags,pages:pageHashes)
        let bytes = try encoder.encode(header)
        try db.run("INSERT INTO notebook_versions(id,doc,label,created,revision,pageCount,digest,metadata) VALUES(?,?,?,?,?,?,?,?)",
                   [key,.text(document.id.uuidString),.text(name),.int(Int64(Date().timeIntervalSince1970*1000)),
                    .int(Int64(revision)),.int(Int64(pageHashes.count)),.text(Self.digest(bytes)),.blob(bytes)])
        for (index,hash) in pageHashes.enumerated() {
            try db.run("INSERT INTO version_pages(version,position,hash) VALUES(?,?,?)",[key,.int(Int64(index)),.text(hash)])
        }
        for (kind,hashes) in assets {
            for hash in hashes { try db.run("INSERT INTO version_assets(version,kind,hash) VALUES(?,?,?)",[key,.text(kind),.text(hash)]) }
        }
        return id
    }

    public func deleteVersion(_ id:UUID,of document:UUID) throws {
        try db.transaction {
            try db.run("DELETE FROM notebook_versions WHERE id=? AND doc=?",[.text(id.uuidString),.text(document.uuidString)])
            guard try db.query("SELECT changes()",read:{ sqlite3_column_int($0,0) }).first == 1 else { throw NoteError.invalid("版本已不存在") }
            try db.run("DELETE FROM version_payloads WHERE hash NOT IN (SELECT hash FROM version_pages)")
        }
    }

    // Restore can inspect one version page at a time without retaining all
    // its decoded strokes. Opening a version collects the same verified rows.
    private static func readVersion(_ id:UUID,of document:UUID,db:Database,
                                    images:[String:ImageResource]? = nil,
                                    visit:(CommittedPage)->Void) throws -> VersionHeader {
        let key = Value.text(id.uuidString), decoder = PropertyListDecoder()
        guard let header = try db.query("SELECT metadata,digest,revision,pageCount FROM notebook_versions WHERE id=? AND doc=?",[key,.text(document.uuidString)],read:{ row in
            let bytes = Database.data(row)
            guard digest(bytes) == String(cString:sqlite3_column_text(row,1)) else { throw NoteError.invalid("版本目录校验和不符") }
            let header = try decoder.decode(VersionHeader.self,from:bytes)
            guard header.document.id == document,(0..<Int.max).contains(header.revision),
                  header.revision == sqlite3_column_int64(row,2),
                  header.document.pages.count == sqlite3_column_int64(row,3),!header.pages.isEmpty else { throw NoteError.invalid("版本目录引用不一致") }
            return header
        }).first else { throw NoteError.invalid("找不到此版本") }
        var index = 0
        var validation = try images.map { try DocumentValidation(header.document,images:$0) }
        var imageHashes = Set<String>()
        _ = try db.query("""
            SELECT p.position,p.hash,b.content FROM version_pages p JOIN version_payloads b ON p.hash=b.hash
            WHERE p.version=? ORDER BY p.position
            """,[key]) { row in
            try Task.checkCancellation()
            let hash = String(cString:sqlite3_column_text(row,1)), bytes = Database.data(row,2)
            guard header.pages.indices.contains(index),header.document.pages.indices.contains(index),
                  index == sqlite3_column_int64(row,0),hash == header.pages[index],hash == digest(bytes) else { throw NoteError.invalid("历史页校验失败") }
            let page = try decoder.decode(CommittedPage.self,from:bytes)
            guard page.page == header.document.pages[index] else { throw NoteError.invalid("历史页归属不符") }
            try validation?.validate(page)
            imageHashes.formUnion(page.images.map { $0.resource.hash })
            visit(page)
            index += 1
        }
        guard index == header.pages.count,index == header.document.pages.count else { throw NoteError.invalid("历史版本缺页") }
        let declared = try db.query("SELECT kind,hash FROM version_assets WHERE version=?",[key]) {
            String(cString:sqlite3_column_text($0,0))+"/"+String(cString:sqlite3_column_text($0,1))
        }
        let required = versionAssets(header.document,images:imageHashes,audio:header.audio).flatMap { kind,hashes in hashes.map { kind+"/"+$0 } }
        guard Set(declared) == Set(required) else { throw NoteError.invalid("版本资源清单与内容不符") }
        return header
    }

    static func validateHistory(in database:Database,images:[String:ImageResource]) throws {
        let versions = try database.query("SELECT id,doc FROM notebook_versions") { row in
            guard let id = UUID(uuidString:String(cString:sqlite3_column_text(row,0))),
                  let doc = UUID(uuidString:String(cString:sqlite3_column_text(row,1))) else { throw NoteError.invalid("历史版本身份损坏") }
            return (id,doc)
        }
        for (id,doc) in versions { _ = try readVersion(id,of:doc,db:database,images:images) { _ in } }
    }

    public func versionSnapshot(_ id:UUID,of document:UUID) throws -> DocumentSnapshot {
        try db.transaction(write:false) {
            var pages = [CommittedPage]()
            let header = try Self.readVersion(id,of:document,db:db) { pages.append($0) }
            return DocumentSnapshot(document:header.document,revision:header.revision,pages:pages,
                                    audio:header.audio,cues:header.cues,tags:header.tags)
        }
    }

    public nonisolated func restoreVersion(_ id:UUID,of document:UUID,folder:UUID?,title:String,
                                           inspectPDF:@escaping @Sendable (URL)throws->[NotePage]) async throws -> Notebook {
        let saved = try await versionSnapshot(id,of:document)
        return try await Task.detached {
            let dir = try NativePackage.directory()
            defer { try? FileManager.default.removeItem(at:dir) }
            let file = dir.appendingPathComponent("version.ngexport")
            try NativePackage.write(saved,pdf:self.asset,image:self.imageURL,audio:self.audioURL,to:file)
            return try await self.importNative(file,folder:folder,copyIfPresent:true,copyTitle:title,inspectPDF:inspectPDF)
        }.value
    }
}

public struct VersionComparison: Sendable {
    /// Page-space marks on the two saved appearances. Only common objects
    /// whose relative stacking actually changes can have a layer difference.
    public struct ObjectChange: Identifiable, Sendable {
        public let id: LayerRef
        public let before,after: PageBox?
    }

    private static func objectChanges(_ first:CommittedPage,_ second:CommittedPage) -> [ObjectChange] {
        func objects(_ row:CommittedPage) -> [PageObject] {
            PageContent(strokes:row.strokes,textBoxes:row.textBoxes,images:row.images,shapes:row.shapes,layerOrder:row.layerOrder).objects
        }
        let old = objects(first), new = objects(second)
        let oldIndices = Dictionary(uniqueKeysWithValues:old.enumerated().map { ($1.ref,$0) })
        let retained = new.compactMap { oldIndices[$0.ref] }
        var reordered = Set<Int>()
        var highest = -1
        for index in retained {
            if index < highest { reordered.insert(index) }
            highest = max(highest,index)
        }
        var lowest = old.count
        for index in retained.reversed() {
            if index > lowest { reordered.insert(index) }
            lowest = min(lowest,index)
        }
        let changedLocks = (first.lockedRefs ?? []).symmetricDifference(second.lockedRefs ?? [])
        var changes = [ObjectChange]()
        for object in new {
            if let i = oldIndices[object.ref] {
                if object != old[i] || reordered.contains(i) || changedLocks.contains(object.ref) {
                    changes.append(ObjectChange(id:object.ref,before:old[i].visualBounds,after:object.visualBounds))
                }
            } else { changes.append(ObjectChange(id:object.ref,before:nil,after:object.visualBounds)) }
        }
        let currentRefs = Set(new.map(\.ref))
        for object in old where !currentRefs.contains(object.ref) {
            changes.append(ObjectChange(id:object.ref,before:object.visualBounds,after:nil))
        }
        return changes
    }

    public struct Change: Identifiable, Sendable {
        public let id:UUID
        public let before,after:Int?
        public let moved,edited:Bool
        public let objects:[ObjectChange]
    }
    public let saved,current:DocumentSnapshot
    public let changes:[Change]
    public let metadataChanged:Bool

    init(saved:DocumentSnapshot,current:DocumentSnapshot) {
        self.saved = saved
        self.current = current
        let oldIDs = saved.pages.map { $0.page.id }, newIDs = current.pages.map { $0.page.id }
        let old = Dictionary(uniqueKeysWithValues:zip(oldIDs,oldIDs.indices))
        let new = Dictionary(uniqueKeysWithValues:zip(newIDs,newIDs.indices))
        let moves = Set(newIDs.difference(from:oldIDs).inferringMoves().compactMap { change -> UUID? in
            if case .insert(_,let id,.some) = change { return id }
            return nil
        })
        changes = (newIDs + oldIDs.filter { new[$0] == nil }).compactMap { id in
            let a = old[id], b = new[id]
            let edited:Bool
            if let a,let b { edited = saved.pages[a] != current.pages[b] } else { edited = false }
            guard a == nil || b == nil || edited || moves.contains(id) else { return nil }
            var objects = [ObjectChange]()
            if edited,let a,let b { objects = Self.objectChanges(saved.pages[a],current.pages[b]) }
            return Change(id:id,before:a,after:b,moved:moves.contains(id),edited:edited,objects:objects)
        }
        metadataChanged = saved.document.title != current.document.title || saved.document.coverPageID != current.document.coverPageID ||
            saved.document.sourceHash != current.document.sourceHash || saved.document.contents != current.document.contents ||
            saved.audio != current.audio || saved.cues != current.cues || Set(saved.tags) != Set(current.tags)
    }
}

extension NotebookStore {
    public func compareVersion(_ id:UUID,of document:UUID) throws -> VersionComparison {
        let saved = try versionSnapshot(id,of:document)
        try Task.checkCancellation()
        return VersionComparison(saved:saved,current:try snapshot(document))
    }
}
