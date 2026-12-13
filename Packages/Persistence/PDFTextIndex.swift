import CSQLite
import DocumentCore
import Foundation

/// One connection per search session. The TEMP table follows this notebook while the content index is shared.
public actor PDFTextIndex {
    private let db: Database
    private let pages: [NotePage]
    private let isHandwriting: Bool
    private static let inkFile = "ink-search-v3.sqlite"
    private static let scanFile = "pdf-search-ocr-v1.sqlite"
    private static let pdfFile = "pdf-search-v1.sqlite"
    private let owner: String

    // Concurrent attempts to switch a new file to WAL can return SQLITE_BUSY
    // without invoking SQLite's busy handler. Serialize only the mode switch.
    private static let journalLock = NSLock()
    private static func open(_ file:URL?) throws -> Database {
        let db = try Database(file)
        if file != nil { try journalLock.withLock { try db.run("PRAGMA journal_mode=WAL") } }
        else { try db.run("PRAGMA temp_store=MEMORY") }
        return db
    }

    private static func clearContent(_ db:Database) throws {
        try db.run("INSERT INTO terms(terms) VALUES('delete-all')")
        for table in ["source_text","ocr_regions","hit_rects"] { try db.run("DELETE FROM "+table) }
    }

    /// Run within the same BEGIN IMMEDIATE as the snapshot replacement. Each
    /// source is shared by all documents that still select it in this index.
    private static func reconcile(_ db: Database, owner: String, removing: Bool = false) throws {
        if try db.query("SELECT 1 FROM sqlite_schema WHERE name='source_owners'", read:{ _ in true }).isEmpty {
            // Legacy indexes did not record ownership. Drop only derived rows
            // once, before any new session can register or publish results.
            try clearContent(db)
            try db.run("""
                CREATE TABLE source_owners(document TEXT NOT NULL,hash TEXT NOT NULL,source INTEGER NOT NULL,
                    PRIMARY KEY(document,hash,source)) WITHOUT ROWID
                """)
            try db.run("CREATE INDEX owners_by_source ON source_owners(hash,source)")
        }
        let obsolete = removing ? "" : """
             AND NOT EXISTS (SELECT 1 FROM selected p WHERE p.hash=source_owners.hash AND p.source=source_owners.source)
            """
        let retired = try db.query("DELETE FROM source_owners WHERE document=?"+obsolete+" RETURNING hash,source",
                                   [.text(owner)]) { (String(cString:sqlite3_column_text($0,0)),sqlite3_column_int64($0,1)) }
        if !removing {
            try db.run("INSERT OR IGNORE INTO source_owners SELECT ?,hash,source FROM selected",[.text(owner)])
        }
        // Avoid retokenizing a whole PDF when the final document is removed.
        if !retired.isEmpty, try db.query("SELECT 1 FROM source_owners LIMIT 1",read:{ _ in true }).isEmpty {
            try clearContent(db)
            return
        }
        for (hash,page) in retired {
            let ref:[Value] = [.text(hash),.int(page)]
            if try db.query("SELECT 1 FROM source_owners WHERE hash=? AND source=? LIMIT 1",ref,read:{ _ in true }).first != nil { continue }
            // FTS5 contentless tables need the original token stream to delete
            // a row. Regenerate one page at a time instead of loading a book.
            if let row = try db.query("SELECT id,body FROM source_text WHERE hash=? AND source=?",ref,read:{
                (sqlite3_column_int64($0,0),String(decoding:Database.data($0,1).dropLast(),as:UTF8.self))
            }).first {
                try db.run("INSERT INTO terms(terms,rowid,grams) VALUES('delete',?,?)",[.int(row.0),.text(indexTerms(row.1))])
            }
            for table in ["source_text","ocr_regions","hit_rects"] {
                try db.run("DELETE FROM "+table+" WHERE hash=? AND source=?",ref)
            }
        }
    }

    fileprivate static func discard(_ id:UUID,root:URL) {
        // No failure in a rebuildable cache may roll back a committed user operation.
        for name in [inkFile,scanFile,pdfFile] {
            let file = root.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath:file.path) else { continue }
            do {
                let db = try open(file)
                try db.transaction { try reconcile(db,owner:id.uuidString,removing:true) }
            } catch { continue }
        }
    }

    private static func indexTerms(_ body:String) -> String {
        let tokens = grams(body)
        return tokens.singles.union(tokens.pairs).sorted().joined(separator:" ")
    }

    private func requireOwner(_ ref:[Value]) throws {
        guard try db.query("SELECT 1 FROM source_owners WHERE document=? AND hash=? AND source=?",
                           [.text(owner)]+ref,read:{ _ in true }).first == true else {
            throw NoteError.invalid("搜索结果的页面已变化")
        }
    }

    public init(root: URL?, document: Notebook,includeScans:Bool = false, handwriting:[UUID:String]? = nil) throws {
        pages = document.pages
        isHandwriting = handwriting != nil
        owner = document.id.uuidString
        let name = handwriting != nil ? Self.inkFile : (includeScans ? Self.scanFile : Self.pdfFile)
        let db = try Self.open(root?.appendingPathComponent(name))
        // Populate the session-local table without holding the shared writer lock.
        try db.transaction(write:false) {
            try db.run("CREATE TEMP TABLE selected(position INTEGER PRIMARY KEY,hash TEXT NOT NULL,source INTEGER NOT NULL)")
            try db.run("CREATE INDEX temp.selected_source ON selected(hash,source)")
            for (index,page) in document.pages.enumerated() {
                let hash: String?, source: Int?
                if let handwriting { hash = handwriting[page.id]; source = 0 }
                else { hash = document.hash(for:page); source = page.sourceIndex }
                if let hash, let source {
                    try db.run("INSERT INTO selected VALUES(?,?,?)",[.int(Int64(index)),.text(hash),.int(Int64(source))])
                }
            }
        }
        try db.transaction {
            try db.run("CREATE TABLE IF NOT EXISTS source_text(id INTEGER PRIMARY KEY,hash TEXT NOT NULL,source INTEGER NOT NULL,body BLOB NOT NULL,UNIQUE(hash,source))")
            try db.run("CREATE VIRTUAL TABLE IF NOT EXISTS terms USING fts5(grams,content='',tokenize='ascii')")
            try db.run("CREATE TABLE IF NOT EXISTS hit_rects(hash TEXT,source INTEGER,start INTEGER,length INTEGER,rects BLOB NOT NULL,PRIMARY KEY(hash,source,start,length))")
            try db.run("CREATE TABLE IF NOT EXISTS ocr_regions(hash TEXT,source INTEGER,spans BLOB NOT NULL,PRIMARY KEY(hash,source))")
            try Self.reconcile(db,owner:document.id.uuidString)
        }
        self.db = db
    }

    private static func grams(_ text: String) -> (singles: Set<String>, pairs: Set<String>) {
        let folded = text.folding(options:[.caseInsensitive,.widthInsensitive],locale:Locale(identifier:"en_US_POSIX"))
        var singles = Set<String>(), pairs = Set<String>(), previous: String?
        for scalar in folded.unicodeScalars {
            let hex = String(scalar.value,radix:16)
            singles.insert("u"+hex)
            if let previous { pairs.insert("g"+previous+"z"+hex) }
            previous = hex
        }
        return (singles,pairs)
    }

    @discardableResult
    public func build(extract: @Sendable (String,Int) async throws -> String,
                      progress: @Sendable (Int,Int) async -> Void = { _,_ in }) async throws -> Int {
        try await buildContent(extract:{ hash,index in IndexedPageText(try await extract(hash,index)) },progress:progress)
    }

    @discardableResult
    public func buildContent(nativeFirst:(@Sendable (String,Int) async throws -> IndexedPageText?)? = nil,
                             extract: @Sendable (String,Int) async throws -> IndexedPageText,
                             progress: @Sendable (Int,Int) async -> Void = { _,_ in }) async throws -> Int {
        let missing = try db.query("""
            SELECT DISTINCT p.hash,p.source FROM selected p LEFT JOIN source_text t
            ON t.hash=p.hash AND t.source=p.source WHERE t.id IS NULL ORDER BY p.hash,p.source
            """) { (String(cString:sqlite3_column_text($0,0)),Int(sqlite3_column_int64($0,1))) }
        await progress(0,missing.count)
        var remaining = missing
        var completed = 0
        func commit(_ content:IndexedPageText,hash:String,page:Int) async throws {
            let body = content.text
            let terms = Self.indexTerms(body)
            try Task.checkCancellation()
            try db.transaction {
                let ref: [Value] = [.text(hash),.int(Int64(page))]
                try requireOwner(ref)
                if try db.query("SELECT 1 FROM source_text WHERE hash=? AND source=?",ref,read:{ _ in true }).isEmpty {
                    // Data() binds as SQL NULL on some SQLite builds. UTF-8 plus a terminator also represents empty scan pages.
                    try db.run("INSERT INTO source_text(hash,source,body) VALUES(?,?,?)",ref+[.blob(Data(body.utf8)+Data([0]))])
                    let rowID = try db.query("SELECT last_insert_rowid()") { sqlite3_column_int64($0,0) }[0]
                    if !content.regions.isEmpty {
                        try db.run("INSERT INTO ocr_regions VALUES(?,?,?)",ref+[.blob(try PropertyListEncoder().encode(content.regions))])
                    }
                    try db.run("INSERT INTO terms(rowid,grams) VALUES(?,?)",[.int(rowID),.text(terms)])
                }
            }
            completed += 1
            if !content.regions.isEmpty || completed.isMultiple(of:16) || completed == missing.count {
                await progress(completed,missing.count)
            }
        }
        if let nativeFirst {
            remaining = []
            for (hash,page) in missing {
                try Task.checkCancellation()
                if let content = try await nativeFirst(hash,page) {
                    try await commit(content,hash:hash,page:page)
                } else { remaining.append((hash,page)) }
            }
            await progress(completed,missing.count)
        }
        for (hash,page) in remaining {
            try Task.checkCancellation()
            let content = try await extract(hash,page)
            try await commit(content,hash:hash,page:page)
        }
        return missing.count
    }

    public func find(_ query: String, limit: Int = 200) throws -> [PDFTextHit] {
        let needle = query.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !needle.isEmpty, limit > 0 else { return [] }
        let grams = Self.grams(needle)
        let tokens = grams.pairs.isEmpty ? grams.singles : grams.pairs
        let match = tokens.sorted().prefix(12).joined(separator:" AND ")
        guard !match.isEmpty else { return [] }
        var hits = [PDFTextHit](), position = -1
        while hits.count < limit {
            try Task.checkCancellation()
            let batch = try db.query("""
                SELECT p.position,t.hash,t.source,t.body FROM terms JOIN source_text t ON t.id=terms.rowid
                JOIN selected p ON p.hash=t.hash AND p.source=t.source
                JOIN source_owners o ON o.hash=t.hash AND o.source=t.source
                WHERE o.document=? AND terms MATCH ? AND p.position>?
                ORDER BY p.position LIMIT 24
                """,[.text(owner),.text(match),.int(Int64(position))]) { row in
                    (Int(sqlite3_column_int64(row,0)),String(cString:sqlite3_column_text(row,1)),Int(sqlite3_column_int64(row,2)),
                     String(decoding:Database.data(row,3).dropLast(),as:UTF8.self) as NSString)
                }
            if batch.isEmpty { break }
            for (slot,hash,index,body) in batch {
                position = slot
                var spans = [SearchTextRegion]()
                if isHandwriting, let data = try db.query("SELECT spans FROM ocr_regions WHERE hash=? AND source=?",
                        [.text(hash),.int(Int64(index))],read:{ Database.data($0) }).first {
                    spans = try PropertyListDecoder().decode([SearchTextRegion].self,from:data)
                }
                var matchedLines = Set<PageBox>()
                var offset = 0
                while hits.count < limit, offset < body.length {
                    let range = body.range(of:needle,options:[.caseInsensitive,.widthInsensitive],range:NSRange(location:offset,length:body.length-offset))
                    guard range.location != NSNotFound, range.length > 0 else { break }
                    let line = body.lineRange(for:range)
                    let start = max(line.location,range.location-32)
                    let end = min(NSMaxRange(line),NSMaxRange(range)+72)
                    let context = body.rangeOfComposedCharacterSequences(for:NSRange(location:start,length:end-start))
                    let span = spans.first { $0.start <= range.location && NSMaxRange(range) <= $0.start+$0.length }
                    if isHandwriting, span.map({ !matchedLines.insert($0.source).inserted }) ?? true {
                        offset = NSMaxRange(range)
                        continue
                    }
                    let excerpt = span.map { body.substring(with:NSRange(location:$0.start,length:$0.length)) } ?? body.substring(with:context).trimmingCharacters(in:.whitespacesAndNewlines)
                    hits.append(PDFTextHit(pageID:pages[slot].id,number:slot+1,hash:hash,sourceIndex:index,
                                           range:range,excerpt:excerpt,confidence:span?.confidence,alternate:span?.alternate == true))
                    offset = NSMaxRange(range)
                }
                if hits.count == limit { break }
            }
        }
        return hits
    }

    public func boxes(for hit: PDFTextHit, load: @Sendable (PDFTextHit) async throws -> [PageBox]) async throws -> [PageBox] {
        try Task.checkCancellation()
        // Editing can preserve both page UUID and position while changing its recognition digest.
        guard hit.number > 0, hit.number <= pages.count, pages[hit.number-1].id == hit.pageID,
              hit.start >= 0, hit.length > 0, hit.length <= Int.max - hit.start,
              try db.query("SELECT 1 FROM selected WHERE position=? AND hash=? AND source=?",
                           [.int(Int64(hit.number-1)),.text(hit.hash),.int(Int64(hit.sourceIndex))],
                           read:{ _ in true }).first == true else { throw NoteError.invalid("搜索结果的页面已变化") }
        let key: [Value] = [.text(hit.hash),.int(Int64(hit.sourceIndex)),.int(Int64(hit.start)),.int(Int64(hit.length))]
        try requireOwner(Array(key.prefix(2)))
        let query = "SELECT rects FROM hit_rects WHERE hash=? AND source=? AND start=? AND length=?"
        let cached = try db.query(query,key,read:{ Database.data($0) }).first.flatMap {
            try? PropertyListDecoder().decode([PageBox].self,from:$0)
        }
        let boxes: [PageBox]
        if let cached, !cached.isEmpty { boxes = cached }
        else {
            let encoded = try db.query("SELECT spans FROM ocr_regions WHERE hash=? AND source=?",Array(key.prefix(2)),read:{ Database.data($0) }).first
            let spans = try encoded.map { try PropertyListDecoder().decode([SearchTextRegion].self,from:$0) } ?? []
            let matches = spans.filter { $0.start < hit.start+hit.length && hit.start < $0.start+$0.length }.map(\.source)
            if matches.isEmpty { boxes = try await load(hit) } else { boxes = matches }
            try Task.checkCancellation()
            if !boxes.isEmpty {
                try db.transaction {
                    try requireOwner(Array(key.prefix(2)))
                    try db.run("INSERT OR REPLACE INTO hit_rects VALUES(?,?,?,?,?)",key+[.blob(try PropertyListEncoder().encode(boxes))])
                }
            }
        }
        return isHandwriting ? boxes : boxes.map(pages[hit.number-1].mapping.canonical)
    }
}

extension NotebookStore {
    func discardSearchIndex(for id:UUID) {
        PDFTextIndex.discard(id,root:root)
    }
}
