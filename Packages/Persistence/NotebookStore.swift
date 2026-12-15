import CSQLite
import CryptoKit
import DocumentCore
import Foundation

/// One finished stroke waiting for the database write. The file publication is
/// separate so a slow provider never keeps later strokes outside SQLite.
public struct PendingInk: Sendable {
    public let page: NotePage
    public let stroke: Stroke
    public let document: UUID
    public let stamp: AudioStamp?

    public init(page: NotePage, stroke: Stroke, document: UUID, stamp: AudioStamp?) {
        self.page = page
        self.stroke = stroke
        self.document = document
        self.stamp = stamp
    }
}

public struct InkAppendReport: Sendable, Equatable {
    public let saved: Int
    public let audioDropped: Bool
}

public actor NotebookStore {
    public enum StructureFault: String, Sendable {
        case afterCommitBeforePublish
        case afterPublishBeforeBind
        case afterBindBeforeClear
    }
    public nonisolated let root: URL
    public var structureFault: StructureFault?
    public func setStructureFault(_ fault: StructureFault?) { structureFault = fault }
    private var reader: Database?
    var workingPathHints = [String:UUID]()
    var inkPageCache: (document:UUID, page:NotePage, dataVersion:Int64)?
    var liveFingerprints = [UUID:([Stroke],Data)]()
    var liveFingerprintBytes = 0
    let db: Database
    private let connectionID = UUID()

    /// Valid only on this open content database. Reading positions and visits
    /// live in reading.sqlite and do not invalidate the mounted notebook.
    public struct ContentVersion: Equatable, Sendable {
        fileprivate let connection: UUID
        fileprivate let local, external: Int64
    }

    public func contentVersion() throws -> ContentVersion {
        // data_version sees other connections, total_changes sees this one.
        guard let version = try db.query("SELECT total_changes(), data_version FROM pragma_data_version", read: {
            ContentVersion(connection:connectionID,local:sqlite3_column_int64($0,0),external:sqlite3_column_int64($0,1))
        }).first else { throw NoteError.invalid("无法读取资料库变更状态") }
        return version
    }
    let encoder = PropertyListEncoder()
    let decoder = PropertyListDecoder()
    public init(root: URL) throws {
        try self.init(root:root,migrationBackup:{ try $0.backup(to:$1) })
    }

    init(root:URL, migrationBackup:(Database,URL) throws -> Void) throws {
        self.root = URL(fileURLWithPath:root.path,isDirectory:true).standardizedFileURL
        let vault = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let db = try Database(root.appendingPathComponent("notes.sqlite"))
        self.db = db
        encoder.outputFormat = .binary
        try db.run("PRAGMA foreign_keys=ON")
        let mode = try db.query("PRAGMA journal_mode=WAL") { String(cString: sqlite3_column_text($0, 0)) }.first
        guard mode == "wal" else { throw NoteError.invalid("无法启用 WAL") }
        try db.run("PRAGMA synchronous=FULL")
        try db.transaction {
            let version = try db.query("PRAGMA user_version") { sqlite3_column_int($0, 0) }.first
            if let version, (1...32).contains(version) {
                // A separate WAL reader sees the last committed snapshot while this writer excludes concurrent changes.
                let source = try Database(root.appendingPathComponent("notes.sqlite"))
                let backup = root.appendingPathComponent("before-v33-from-v" + String(version) + ".sqlite")
                do { try migrationBackup(source,backup) }
                catch {
                    let failure = error as NSError
                    let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError
                    guard [failure,underlying].compactMap({ $0 }).contains(where:{
                        ($0.domain == NSCocoaErrorDomain && $0.code == CocoaError.fileWriteOutOfSpace.rawValue) ||
                        ($0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOSPC))
                    }) else { throw error }
                    throw NoteError.invalid("迁移前备份空间不足。原资料库已保留，请释放设备存储空间后重新打开 NoteGoose。")
                }
            }
            switch version {
            case 0:
                // SQLite accepts a zero-length file as a new database. Initializing
                // it here would cause the orphan sweep below to delete every asset.
                for name in ["assets","images","audio","recordings"] {
                    let directory = root.appendingPathComponent(name,isDirectory:true)
                    if FileManager.default.fileExists(atPath:directory.path),
                       try !FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil,options:.skipsHiddenFiles).isEmpty {
                        throw NoteError.invalid("资料库数据库缺失或为空，已保留原件和录音。请从备份恢复。")
                    }
                }
                try db.run("CREATE TABLE docs(id TEXT PRIMARY KEY, metadata BLOB NOT NULL, hash TEXT, revision INTEGER NOT NULL DEFAULT 0)")
                try db.run("CREATE TABLE pages(id TEXT PRIMARY KEY, doc TEXT NOT NULL REFERENCES docs(id))")
                try db.run("CREATE TABLE strokes(id TEXT PRIMARY KEY, page TEXT NOT NULL REFERENCES pages(id), payload BLOB NOT NULL)")
                try db.run("CREATE INDEX strokes_page ON strokes(page)")
                try db.run("CREATE TABLE operations(id TEXT PRIMARY KEY, doc TEXT REFERENCES docs(id), revision INTEGER, command TEXT, target TEXT, inverse TEXT, audioID TEXT, offsetMs INTEGER, UNIQUE(doc,revision))")
                try db.run("PRAGMA user_version=1")
                fallthrough
            case 1:
                try db.run("ALTER TABLE operations ADD COLUMN detail BLOB")
                try db.run("ALTER TABLE operations ADD COLUMN undoneBy TEXT")
                try db.run("CREATE INDEX operations_undo ON operations(doc,revision DESC) WHERE undoneBy IS NULL AND command != 'undo'")
                try db.run("PRAGMA user_version=2")
                fallthrough
            case 2:
                try db.run("PRAGMA user_version=3")
                fallthrough
            case 3:
                try db.run("CREATE TABLE IF NOT EXISTS document_assets(doc TEXT NOT NULL REFERENCES docs(id), hash TEXT NOT NULL, PRIMARY KEY(doc,hash))")
                try db.run("PRAGMA user_version=4")
                fallthrough
            case 4:
                try db.run("CREATE TABLE IF NOT EXISTS folders(id TEXT PRIMARY KEY, parent TEXT REFERENCES folders(id), name TEXT NOT NULL)")
                try db.run("CREATE UNIQUE INDEX IF NOT EXISTS folder_names ON folders(COALESCE(parent,''), name COLLATE NOCASE)")
                try db.run("CREATE TABLE IF NOT EXISTS library(doc TEXT PRIMARY KEY REFERENCES docs(id), folder TEXT REFERENCES folders(id), title TEXT NOT NULL, trashed INTEGER NOT NULL DEFAULT 0, copiedFrom TEXT)")
                try db.run("CREATE INDEX IF NOT EXISTS pages_doc ON pages(doc)")
                let legacy = try db.query("SELECT metadata FROM docs WHERE id NOT IN (SELECT doc FROM library)") {
                    let note = try PropertyListDecoder().decode(Notebook.self, from: Database.data($0))
                    return (id: note.id, title: note.title)
                }
                for note in legacy {
                    try db.run("INSERT INTO library(doc,title) VALUES(?,?)", [.text(note.id.uuidString), .text(note.title)])
                }
                try db.run("PRAGMA user_version=5")
                fallthrough
            case 5:
                try db.run("CREATE TABLE IF NOT EXISTS stroke_order(sequence INTEGER PRIMARY KEY, stroke TEXT NOT NULL UNIQUE)")
                try db.run("INSERT OR IGNORE INTO stroke_order(stroke) SELECT id FROM strokes ORDER BY rowid")
                try db.run("""
                    CREATE TRIGGER IF NOT EXISTS assign_stroke_order AFTER INSERT ON strokes BEGIN
                        INSERT OR IGNORE INTO stroke_order(stroke) VALUES(NEW.id);
                    END
                    """)
                try db.run("PRAGMA user_version=6")
                fallthrough
            case 6:
                try db.run("""
                    CREATE TABLE IF NOT EXISTS redo_stack(
                        doc TEXT NOT NULL REFERENCES docs(id), undoRevision INTEGER NOT NULL,
                        operation TEXT NOT NULL UNIQUE REFERENCES operations(id), forward BLOB NOT NULL,
                        PRIMARY KEY(doc,undoRevision))
                    """)
                try db.run("""
                    CREATE TRIGGER IF NOT EXISTS clear_redo_branch AFTER INSERT ON operations
                    WHEN NEW.command NOT IN ('undo','redo') BEGIN
                        DELETE FROM redo_stack WHERE doc=NEW.doc;
                    END
                    """)
                try db.run("DROP INDEX IF EXISTS operations_undo")
                try db.run("CREATE INDEX operations_undo ON operations(doc,revision DESC) WHERE undoneBy IS NULL AND command NOT IN ('undo','redo')")
                try db.run("PRAGMA user_version=7")
                fallthrough
            case 7:
                try db.run("PRAGMA user_version=8")
                fallthrough
            case 8:
                try db.run("""
                    CREATE TABLE IF NOT EXISTS fragment_order(
                        child TEXT PRIMARY KEY REFERENCES stroke_order(stroke),
                        rootSequence INTEGER NOT NULL, branch TEXT NOT NULL)
                    """)
                try db.run("""
                    CREATE VIEW IF NOT EXISTS ordered_ink AS
                    SELECT id,page,payload,COALESCE(rootSequence,sequence) AS paintOrder,COALESCE(branch,'') AS branchOrder
                    FROM strokes JOIN stroke_order ON stroke=id LEFT JOIN fragment_order ON child=id
                    """)
                try db.run("PRAGMA user_version=9")
                fallthrough
            case 9:
                try db.run("""
                    CREATE TABLE IF NOT EXISTS ink_clipboard(slot INTEGER PRIMARY KEY CHECK(slot=1),
                        page TEXT NOT NULL, token TEXT NOT NULL, payload BLOB NOT NULL)
                    """)
                try db.run("PRAGMA user_version=10")
                fallthrough
            case 10:
                try db.run("PRAGMA user_version=11")
                fallthrough
            case 11:
                try db.run("PRAGMA user_version=12")
                fallthrough
            case 12:
                try db.run("CREATE TABLE IF NOT EXISTS text_boxes(id TEXT PRIMARY KEY,page TEXT NOT NULL REFERENCES pages(id) ON DELETE CASCADE,payload BLOB NOT NULL)")
                try db.run("CREATE INDEX IF NOT EXISTS text_boxes_page ON text_boxes(page)")
                try db.run("PRAGMA user_version=13")
                fallthrough
            case 13:
                try db.run("CREATE TABLE IF NOT EXISTS image_resources(hash TEXT PRIMARY KEY, width INTEGER NOT NULL, height INTEGER NOT NULL)")
                try db.run("CREATE TABLE IF NOT EXISTS page_images(id TEXT PRIMARY KEY, page TEXT NOT NULL REFERENCES pages(id) ON DELETE CASCADE, hash TEXT NOT NULL REFERENCES image_resources(hash), payload BLOB NOT NULL)")
                try db.run("CREATE INDEX IF NOT EXISTS page_images_page ON page_images(page)")
                try db.run("PRAGMA user_version=14")
                fallthrough
            case 14:
                try db.run("CREATE TABLE IF NOT EXISTS page_shapes(id TEXT PRIMARY KEY,page TEXT NOT NULL REFERENCES pages(id) ON DELETE CASCADE,payload BLOB NOT NULL)")
                try db.run("CREATE INDEX IF NOT EXISTS page_shapes_page ON page_shapes(page)")
                try db.run("PRAGMA user_version=15")
                fallthrough
            case 15:
                try db.run("CREATE TABLE IF NOT EXISTS page_layers(page TEXT NOT NULL REFERENCES pages(id) ON DELETE CASCADE, kind TEXT NOT NULL, object TEXT NOT NULL, position INTEGER NOT NULL, PRIMARY KEY(page,kind,object), UNIQUE(page,position))")
                for (table,kind) in [("strokes","ink"),("page_images","image"),("text_boxes","text"),("page_shapes","shape")] {
                    try db.run("""
                        CREATE TRIGGER IF NOT EXISTS track_\(table)_layer AFTER INSERT ON \(table)
                        WHEN EXISTS(SELECT 1 FROM page_layers WHERE page=NEW.page)
                        BEGIN
                          INSERT OR IGNORE INTO page_layers(page,kind,object,position)
                          SELECT NEW.page,'\(kind)',NEW.id,MAX(position)+1 FROM page_layers WHERE page=NEW.page;
                        END
                        """)
                }
                try db.run("PRAGMA user_version=16")
            fallthrough
            case 16:
                try db.run("PRAGMA user_version=17")
                fallthrough
            case 17:
                if try db.query("SELECT 1 FROM pragma_table_info('ink_clipboard') WHERE name='kind'",read:{ _ in true }).isEmpty {
                    try db.run("ALTER TABLE ink_clipboard ADD COLUMN kind TEXT NOT NULL DEFAULT 'ink'")
                }
                try db.run("PRAGMA user_version=18")
                fallthrough
            case 18:
                try db.run("CREATE TABLE IF NOT EXISTS element_favorites(id TEXT PRIMARY KEY,name TEXT NOT NULL,count INTEGER NOT NULL CHECK(count>0),payload BLOB NOT NULL)")
                try db.run("PRAGMA user_version=19")
                fallthrough
            case 19:
                try db.run("CREATE TABLE IF NOT EXISTS object_locks(page TEXT NOT NULL REFERENCES pages(id) ON DELETE CASCADE,kind TEXT NOT NULL,object TEXT NOT NULL,PRIMARY KEY(page,kind,object))")
                try db.run("PRAGMA user_version=20")
                fallthrough
            case 20:
                // Older readers cannot preserve manually rotated page metadata when writing a notebook.
                try db.run("PRAGMA user_version=21")
                fallthrough
            case 21:
                // Old encoders discard links when rewriting object payloads.
                try db.run("PRAGMA user_version=22")
                fallthrough
            case 22:
                try db.run("CREATE TABLE IF NOT EXISTS audio_resources(hash TEXT PRIMARY KEY NOT NULL)")
                try db.run("CREATE TABLE IF NOT EXISTS doc_audio(id TEXT PRIMARY KEY NOT NULL,doc TEXT NOT NULL REFERENCES docs(id),hash TEXT NOT NULL REFERENCES audio_resources(hash),payload BLOB NOT NULL)")
                try db.run("CREATE TABLE IF NOT EXISTS audio_cues(id TEXT PRIMARY KEY NOT NULL,clip TEXT NOT NULL REFERENCES doc_audio(id) ON DELETE CASCADE,offsetMS INTEGER NOT NULL,payload BLOB NOT NULL)")
                try db.run("CREATE INDEX IF NOT EXISTS audio_cues_time ON audio_cues(clip,offsetMS)")
                try db.run("PRAGMA user_version=23")
                fallthrough
            case 23:
                try db.run("CREATE TABLE IF NOT EXISTS recording_drafts(id TEXT PRIMARY KEY NOT NULL,doc TEXT NOT NULL REFERENCES docs(id),payload BLOB NOT NULL)")
                try db.run("CREATE TABLE IF NOT EXISTS recording_cues(id TEXT PRIMARY KEY NOT NULL,draft TEXT NOT NULL REFERENCES recording_drafts(id) ON DELETE CASCADE,payload BLOB NOT NULL)")
                try db.run("PRAGMA user_version=24")
                fallthrough
            case 24:
                try db.run("CREATE TABLE IF NOT EXISTS library_favorites(doc TEXT PRIMARY KEY NOT NULL REFERENCES docs(id))")
                try db.run("CREATE TABLE IF NOT EXISTS library_tags(doc TEXT NOT NULL REFERENCES docs(id),key TEXT NOT NULL,title TEXT NOT NULL,PRIMARY KEY(doc,key))")
                try db.run("CREATE INDEX IF NOT EXISTS library_tags_key ON library_tags(key)")
                try db.run("PRAGMA user_version=25")
                fallthrough
            case 25:
                // Older builds would discard embedded bookmarks when rewriting page metadata.
                try db.run("PRAGMA user_version=26")
                fallthrough
            case 26:
                try db.run("CREATE TABLE IF NOT EXISTS pdf_templates(id TEXT PRIMARY KEY NOT NULL,name TEXT NOT NULL,hash TEXT NOT NULL,page BLOB NOT NULL)")
                try db.run("PRAGMA user_version=27")
                fallthrough
            case 27:
                // A new edit invalidates both sides of a transfer and later dependent redos.
                try db.run("""
                    CREATE TRIGGER IF NOT EXISTS clear_transfer_branches BEFORE INSERT ON operations
                    WHEN NEW.command NOT IN ('undo','redo') BEGIN
                        DELETE FROM redo_stack WHERE operation IN (
                            WITH RECURSIVE discarded(operation) AS (
                                SELECT operation FROM redo_stack WHERE doc=NEW.doc
                                UNION
                                SELECT dependent.operation FROM discarded
                                JOIN operations op ON op.id=discarded.operation AND op.command='transferPages'
                                JOIN redo_stack peer ON peer.operation=op.target
                                JOIN redo_stack dependent ON dependent.doc=peer.doc AND dependent.undoRevision<=peer.undoRevision
                            ) SELECT operation FROM discarded
                        );
                    END
                    """)
                try db.run("PRAGMA user_version=28")
            fallthrough
            case 28:
                try db.run("PRAGMA user_version=29")
            fallthrough
            case 29:
                try db.run("PRAGMA user_version=30")
                fallthrough
            case 30:
                try Self.installHistorySchema(db)
                try db.run("PRAGMA user_version=31")
                fallthrough
            case 31:
                try db.run("CREATE TABLE IF NOT EXISTS shared_deliveries(id TEXT PRIMARY KEY, hash TEXT NOT NULL, doc TEXT NOT NULL REFERENCES docs(id))")
                try db.run("PRAGMA user_version=32")
                fallthrough
            case 32:
                try Self.installStructureSchema(db)
                try db.run("PRAGMA user_version=33")
            case 33: break
            default: throw NoteError.invalid("此数据库版本需要更新的 NoteGoose")
            }
            let retained = Dictionary(grouping:try Self.vaultResources(in:db),by:{ $0.0 }).mapValues { Set($0.map(\.1)) }
            for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where file.pathExtension == "import" && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
                try FileManager.default.removeItem(at: file)
            }
            let recordings = root.appendingPathComponent("recordings")
            if FileManager.default.fileExists(atPath:recordings.path) {
                let drafts = Set(try db.query("SELECT id FROM recording_drafts") { String(cString:sqlite3_column_text($0,0)) })
                for file in try FileManager.default.contentsOfDirectory(at:recordings,includingPropertiesForKeys:nil) {
                    let id = file.deletingPathExtension().lastPathComponent
                    if file.pathExtension == "caf", UUID(uuidString:id) != nil, !drafts.contains(id) { try FileManager.default.removeItem(at:file) }
                }
            }
            let audio = root.appendingPathComponent("audio",isDirectory:true)
            try FileManager.default.createDirectory(at:audio,withIntermediateDirectories:true)
            for url in try FileManager.default.contentsOfDirectory(at:audio,includingPropertiesForKeys:nil) {
                let hash = url.lastPathComponent
                if hash.count == 64, hash.allSatisfy(\.isHexDigit), retained[.audio]?.contains(hash) != true { try FileManager.default.removeItem(at:url) }
            }
            let images = root.appendingPathComponent("images",isDirectory:true)
            try FileManager.default.createDirectory(at:images,withIntermediateDirectories:true)
            for url in try FileManager.default.contentsOfDirectory(at:images,includingPropertiesForKeys:nil) {
                let hash = url.lastPathComponent
                if hash.count==64, hash.allSatisfy(\.isHexDigit), retained[.image]?.contains(hash) != true { try FileManager.default.removeItem(at:url) }
            }
            // Under the same write lock used to install assets, recover only vault-owned blobs.
            for url in try FileManager.default.contentsOfDirectory(at: vault, includingPropertiesForKeys: nil) {
                let name = url.deletingPathExtension().lastPathComponent
                if url.pathExtension == "pdf", name.count == 64, name.allSatisfy(\.isHexDigit), retained[.pdf]?.contains(name) != true {
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    public nonisolated func asset(_ hash: String) -> URL {
        root.appendingPathComponent("assets").appendingPathComponent(hash + ".pdf")
    }
    public nonisolated static func hash(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while let chunk = try file.read(upToCount: 1024*1024), !chunk.isEmpty { digest.update(data: chunk) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
    public func createBlank(title: String, folder: UUID? = nil, paper: PaperTemplate = .blank) throws -> Notebook {
        let page = NotePage(mapping: try PageMapping(crop: PageBox(width: 595, height: 842)), sourceIndex: nil, template:paper == .blank ? nil : paper)
        let note = Notebook(title: title, sourceHash: nil, pages: [page])
        try db.transaction { try insert(note, folder: folder) }
        return note
    }
    nonisolated static func readSelectedFile<T>(_ url:URL, _ read:(URL) throws -> T) throws -> T {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<T,Error>?
        NSFileCoordinator().coordinate(readingItemAt:url,options:[],error:&coordinationError) { source in
            result = Result { try read(source) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw NoteError.invalid("文件提供者未返回可读文件") }
        return try result.get()
    }
    public struct Delivery:Sendable {
        public let id:UUID
        public let hash:String
        public let title:String
        public init(id:UUID,hash:String,title:String) { self.id = id; self.hash = hash; self.title = title }
    }

    func delivered(_ delivery:Delivery?) throws -> Notebook? {
        guard let delivery else { return nil }
        let rows = try db.query("SELECT hash,doc FROM shared_deliveries WHERE id=?",[.text(delivery.id.uuidString)]) {
            (String(cString:sqlite3_column_text($0,0)), String(cString:sqlite3_column_text($0,1)))
        }
        guard let row = rows.first else { return nil }
        guard row.0 == delivery.hash,let id = UUID(uuidString:row.1) else { throw NoteError.invalid("分享投递标识与原件不符") }
        return try notebook(id)
    }

    func recordDelivery(_ delivery:Delivery?,for note:Notebook) throws {
        guard let delivery else { return }
        try db.run("INSERT INTO shared_deliveries(id,hash,doc) VALUES(?,?,?)",
                   [.text(delivery.id.uuidString),.text(delivery.hash),.text(note.id.uuidString)])
    }

    public func importPDF(_ url: URL, folder: UUID? = nil, delivery:Delivery? = nil, inspect: @Sendable (URL) throws -> [NotePage]) throws -> Notebook {
        var uncommittedHash: String?
        defer {
            if let hash = uncommittedHash {
                // COMMIT can fail after the move. Reacquire the writer lock and
                // check all references in case another window now uses the file.
                // If the database is unavailable the startup sweep retries.
                try? db.transaction {
                    let target = asset(hash)
                    guard try !Self.vaultResources(in:db).contains(where:{ $0.0 == .pdf && $0.1 == hash }),
                          try Self.hash(target) == hash else { return }
                    try FileManager.default.removeItem(at:target)
                }
            }
        }
        let imported = try db.transaction {
            try Task.checkCancellation()
            if let prior = try delivered(delivery) { return prior }
            let temporary = root.appendingPathComponent(UUID().uuidString + ".import")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Self.readSelectedFile(url) { try FileManager.default.copyItem(at:$0,to:temporary) }
            try Task.checkCancellation()
            let pages = try inspect(temporary)
            try Task.checkCancellation()
            guard !pages.isEmpty else { throw NoteError.invalid("文档没有页面") }
            let hash = try Self.hash(temporary)
            try Task.checkCancellation()
            if let delivery,delivery.hash != hash { throw NoteError.invalid("分享 PDF 原件校验失败") }
            let note = Notebook(title: delivery?.title ?? url.deletingPathExtension().lastPathComponent, sourceHash: hash, pages: pages)
            let target = asset(hash)
            let exists = FileManager.default.fileExists(atPath: target.path)
            if exists {
                guard try Self.hash(target) == hash else { throw NoteError.invalid("资源校验失败") }
            }
            try insert(note, folder: folder)
            try recordDelivery(delivery,for:note)
            // Until this point rollback only has to discard SQLite changes and
            // our private copy. Never remove a vault file shared with another note.
            try Task.checkCancellation()
            if !exists {
                try FileManager.default.moveItem(at: temporary, to: target)
                uncommittedHash = hash
            }
            return note
        }
        uncommittedHash = nil
        return imported
    }
    func insert(_ note: Notebook, folder: UUID?) throws {
        try db.run("INSERT INTO docs(id,metadata,hash) VALUES(?,?,?)",
                   [.text(note.id.uuidString), .blob(try encoder.encode(note)), note.sourceHash.map(Value.text) ?? .null])
        try db.run("INSERT INTO library(doc,folder,title) VALUES(?,?,?)", [.text(note.id.uuidString), folder.sqlValue, .text(note.title)])
        for page in note.pages {
            try db.run("INSERT INTO pages VALUES(?,?)", [.text(page.id.uuidString), .text(note.id.uuidString)])
        }
        try ensureStructureRows(document: note.id, pages: note.pages.map(\.id))
    }
    // Open local reading preferences independently so a damaged/future sidecar
    // cannot prevent opening, exporting, or recovering the document database.
    func readingDatabase() throws -> Database {
        if let reader { return reader }
        let reader = try Database(root.appendingPathComponent("reading.sqlite"))
        try reader.run("PRAGMA journal_mode=WAL")
        try reader.run("PRAGMA synchronous=FULL")
        try reader.transaction {
            switch try reader.query("PRAGMA user_version", read: { sqlite3_column_int($0, 0) }).first {
            case 0:
                try reader.run("CREATE TABLE positions(document TEXT PRIMARY KEY, anchor BLOB NOT NULL)")
                fallthrough
            case 1:
                try reader.run("CREATE TABLE visits(document TEXT PRIMARY KEY,sequence INTEGER NOT NULL UNIQUE)")
                fallthrough
            case 2:
                try reader.run("CREATE TABLE workspaces(session TEXT PRIMARY KEY,tabs BLOB NOT NULL)")
                try reader.run("CREATE TABLE window_positions(session TEXT NOT NULL,document TEXT NOT NULL,anchor BLOB NOT NULL,PRIMARY KEY(session,document))")
                try reader.run("PRAGMA user_version=3")
            case 3: break
            default: throw NoteError.invalid("阅读位置数据库版本不受支持")
            }
        }
        self.reader = reader
        return reader
    }

    public func recentDocuments() throws -> [UUID] {
        try readingDatabase().query("SELECT document FROM visits ORDER BY sequence DESC") {
            guard let id = UUID(uuidString:String(cString:sqlite3_column_text($0,0))) else { throw NoteError.invalid("最近访问记录无效") }
            return id
        }
    }

    public func recordVisit(to document: UUID) throws {
        let key: [Value] = [.text(document.uuidString)]
        guard try db.query("SELECT 1 FROM library WHERE doc=? AND trashed=0",key,read:{ _ in true }).first == true else {
            throw NoteError.invalid("只能记录已打开的笔记本")
        }
        let reader = try readingDatabase()
        try reader.transaction {
            try reader.run("""
                INSERT INTO visits(document,sequence) VALUES(?,(SELECT COALESCE(MAX(sequence),0)+1 FROM visits))
                ON CONFLICT(document) DO UPDATE SET sequence=excluded.sequence
                """,key)
        }
    }

    public func workspace(_ session: String) throws -> WorkspaceTabs {
        try storedWorkspace(session) ?? WorkspaceTabs()
    }

    public func storedWorkspace(_ session:String) throws -> WorkspaceTabs? {
        try readingDatabase().query("SELECT tabs FROM workspaces WHERE session=?",[.text(session)]) {
            try decoder.decode(WorkspaceTabs.self,from:Database.data($0))
        }.first
    }

    public func saveWorkspace(_ tabs: WorkspaceTabs,session: String) throws {
        try readingDatabase().run("INSERT OR REPLACE INTO workspaces VALUES(?,?)",[.text(session),.blob(try encoder.encode(tabs))])
    }

    public func readingPosition(for document: UUID, session: String? = nil) throws -> ReadingPosition? {
        try storedReadingPosition(document,session:session,loaded:nil)
    }

    /// Resolve the anchor against the exact page mappings about to be displayed.
    public func readingPosition(for document: Notebook, session: String? = nil) throws -> ReadingPosition? {
        try storedReadingPosition(document.id,session:session,loaded:document)
    }

    private func storedReadingPosition(_ document:UUID,session:String?,loaded:Notebook?) throws -> ReadingPosition? {
        let reader = try readingDatabase()
        func displayed(_ data: Data) throws -> ReadingPosition {
            let anchor = try decoder.decode(ReadingPosition.self,from:data)
            guard anchor.isValid else { throw NoteError.invalid("阅读位置记录无效") }
            guard let page = try (loaded ?? notebook(document)).pages.first(where:{ $0.id == anchor.pageID }) else { return anchor }
            return anchor.mapped(from:page.physicalMapping,to:page.mapping)
        }
        if let session, let local = try reader.query("SELECT anchor FROM window_positions WHERE session=? AND document=?",
            [.text(session),.text(document.uuidString)],read:{ Database.data($0) }).first {
            return try displayed(local)
        }
        return try reader.query("SELECT anchor FROM positions WHERE document=?", [.text(document.uuidString)]) {
            try displayed(Database.data($0))
        }.first
    }

    public func saveReadingPosition(_ position: ReadingPosition, for document: UUID, session: String? = nil, displayedPage: NotePage? = nil) throws {
        guard position.isValid, try db.query("SELECT 1 FROM pages WHERE id=? AND doc=?",
            [.text(position.pageID.uuidString), .text(document.uuidString)], read: { _ in true }).first == true else {
            throw NoteError.invalid("阅读锚点与文档不匹配")
        }
        let reader = try readingDatabase()
        let page: NotePage?
        if let displayedPage, displayedPage.id == position.pageID { page = displayedPage }
        else { page = try notebook(document).pages.first { $0.id == position.pageID } }
        guard let page else { throw NoteError.invalid("阅读锚点页缺失") }
        let native = position.mapped(from:page.mapping,to:page.physicalMapping)
        let values: [Value] = [.text(document.uuidString),.blob(try encoder.encode(native))]
        try reader.transaction {
            try reader.run("INSERT OR REPLACE INTO positions VALUES(?,?)",values)
            if let session { try reader.run("INSERT OR REPLACE INTO window_positions VALUES(?,?,?)",[.text(session)]+values) }
        }
    }

    public func notebooks() throws -> [Notebook] {
        try db.query("SELECT metadata FROM docs JOIN library ON doc=id WHERE trashed=0 ORDER BY docs.rowid DESC") {
            try decoder.decode(Notebook.self, from: Database.data($0))
        }
    }
    public func append(_ stroke: Stroke, to page: UUID,time:AudioStamp? = nil) throws {
        try db.transaction {
            guard try db.query("SELECT 1 FROM pages JOIN library USING(doc) WHERE pages.id=? AND trashed=0", [.text(page.uuidString)], read: { _ in true }).first == true else { throw NoteError.invalid("页面已移除或笔记本在回收站中") }
            try insert(stroke, on:page,time:time)
        }
    }
    /// A live stroke may finish saving after a different window has changed the paper.
    public func append(_ stroke: Stroke, drawnOn captured: NotePage, in document: UUID, time: AudioStamp? = nil) throws {
        try db.transaction {
            try appendCaptured(PendingInk(page:captured,stroke:stroke,document:document,stamp:time))
        }
    }

    /// Commit a Pencil burst in one database transaction. The caller publishes
    /// the working file once afterwards; a provider stall cannot leave finished
    /// strokes only in memory.
    public func append(_ items:[PendingInk]) throws -> InkAppendReport {
        try db.transaction {
            var audioDropped = false
            for item in items {
                try db.run("SAVEPOINT pending_ink")
                do {
                    try appendCaptured(item)
                    try db.run("RELEASE pending_ink")
                } catch AudioLinkError.missing {
                    try db.run("ROLLBACK TO pending_ink")
                    try db.run("RELEASE pending_ink")
                    try appendCaptured(PendingInk(page:item.page,stroke:item.stroke,document:item.document,stamp:nil))
                    audioDropped = true
                } catch {
                    try db.run("ROLLBACK TO pending_ink")
                    try db.run("RELEASE pending_ink")
                    throw error
                }
            }
            return InkAppendReport(saved:items.count,audioDropped:audioDropped)
        }
    }

    private func appendCaptured(_ item:PendingInk) throws {
        let captured = item.page, document = item.document
        let pageID = Value.text(captured.id.uuidString), owner = Value.text(document.uuidString)
        guard try db.query("SELECT 1 FROM pages JOIN library USING(doc) WHERE pages.id=? AND doc=? AND trashed=0",
                           [pageID,owner],read:{ _ in true }).first == true else {
            throw NoteError.invalid("原页面已搬移或删除。笔迹仍在保存队列中，请先恢复页面。")
        }
        let version = try db.query("PRAGMA data_version") { sqlite3_column_int64($0,0) }.first
        let current: NotePage
        if let cache = inkPageCache, cache.document == document, cache.page.id == captured.id, cache.dataVersion == version {
            current = cache.page
        } else {
            guard let value = try notebook(document).pages.first(where:{ $0.id == captured.id }),let version else {
                throw NoteError.invalid("无法读取笔迹目标页")
            }
            inkPageCache = (document,value,version)
            current = value
        }
        guard current.physicalMapping == captured.physicalMapping else { throw NoteError.invalid("笔迹目标页的原始坐标系已改变") }
        let before = captured.mapping, after = current.mapping
        if before == after {
            try insert(item.stroke,on:current.id,time:item.stamp)
        } else {
            let angle = Double(after.rotation-before.rotation) * .pi / 180
            let origin = after.canonical(before.source(Point(0,0)))
            let turned = try angle == 0 ? item.stroke : item.stroke.rotated(by:angle,around:Point(0,0))
            try insert(turned.translated(by:origin),on:current.id,time:item.stamp)
        }
    }

    /// Import the recording as a new blank page, preserving this version's geometry.
    public func importRecording(title: String, pageMapping: PageMapping, strokes: [Stroke], folder: UUID? = nil) throws -> Notebook {
        let page = NotePage(mapping: pageMapping, sourceIndex: nil)
        let note = Notebook(title: title, sourceHash: nil, pages: [page])
        try db.transaction {
            try insert(note, folder: folder)
            for stroke in strokes { try insert(stroke, on: page.id) }
        }
        return note
    }
    private func insert(_ stroke: Stroke, on page: UUID,time:AudioStamp? = nil) throws {
        let id = Value.text(stroke.id.uuidString), pageID = Value.text(page.uuidString)
        let payload = try encoder.encode(stroke)
        if let existing = try db.query("SELECT payload FROM strokes WHERE id=? AND page=?", [id, pageID],
                                       read: { Database.data($0) }).first {
            guard try decoder.decode(Stroke.self, from: existing) == stroke else { throw NoteError.invalid("笔画 ID 冲突") }
            return
        }
        try db.run("INSERT INTO strokes VALUES(?,?,?)", [id, pageID, .blob(payload)])
        try db.run("UPDATE docs SET revision=revision+1 WHERE id=(SELECT doc FROM pages WHERE id=?)", [pageID])
        try db.run("""
            INSERT INTO operations(id,doc,revision,command,target,inverse)
            SELECT ?,id,revision,'addStroke',?,'removeStroke' FROM docs WHERE id=(SELECT doc FROM pages WHERE id=?)
            """, [id, id, pageID])
        try linkOperation(stroke.id,on:page,stroke:stroke.id,time:time)
        try bumpStructure(page: page)
    }
    public func strokes(on page: UUID) throws -> [Stroke] {
        try db.query("SELECT payload FROM ordered_ink WHERE page=? ORDER BY paintOrder,branchOrder", [.text(page.uuidString)]) {
            try decoder.decode(Stroke.self, from: Database.data($0))
        }
    }
    public func textBoxes(on page: UUID) throws -> [TextBox] {
        try db.query("SELECT payload FROM text_boxes WHERE page=? ORDER BY rowid",[.text(page.uuidString)]) {
            try decoder.decode(TextBox.self,from:Database.data($0))
        }
    }

    public func pageContent(on page: UUID) throws -> PageContent {
        try db.transaction(write:false) {
            try readContent(on:page)
        }
    }

    func insertText(_ box: TextBox, on page: UUID) throws {
        try db.run("INSERT INTO text_boxes(id,page,payload) VALUES(?,?,?)",
                   [.text(box.id.uuidString),.text(page.uuidString),.blob(try encoder.encode(box))])
    }

    func committedPage(_ page:NotePage) throws -> CommittedPage {
        let content = try readContent(on:page.id)
        return CommittedPage(page:page,strokes:content.strokes,textBoxes:content.textBoxes,images:content.images,
                             shapes:content.shapes,layerOrder:content.layerOrder,lockedRefs:content.lockedRefs)
    }

    public func snapshot(_ documentID: UUID, pages selectedIDs: [UUID]? = nil) throws -> DocumentSnapshot {
        try db.transaction(write: false) {
            guard let (note, revision) = try db.query("SELECT metadata, revision FROM docs JOIN library ON doc=id WHERE id=? AND trashed=0", [.text(documentID.uuidString)], read: {
                (try decoder.decode(Notebook.self, from: Database.data($0)), Int(sqlite3_column_int64($0, 1)))
            }).first else { throw NoteError.invalid("找不到文档") }
            let pages: [NotePage]
            if let selectedIDs {
                guard !selectedIDs.isEmpty, Set(selectedIDs).count == selectedIDs.count else { throw NoteError.invalid("导出选页为空或重复") }
                let byID = Dictionary(uniqueKeysWithValues:note.pages.map { ($0.id,$0) })
                pages = try selectedIDs.map { id in
                    guard let page = byID[id] else { throw NoteError.invalid("导出选页已不存在") }
                    return page
                }
            } else { pages = note.pages }
            let selection = Notebook(id:note.id,title:note.title,sourceHash:note.sourceHash,pages:pages,coverPageID:note.coverPageID.flatMap { id in pages.contains(where:{ $0.id == id }) ? id : nil },contents:note.contents?.projected(onto:Set(pages.map(\.id))))
            let audio = try audioClips(in:documentID)
            let includedPages = Set(pages.map(\.id))
            let cues = try audio.flatMap { try audioCues(for:$0.id) }.filter { includedPages.contains($0.page) }
            return DocumentSnapshot(document:selection,revision:revision,pages:try pages.map(committedPage),audio:audio,cues:cues,tags:try tags(for:documentID))
        }
    }
}
