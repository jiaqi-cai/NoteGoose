import CSQLite
import DocumentCore
import Foundation

extension Optional where Wrapped == UUID {
    var sqlValue: Value { map { .text($0.uuidString) } ?? .null }
}

extension NotebookStore {
    public func documentContaining(page:UUID) throws -> UUID {
        guard let id = try db.query("SELECT pages.doc FROM pages JOIN library USING(doc) WHERE pages.id=? AND trashed=0",
            [.text(page.uuidString)],read:{ UUID(uuidString:String(cString:sqlite3_column_text($0,0))) }).first ?? nil else {
            throw NoteError.invalid("链接的目标页已移除或未导入此资料库")
        }
        return id
    }

    public func notebook(_ id: UUID) throws -> Notebook {
        guard let note = try db.query("SELECT metadata FROM docs JOIN library ON doc=id WHERE id=? AND trashed=0",
                                      [.text(id.uuidString)], read: { try decoder.decode(Notebook.self, from: Database.data($0)) }).first
        else { throw NoteError.invalid("笔记本已移除或在回收站中") }
        return note
    }

    func tags(for id:UUID) throws -> [String] {
        try db.query("SELECT title FROM library_tags WHERE doc=? ORDER BY key",[.text(id.uuidString)]) { String(cString:sqlite3_column_text($0,0)) }
    }

    func insertTag(_ name:String,into id:UUID) throws {
        let title = try LibraryTag.title(name)
        try db.run("INSERT OR IGNORE INTO library_tags VALUES(?,?,?)",[.text(id.uuidString),.text(LibraryTag.key(title)),.text(title)])
    }

    private func libraryUUID(_ row:OpaquePointer,_ column:Int32) throws -> UUID {
        guard let value = sqlite3_column_text(row,column),let id = UUID(uuidString:String(cString:value)) else { throw NoteError.invalid("无效的资料库标识") }
        return id
    }
    private func parentID(_ row:OpaquePointer) throws -> UUID? {
        try sqlite3_column_type(row,1) == SQLITE_NULL ? nil : libraryUUID(row,1)
    }
    private func libraryFolders() throws -> [LibraryFolder] {
        try db.query("SELECT id,parent,name FROM folders ORDER BY name COLLATE NOCASE,id") {
            try LibraryFolder(id:libraryUUID($0,0),parent:parentID($0),name:String(cString:sqlite3_column_text($0,2)))
        }
    }
    public func catalog() throws -> LibraryCatalog {
        return try db.transaction(write:false) {
            let folders = try libraryFolders()
            let tagRows = try db.query("SELECT doc,title FROM library_tags ORDER BY doc,key") { row in
                try (libraryUUID(row,0),String(cString:sqlite3_column_text(row,1)))
            }
            let tags = Dictionary(grouping:tagRows,by:{ $0.0 }).mapValues { $0.map { $0.1 } }
            let entries = try libraryRows(tags:tags)
            return LibraryCatalog(folders: folders, entries: entries)
        }
    }

    /// Metadata for one package already resolved by the system browser.
    /// There is no reason to resolve the other packages' security bookmarks here.
    public func catalogEntry(forOpenedFile id:UUID) throws -> LibraryEntry? {
        try db.transaction(write:false) { try libraryRows(only:id,tags:[id:tags(for:id)]).first }
    }

    private func libraryRows(only target:UUID? = nil,tags:[UUID:[String]]) throws -> [LibraryEntry] {
        let columns = """
        SELECT doc,folder,title,trashed,(SELECT COUNT(*) FROM pages WHERE doc=library.doc),EXISTS(SELECT 1 FROM library_favorites WHERE doc=library.doc),(SELECT revision FROM docs WHERE id=library.doc)
        FROM library
        """
        let query = target == nil ? columns+" ORDER BY rowid DESC" : columns+" WHERE doc=?"
        return try db.query(query,target.map { [.text($0.uuidString)] } ?? []) { row in
            let id = try libraryUUID(row,0)
            return try LibraryEntry(id:id, folder: parentID(row), title: String(cString: sqlite3_column_text(row, 2)),
                             pageCount: Int(sqlite3_column_int64(row, 4)), trashed: sqlite3_column_int(row, 3) != 0,
                             favorite:sqlite3_column_int(row,5) != 0,tags:tags[id] ?? [],revision:Int(sqlite3_column_int64(row,6)))
        }
    }

    package static let didRestoreNotebook = Notification.Name("NoteGoose.didRestoreNotebook")

    public func perform(_ command: LibraryCommand) throws { try perform([command]) }

    public func perform(_ commands: [LibraryCommand]) throws {
        try db.transaction { for command in commands { try apply(command) } }
        // A batch may restore the same document before commit.
        var discarded = Set<UUID>(), restored = Set<UUID>()
        for command in commands {
            switch command {
            case .trash(let id): discarded.insert(id); restored.remove(id)
            case .restore(let id): discarded.remove(id); restored.insert(id)
            default: break
            }
        }
        for id in discarded { discardSearchIndex(for:id) }
        if !restored.isEmpty {
            NotificationCenter.default.post(name: Self.didRestoreNotebook, object: root)
        }
    }

    private func apply(_ command:LibraryCommand) throws {
        func name(_ text: String) throws -> String {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !value.contains("\0") else { throw NoteError.invalid("请输入有效名称") }
            return value
        }
        switch command {
        case let .createFolder(id, text, parent):
            guard id != parent else { throw NoteError.invalid("文件夹不能包含自身") }
            let title = try name(text)
            if try db.query("SELECT 1 FROM folders WHERE parent IS ? AND name=? COLLATE NOCASE",
                            [parent.sqlValue, .text(title)], read: { _ in true }).first == true {
                throw NoteError.invalid("此位置已有同名文件夹")
            }
            try db.run("INSERT INTO folders(id,parent,name) VALUES(?,?,?)", [.text(id.uuidString),parent.sqlValue,.text(title)])
        case let .moveFolder(id,to:parent):
            let folders = try libraryFolders()
            guard LibraryCatalog(folders:folders).canMoveFolder(id,to:parent) else { throw NoteError.invalid("请选择其他文件夹，且不能移入自身或子文件夹") }
            try db.run("UPDATE folders SET parent=? WHERE id=?",[parent.sqlValue,.text(id.uuidString)])
        case let .renameFolder(id,newName):
            guard try db.query("SELECT 1 FROM folders WHERE id=?",[.text(id.uuidString)],read:{ _ in true }).first == true else {
                throw NoteError.invalid("文件夹已不存在")
            }
            try db.run("UPDATE folders SET name=? WHERE id=?",[.text(try name(newName)),.text(id.uuidString)])
        case let .setCover(id,page):
            var note = try notebook(id)
            if let page,!note.pages.contains(where:{ $0.id == page }) { throw NoteError.invalid("封面页已移出笔记本") }
            guard note.coverPageID != page else { return }
            let before = note
            note.coverPageID = page
            var state = try ensureMergeState(for: id, note: before)
            try bumpStructure(document: id)
            state.clock = SyncVersionVector(try structureClock(for: id).values)
            try state.noteMetadataChanges(from: before, to: note)
            try saveMergeState(state, for: id)
            try db.run("UPDATE docs SET metadata=?,revision=revision+1 WHERE id=?",[.blob(try encoder.encode(note)),.text(id.uuidString)])
        case let .favorite(id,enabled):
            _ = try notebook(id)
            try db.run(enabled ? "INSERT OR IGNORE INTO library_favorites VALUES(?)" : "DELETE FROM library_favorites WHERE doc=?",[.text(id.uuidString)])
        case let .addTag(id,title):
            _ = try notebook(id)
            try insertTag(title,into:id)
            try db.run("UPDATE docs SET revision=revision+1 WHERE id=? AND changes()>0",[.text(id.uuidString)])
        case let .removeTag(id,title):
            _ = try notebook(id)
            try db.run("DELETE FROM library_tags WHERE doc=? AND key=?",[.text(id.uuidString),.text(LibraryTag.key(title))])
            try db.run("UPDATE docs SET revision=revision+1 WHERE id=? AND changes()>0",[.text(id.uuidString)])
        case let .rename(id, text):
            let current = try notebook(id), title = try name(text)
            guard current.title != title else { return }
            let renamed = Notebook(id: id, title: title, sourceHash: current.sourceHash, pages: current.pages,coverPageID:current.coverPageID,contents:current.contents)
            try db.run("UPDATE docs SET metadata=?,revision=revision+1 WHERE id=?", [.blob(try encoder.encode(renamed)), .text(id.uuidString)])
            try db.run("UPDATE library SET title=? WHERE doc=?", [.text(title), .text(id.uuidString)])
        case let .move(id, folder):
            _ = try notebook(id)
            try db.run("UPDATE library SET folder=? WHERE doc=?", [folder.sqlValue, .text(id.uuidString)])
        case let .copy(id, newID):
            try copyNotebook(id, newID: newID)
        case let .trash(id), let .restore(id):
            guard try db.query("SELECT 1 FROM library WHERE doc=?", [.text(id.uuidString)], read: { _ in true }).first == true
            else { throw NoteError.invalid("找不到笔记本") }
            if case .trash = command {
                try db.run("UPDATE library SET trashed=1 WHERE doc=?", [.text(id.uuidString)])
            } else {
                try db.run("UPDATE library SET trashed=0 WHERE doc=?", [.text(id.uuidString)])
            }
        }
    }

    private func copyNotebook(_ id: UUID, newID: UUID) throws {
        let destination = Value.text(newID.uuidString), source = Value.text(id.uuidString)
        if try db.query("SELECT 1 FROM library WHERE doc=? AND copiedFrom=?", [destination, source], read: { _ in true }).first == true { return }
        let original = try notebook(id)
        let pages = original.pages.map { NotePage(mapping: $0.mapping, sourceIndex: $0.sourceIndex,
            hasSourceAnnotations: $0.hasSourceAnnotations, template: $0.template, assetHash: $0.assetHash, originalMapping:$0.originalMapping,retainedCrop:$0.retainedCrop).withBookmarks(($0.bookmarks ?? []).map { $0.withID(UUID()) }) }
        let pageMap = Dictionary(uniqueKeysWithValues:zip(original.pages.map(\.id),pages.map(\.id)))
        let cover = original.pages.firstIndex(where:{ $0.id == original.coverPageID }).map { pages[$0].id }
        let copy = Notebook(id: newID, title: original.title + String(localized: " 副本"), sourceHash: original.sourceHash, pages: pages,coverPageID:cover,contents:original.contents?.projected(onto:Set(pageMap.keys),remapping:pageMap))
        try insert(copy, folder: nil)
        try db.run("UPDATE library SET folder=(SELECT folder FROM library WHERE doc=?),copiedFrom=? WHERE doc=?", [source,source,destination])
        try db.run("INSERT INTO library_tags SELECT ?,key,title FROM library_tags WHERE doc=?",[destination,source])
        for hash in Set(pages.compactMap(\.assetHash)) {
            try db.run("INSERT INTO document_assets(doc,hash) VALUES(?,?)", [destination, .text(hash)])
        }
        let clips = try audioClips(in:id)
        var objectMap = [UUID:UUID]()
        for (before, after) in zip(original.pages, pages) {
            let mapped = try copyObjects(from:before.id,to:after.id,pageMap:pageMap)
            if !clips.isEmpty { objectMap.merge(mapped) { old,_ in old } }
        }
        for source in clips {
            let clone = DocumentAudio(name:source.name,resource:source.resource)
            try insertClip(clone,in:newID)
            for cue in try audioCues(for:source.id) {
                guard let page = pageMap[cue.page] else { continue }
                let stroke = cue.stroke.flatMap { objectMap[$0] }
                try insertCue(AudioCue(id:stroke ?? UUID(),page:page,stroke:stroke,
                                       time:AudioStamp(clip:clone.id,offsetMS:cue.time.offsetMS)))
            }
        }
    }
}

extension NotebookStore {
    /// Read only text objects from current pages; ink and image payloads remain on disk.
    public func searchTextBoxes(in document: UUID, matching query: String, limit: Int) throws -> [(UUID, TextBox)] {
        guard !query.isEmpty, limit > 0 else { return [] }
        var found = [(UUID,TextBox)]()
        var after: Int64 = 0
        repeat {
            try Task.checkCancellation()
            let rows = try db.query("""
                SELECT b.rowid,b.page,b.payload FROM text_boxes b JOIN pages p ON p.id=b.page
                JOIN library l ON l.doc=p.doc WHERE p.doc=? AND l.trashed=0 AND b.rowid>?
                ORDER BY b.rowid LIMIT 64
                """,[.text(document.uuidString),.int(after)]) { row in
                    (sqlite3_column_int64(row,0),UUID(uuidString:String(cString:sqlite3_column_text(row,1))),Database.data(row,2))
                }
            for (row,page,data) in rows {
                guard let page else { throw NoteError.invalid("文字框页面标识无效") }
                after = row
                let box = try decoder.decode(TextBox.self,from:data)
                if box.text.range(of:query,options:[.caseInsensitive,.widthInsensitive]) != nil {
                    found.append((page,box))
                    if found.count == limit { return found }
                }
            }
            if rows.count < 64 { return found }
        } while true
    }
}
