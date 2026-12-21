import AudioEngine
import ImageEngine
import TextEngine
import InkGeometry
import CSQLite
import DocumentCore
import ObjectEngine
import Foundation

private struct RemovedStroke: Codable {
    let id: UUID
    let payload: Data
}

private struct SavedPage: Codable {
    let lockedRefs: Set<LayerRef>?
    let page: NotePage
    let index: Int
    let ink: [RemovedStroke]
    let layers: [LayerRef]?
    let shapes: [PageShape]?
    let images: [PageImage]?
    let textBoxes: [TextBox]?
}

private struct RedoEntry: Codable {
    let effect: PageInverse
    let focus: UUID
}

private enum PageInverse: Codable {
    case transfer(PageTransfer, forward:Bool)
    case contents(page:UUID,value:NotebookContents?)
    case bookmarks(page:UUID,rows:[ReadingBookmark])
    case link(page:UUID,ref:LayerRef,target:ObjectLink?)
    case audio(page:UUID,clip:DocumentAudio,install:Bool,cues:[AudioCue])
    case locks(page:UUID, refs:Set<LayerRef>)
    case objects(page: UUID, remove: [LayerRef], install: [PageObject], order: [LayerRef])
    case move(UUID, to: Int)
    case removeBatch([UUID], anchor: UUID)
    case pageOrder([UUID], focus:UUID)
    case exchangeInk(page: UUID, remove: [UUID], insert: [RemovedStroke])
    case replaceInk(page: UUID, with: [RemovedStroke])
    case restoreStrokes(page: UUID, removed: [RemovedStroke])
    case removeStrokes(page: UUID, ids: [UUID])
    case pageGeometry(NotePage, objects: [PageObject])
    case layers(page: UUID, slots: [LayerRef])
    case shape(page: UUID, id: UUID, value: PageShape?)
    case image(page: UUID, id: UUID, value: PageImage?)
    case textBox(page: UUID, id: UUID, value: TextBox?)
    case restorePages([SavedPage])
    case remove(UUID)
    case restore(NotePage, at: Int, strokes: [Stroke])

    /// Pages whose committed content (strokes or objects) may change when this
    /// effect is applied. Geometry, order and metadata alone never require
    /// re-encoding every page's content.
    var contentPages: Set<UUID> {
        switch self {
        case let .link(page, _, _), let .locks(page, _), let .objects(page, _, _, _),
             let .exchangeInk(page, _, _), let .replaceInk(page, _),
             let .restoreStrokes(page, _), let .removeStrokes(page, _),
             let .layers(page, _), let .shape(page, _, _), let .image(page, _, _),
             let .textBox(page, _, _):
            return [page]
        case let .pageGeometry(page, _), let .restore(page, _, _):
            return [page.id]
        case let .restorePages(saved):
            return Set(saved.map(\.page.id))
        default:
            return []
        }
    }
}

private func contentPages(for command: PageCommand) -> Set<UUID>? {
    switch command {
    case .editContents, .updateBookmark, .move, .insert, .insertPDF, .duplicate,
         .insertTemplate, .duplicatePages, .movePages, .deletePages, .delete,
         .attachAudio, .removeAudio, .undo, .redo:
        return []
    case .transferPages:
        // Transferred pages keep their verified content; a fresh replacement
        // page has no stamp yet and is hashed individually by the caller.
        return []
    case let .resizePage(page, _), let .rotatePage(page, _),
         let .translateStrokes(page, _, _), let .highlightPassage(page, _, _, _, _),
         let .partialErase(page, _, _, _, _), let .recolorObjects(page, _, _),
         let .rotateObjects(page, _, _), let .scaleObjects(page, _, _),
         let .moveObjects(page, _, _), let .deleteObjects(page, _),
         let .insertElement(page, _), let .pasteObjects(page, _),
         let .pasteInk(page, _), let .setObjectLink(page, _, _),
         let .setLocked(page, _, _), let .recognizeShape(page, _),
         let .createShape(page, _), let .moveShape(page, _, _),
         let .placeLayer(page, _, _, _), let .reorderLayer(page, _, _, _),
         let .scaleShape(page, _, _), let .insertImage(page, _),
         let .moveImage(page, _, _), let .scaleImage(page, _, _),
         let .createTextBox(page, _), let .updateTextBox(page, _, _),
         let .scaleInk(page, _, _), let .recolorInk(page, _, _),
         let .deleteInk(page, _), let .eraseStrokes(page, _):
        return [page]
    }
}

private struct PageOperation: Codable {
    let request: PageCommand
    let focus: UUID
    let inverse: PageInverse?

    var selection: [LayerRef] {
        switch request {
        case let .setObjectLink(_,ref,_): return [ref]
        case let .setLocked(_,refs,_), let .moveObjects(_,refs,_), let .rotateObjects(_,refs,_), let .scaleObjects(_,refs,_), let .recolorObjects(_,refs,_): return refs
        case .pasteObjects, .insertElement, .recognizeShape:
            if case let .objects(_,refs,_,_) = inverse { return refs }
            return []
        case .pasteInk:
            if case let .removeStrokes(_, ids) = inverse { return ids.map { LayerRef(.ink,$0) } }
            return []
        case let .translateStrokes(_, ids, _), let .recolorInk(_, ids, _), let .scaleInk(_, ids, _): return ids.map { LayerRef(.ink,$0) }
        default: return []
        }
    }
}

extension NotebookStore {
    // A deletion received from another device is not a local undo command.
    // Keep the historical add, but skip it until that stroke is present again.
    private static let undoCandidate = """
        doc=? AND undoneBy IS NULL AND command NOT IN ('undo','redo')
        AND (command!='addStroke' OR EXISTS (
            SELECT 1 FROM strokes s JOIN pages p ON p.id=s.page
            WHERE s.id=operations.target AND p.doc=operations.doc))
        """

    public func canUndo(_ document: UUID) throws -> Bool {
        try db.query("SELECT 1 FROM operations WHERE \(Self.undoCandidate) LIMIT 1",
                     [.text(document.uuidString)]) { _ in true }.first ?? false
    }

    public func canRedo(_ document: UUID) throws -> Bool {
        try db.query("SELECT 1 FROM redo_stack WHERE doc=? LIMIT 1", [.text(document.uuidString)]) { _ in true }.first ?? false
    }

    /// Let the editor validate the other notebook's original permissions before opening a write transaction.
    public func transferPartner(of document:UUID,for command:PageCommand) throws -> Notebook? {
        let sql: String
        switch command {
        case let .transferPages(_,to:target,before:_): return try notebook(target)
        case .undo:
            sql = "SELECT COALESCE(target,''),command FROM operations WHERE \(Self.undoCandidate) ORDER BY revision DESC LIMIT 1"
        case .redo:
            sql = "SELECT COALESCE(op.target,''),op.command FROM redo_stack r JOIN operations op ON op.id=r.operation WHERE r.doc=? ORDER BY r.undoRevision DESC LIMIT 1"
        default: return nil
        }
        let row = try db.query(sql,[.text(document.uuidString)]) {
            (String(cString:sqlite3_column_text($0,0)),String(cString:sqlite3_column_text($0,1)))
        }.first
        guard let row, row.1 == "transferPages" else { return nil }
        guard let id = try db.query("SELECT doc FROM operations WHERE id=?",[.text(row.0)],read:{
            UUID(uuidString:String(cString:sqlite3_column_text($0,0)))
        }).first ?? nil else { throw NoteError.invalid("缺少另一笔记本的搬移历史") }
        return try notebook(id)
    }

    public func edit(_ expected: Notebook, _ command: PageCommand, requestID: UUID = UUID(), external: PreparedPDF? = nil, image: ImageSource? = nil,audio:PreparedAudio? = nil,time:AudioStamp? = nil, validatedPeers:[Notebook]? = nil) throws -> PageEditResult {
        inkPageCache = nil
        return try db.transaction {
            let document = Value.text(expected.id.uuidString)
            let current = try notebook(expected.id)
            let identity = Value.text(requestID.uuidString)
            if let data = try db.query("SELECT detail FROM operations WHERE id=? AND doc=?", [identity, document],
                                       read: { Database.data($0) }).first {
                let previous = try decoder.decode(PageOperation.self, from: data)
                guard previous.request == command else { throw NoteError.invalid("命令 ID 冲突") }
                let focus = current.pages.contains { $0.id == previous.focus } ? previous.focus : current.pages[0].id
                return PageEditResult(notebook:current,focus:focus,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id),selectedRefs:previous.selection)
            }
            guard expected.pages == current.pages else { throw NoteError.invalid("页序已改变，请重新选择页面") }
            if let validatedPeers {
                let actual = try transferPartner(of:current.id,for:command)
                guard actual.map({ [$0] }) ?? [] == validatedPeers else { throw NoteError.invalid("目标笔记本已改变，请重新选择") }
            }
            var contents = current.contents
            var pages = current.pages
            func journalPeer(_ move:PageTransfer,command:PageCommand,name:String,forward:Bool,inverse:PageInverse?) throws {
                let peer = move.peer(of:current.id)
                let original = name == "transferPages"
                let op = PageOperation(request:command,focus:move.focus(in:peer,forward:forward),inverse:inverse)
                try db.run("""
                    INSERT INTO operations(id,doc,revision,command,target,detail)
                    SELECT ?,id,revision,?,?,? FROM docs WHERE id=?
                    """,[.text((original ? move.operation(in:peer) : UUID()).uuidString),.text(name),
                         .text((original ? move.operation(in:current.id) : move.operation(in:peer)).uuidString),
                         .blob(try encoder.encode(op)),.text(peer.uuidString)])
            }
            func index(_ id: UUID) throws -> Int {
                guard let i = pages.firstIndex(where:{ $0.id == id }) else { throw NoteError.invalid("页面不在本文档中") }
                return i
            }
            func move(_ id: UUID, to destination: Int) throws -> Int {
                let old = try index(id)
                guard pages.indices.contains(destination) else { throw NoteError.invalid("目标页码越界") }
                let page = pages.remove(at:old)
                pages.insert(page,at:destination)
                return old
            }
            func remove(_ id: UUID) throws -> UUID {
                guard pages.count > 1 else { throw NoteError.invalid("文档需要保留至少一页") }
                let i = try index(id)
                try recordStructureTombstone(document: current.id, page: pages[i])
                try db.run("DELETE FROM strokes WHERE page=?", [.text(id.uuidString)])
                try db.run("DELETE FROM pages WHERE id=? AND doc=?", [.text(id.uuidString),document])
                pages.remove(at:i)
                return pages[min(i,pages.count-1)].id
            }
            func install(_ page: NotePage, at i: Int, strokes: [Stroke]) throws {
                guard (0...pages.count).contains(i) else { throw NoteError.invalid("恢复页序无效") }
                try db.run("INSERT INTO pages(id,doc) VALUES(?,?)", [.text(page.id.uuidString),document])
                for stroke in strokes {
                    try db.run("INSERT INTO strokes(id,page,payload) VALUES(?,?,?)",
                               [.text(stroke.id.uuidString),.text(page.id.uuidString),.blob(try encoder.encode(stroke))])
                }
                pages.insert(page,at:i)
            }

            func selectedPages(_ ids: [UUID]) throws -> [NotePage] {
                let unique = Set(ids)
                let selected = pages.filter { unique.contains($0.id) }
                guard !ids.isEmpty, unique.count == ids.count, selected.count == ids.count else {
                    throw NoteError.invalid("所选页面已改变，请重新选择")
                }
                return selected
            }
            func duplicate(_ originals: [NotePage], after anchor: UUID) throws -> [UUID] {
                let copies = originals.map { original in
                    NotePage(mapping:original.mapping,sourceIndex:original.sourceIndex,
                             hasSourceAnnotations:original.hasSourceAnnotations,template:original.template,
                             assetHash:original.assetHash,originalMapping:original.originalMapping,retainedCrop:original.retainedCrop)
                        .withBookmarks((original.bookmarks ?? []).map { $0.withID(UUID()) })
                }
                let start = try index(anchor)+1
                let pageMap = Dictionary(uniqueKeysWithValues:zip(originals.map(\.id),copies.map(\.id)))
                for (offset,copy) in copies.enumerated() {
                    try install(copy,at:start+offset,strokes:[])
                    try copyObjects(from:originals[offset].id,to:copy.id,pageMap:pageMap)
                }
                return copies.map(\.id)
            }
            func savedPage(_ id: UUID) throws -> SavedPage {
                let i = try index(id)
                let ink = try db.query("SELECT id,payload FROM ordered_ink WHERE page=? ORDER BY paintOrder,branchOrder",
                                       [.text(id.uuidString)]) { row in
                    guard let id = UUID(uuidString:String(cString:sqlite3_column_text(row,0))) else { throw NoteError.invalid("笔画身份无效") }
                    return RemovedStroke(id:id, payload:Database.data(row,1))
                }
                return SavedPage(lockedRefs:try objectLocks(on:id),page:pages[i], index:i, ink:ink,layers:try layerSlots(id),shapes:try shapes(on:id),images:try images(on:id),textBoxes:try textBoxes(on:id))
            }
            func restoreInk(_ ink: [RemovedStroke], on page: UUID) throws {
                for item in ink {
                    try db.run("INSERT INTO strokes(id,page,payload) VALUES(?,?,?)",
                               [.text(item.id.uuidString), .text(page.uuidString), .blob(item.payload)])
                }
            }
            func storedStroke(_ id: UUID, on page: UUID) throws -> RemovedStroke {
                let keys = [Value.text(id.uuidString), .text(page.uuidString)]
                guard let payload = try db.query("SELECT payload FROM strokes WHERE id=? AND page=?", keys,
                                                 read:{ Database.data($0) }).first else { throw NoteError.invalid("笔画已改变，请重新选择") }
                return RemovedStroke(id:id, payload:payload)
            }
            func updateInk(_ item: RemovedStroke, on page: UUID) throws {
                try db.run("UPDATE strokes SET payload=? WHERE id=? AND page=?",
                           [.blob(item.payload), .text(item.id.uuidString), .text(page.uuidString)])
            }
            func apply(_ effect: PageInverse) throws -> (focus: UUID, reverse: PageInverse) {
                switch effect {
                case let .transfer(move,forward):
                    let peer = move.peer(of:current.id), peerOp = move.operation(in:peer)
                    let head = forward
                        ? "SELECT operation FROM redo_stack WHERE doc=? ORDER BY undoRevision DESC LIMIT 1"
                        : "SELECT id FROM operations WHERE \(Self.undoCandidate) ORDER BY revision DESC LIMIT 1"
                    guard try db.query(head,[.text(peer.uuidString)],read:{ String(cString:sqlite3_column_text($0,0)) }).first == peerOp.uuidString else {
                        throw NoteError.invalid(forward ? "请先重做另一本笔记中的前序编辑" : "请先撤销另一本笔记中较新的编辑")
                    }
                    pages = try applyTransfer(move,forward:forward,acting:current.id).pages
                    let reverse = PageInverse.transfer(move,forward:!forward)
                    if forward {
                        try db.run("UPDATE operations SET undoneBy=NULL WHERE id=?",[.text(peerOp.uuidString)])
                        try db.run("DELETE FROM redo_stack WHERE operation=?",[.text(peerOp.uuidString)])
                    } else {
                        let entry = RedoEntry(effect:reverse,focus:move.focus(in:peer,forward:true))
                        try db.run("INSERT INTO redo_stack(doc,undoRevision,operation,forward) SELECT id,revision,?,? FROM docs WHERE id=?",
                            [.text(peerOp.uuidString),.blob(try encoder.encode(entry)),.text(peer.uuidString)])
                        try db.run("UPDATE operations SET undoneBy=? WHERE id=?",[identity,.text(peerOp.uuidString)])
                    }
                    try journalPeer(move,command:forward ? .redo : .undo,name:forward ? "redo" : "undo",forward:forward,inverse:nil)
                    return (move.focus(in:current.id,forward:forward),reverse)
                case let .contents(page,value):
                    _ = try index(page)
                    let previous = contents
                    contents = value
                    return (page,.contents(page:page,value:previous))
                case let .bookmarks(page,rows):
                    let i = try index(page),old = pages[i].bookmarks ?? []
                    pages[i] = pages[i].withBookmarks(rows)
                    return (page,.bookmarks(page:page,rows:old))
                case let .link(page,ref,target):
                    _ = try index(page)
                    let content = try readContent(on:page)
                    guard let old = content.objects.first(where:{ $0.ref == ref }) else { throw NoteError.invalid("链接对象已移除") }
                    _ = try exchangeObjects(on:page,remove:[ref],install:[old.linked(to:target)],order:selectionSlots(content),preserveSlots:true)
                    return (page,.link(page:page,ref:ref,target:old.link))
                case let .audio(page,clip,install,cues):
                    _ = try index(page)
                    if install {
                        guard try Self.hash(audioURL(clip.resource.hash)) == clip.resource.hash else { throw NoteError.invalid("音频原件缺失或已损坏") }
                        try insertClip(clip,in:current.id)
                        for cue in cues { try insertCue(cue) }
                        return (page,.audio(page:page,clip:clip,install:false,cues:[]))
                    }
                    let removed = try audioCues(for:clip.id)
                    try db.run("DELETE FROM doc_audio WHERE id=? AND doc=?",[.text(clip.id.uuidString),document])
                    return (page,.audio(page:page,clip:clip,install:true,cues:removed))
                case let .locks(page,refs):
                    _ = try index(page)
                    let previous = try objectLocks(on:page)
                    try setObjectLocks(refs,on:page)
                    return (page,.locks(page:page,refs:previous))
                case let .pageOrder(ids,focus):
                    let previous = pages.map(\.id)
                    let lookup = Dictionary(uniqueKeysWithValues:pages.map { ($0.id,$0) })
                    guard ids.count == previous.count, Set(ids) == Set(previous), lookup[focus] != nil else {
                        throw NoteError.invalid("恢复页序与当前笔记本不一致")
                    }
                    pages = ids.compactMap { lookup[$0] }
                    return (focus,.pageOrder(previous,focus:focus))
                case let .move(id,to:destination):
                    return (id, .move(id,to:try move(id,to:destination)))
                case .remove(let id):
                    let saved = try savedPage(id)
                    return (try remove(id), .restorePages([saved]))
                case let .removeBatch(ids,anchor):
                    _ = try index(anchor)
                    guard !ids.isEmpty, !ids.contains(anchor) else { throw NoteError.invalid("插页历史无效") }
                    let saved = try ids.map(savedPage)
                    for id in ids { _ = try remove(id) }
                    return (anchor, .restorePages(saved))
                case .restorePages(let saved):
                    guard let first = saved.first, let anchor = pages.first?.id else { throw NoteError.invalid("页历史为空") }
                    for entry in saved.sorted(by: { $0.index < $1.index }) {
                        try verifyUndoSource(entry.page, in:current)
                        try install(entry.page, at:entry.index, strokes:[])
                        try restoreInk(entry.ink, on:entry.page.id)
                        for shape in entry.shapes ?? [] { try insertShape(shape,on:entry.page.id) }
                        for object in entry.images ?? [] { try insertImage(object,on:entry.page.id) }
                        for box in entry.textBoxes ?? [] { try insertText(box,on:entry.page.id) }
                        if let locks = entry.lockedRefs { try setObjectLocks(locks,on:entry.page.id) }
                        if let layers = entry.layers { try setLayerSlots(layers,on:entry.page.id) }
                    }
                    return (first.page.id, saved.count == 1 ? .remove(first.page.id) : .removeBatch(saved.map { $0.page.id }, anchor:anchor))
                case let .restore(page,at:slot,strokes:ink):
                    // v2–v6 deletion records stored decoded strokes.
                    try verifyUndoSource(page, in:current)
                    try install(page,at:slot,strokes:ink)
                    return (page.id, .remove(page.id))
                case let .objects(page,remove,install,order):
                    _ = try index(page)
                    let prior = try exchangeObjects(on:page,remove:remove,install:install,order:order)
                    return (page,.objects(page:page,remove:install.map(\.ref),install:prior.objects,order:prior.order))
                case let .exchangeInk(page, removeIDs, rows):
                    _ = try index(page)
                    let prior = try removeIDs.map { try storedStroke($0,on:page) }
                    for id in removeIDs {
                        try db.run("DELETE FROM strokes WHERE id=? AND page=?", [.text(id.uuidString),.text(page.uuidString)])
                    }
                    try restoreInk(rows,on:page)
                    return (page,.exchangeInk(page:page,remove:rows.map(\.id),insert:prior))
                case let .pageGeometry(page,objects):
                    let i = try index(page.id), previous = pages[i]
                    let content = try readContent(on:page.id)
                    let refs = objects.map(\.ref)
                    guard refs == content.objects.map(\.ref) else { throw NoteError.invalid("页面对象已改变") }
                    if !refs.isEmpty {
                        _ = try exchangeObjects(on:page.id,remove:refs,install:objects,order:selectionSlots(content),preserveSlots:true)
                    }
                    pages[i] = page
                    return (page.id,.pageGeometry(previous,objects:content.objects))
                case let .layers(page,slots):
                    _ = try index(page)
                    let previous = try layerSlots(page)
                    try setLayerSlots(slots,on:page)
                    return (page,.layers(page:page,slots:previous))
                case let .shape(page,id,value):
                    _ = try index(page)
                    let previous = try shapeObject(id,on:page)
                    let keys = [Value.text(id.uuidString),.text(page.uuidString)]
                    if let value {
                        if previous == nil { try insertShape(value,on:page) }
                        else { try db.run("UPDATE page_shapes SET payload=? WHERE id=? AND page=?", [.blob(try encoder.encode(value))]+keys) }
                    } else {
                        guard previous != nil else { throw NoteError.invalid("未找到形状") }
                        try db.run("DELETE FROM page_shapes WHERE id=? AND page=?",keys)
                    }
                    return (page,.shape(page:page,id:id,value:previous))
                case let .image(page,id,value):
                    _ = try index(page)
                    let previous = try imageObject(id,on:page)
                    if let object = value {
                        if previous == nil { try insertImage(object,on:page) }
                        else { try db.run("UPDATE page_images SET payload=? WHERE page=? AND id=?", [
                            .blob(try encoder.encode(object)),.text(page.uuidString),.text(id.uuidString)]) }
                    } else {
                        guard previous != nil else { throw NoteError.invalid("找不到图片对象") }
                        try db.run("DELETE FROM page_images WHERE page=? AND id=?",[.text(page.uuidString),.text(id.uuidString)])
                    }
                    return (page,.image(page:page,id:id,value:previous))
                case let .textBox(page,id,value):
                    _ = try index(page)
                    let keys = [Value.text(id.uuidString),.text(page.uuidString)]
                    let previous = try db.query("SELECT payload FROM text_boxes WHERE id=? AND page=?",keys) {
                        try decoder.decode(TextBox.self,from:Database.data($0))
                    }.first
                    if let value {
                        if previous == nil { try insertText(value,on:page) }
                        else {
                            try db.run("UPDATE text_boxes SET payload=? WHERE id=? AND page=?",
                                       [.blob(try encoder.encode(value))]+keys)
                        }
                    } else {
                        guard previous != nil else { throw NoteError.invalid("文字框已移除") }
                        try db.run("DELETE FROM text_boxes WHERE id=? AND page=?",keys)
                    }
                    return (page,.textBox(page:page,id:id,value:previous))
                case let .replaceInk(page, items):
                    _ = try index(page)
                    let prior = try items.map { try storedStroke($0.id, on:page) }
                    for item in items { try updateInk(item, on:page) }
                    return (page, .replaceInk(page:page, with:prior))
                case let .restoreStrokes(page,removed):
                    _ = try index(page)
                    try restoreInk(removed, on:page)
                    return (page, .removeStrokes(page:page, ids:removed.map(\.id)))
                case let .removeStrokes(page,ids):
                    _ = try index(page)
                    guard !ids.isEmpty, Set(ids).count == ids.count else { throw NoteError.invalid("笔画选区无效") }
                    let removed = try ids.map { id -> RemovedStroke in
                        let keys = [Value.text(id.uuidString), .text(page.uuidString)]
                        guard let payload = try db.query("SELECT payload FROM strokes WHERE id=? AND page=?", keys,
                                                         read:{ Database.data($0) }).first else { throw NoteError.invalid("笔画已改变，请重新选择") }
                        try db.run("DELETE FROM strokes WHERE id=? AND page=?", keys)
                        return RemovedStroke(id:id, payload:payload)
                    }
                    return (page, .restoreStrokes(page:page, removed:removed))
                }
            }

            let focus: UUID, inverse: PageInverse?, name: String, target: UUID
            var appliedEffect: PageInverse?
            try checkLockedTargets(command)
            switch command {
            case let .attachAudio(page,clip):
                _ = try index(page)
                guard let audio, audio.clip == clip else { throw NoteError.invalid("音频导入内容已变化") }
                try retainAudioFile(clip,from:audio.file)
                try insertClip(clip,in:current.id)
                if let draft = audio.recording {
                    guard draft.document == current.id else { throw NoteError.invalid("录音草稿属于其他笔记") }
                    try sealDraft(clip,in:current.id)
                }
                inverse = .audio(page:page,clip:clip,install:false,cues:[])
                focus = page; target = clip.id; name = "attachAudio"
            case let .removeAudio(page,id):
                guard let clip = try audioClips(in:current.id).first(where:{ $0.id == id }) else { throw NoteError.invalid("音频已移除") }
                inverse = try apply(.audio(page:page,clip:clip,install:false,cues:[])).reverse
                focus = page; target = id; name = "removeAudio"
            case let .setObjectLink(page,ref,link):
                try link?.validate()
                if case let .page(destination) = link { _ = try documentContaining(page:destination) }
                if try selectedObjects([ref],on:page).first?.link == link {
                    _ = try index(page)
                    return PageEditResult(notebook:current,focus:page,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id),selectedRefs:[ref])
                }
                inverse = try apply(.link(page:page,ref:ref,target:link)).reverse
                focus = page; target = ref.id; name = "setObjectLink"
            case let .setLocked(page,refs,locked):
                _ = try index(page)
                _ = try selectedObjects(refs,on:page)
                let prior = try objectLocks(on:page)
                let after = locked ? prior.union(refs) : prior.subtracting(refs)
                if prior == after {
                    return PageEditResult(notebook:current,focus:page,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id),selectedRefs:refs)
                }
                try setObjectLocks(after,on:page)
                inverse = .locks(page:page,refs:prior)
                focus = page; target = page; name = "setLocked"
            case let .editContents(page,before,after):
                _ = try index(page)
                guard contents == before else { throw NoteError.invalid("目录已在另一窗口修改，请重新打开目录") }
                try after?.validate()
                let valid = Set(pages.map(\.id))
                guard after?.headings.allSatisfy({ $0.pageID.map(valid.contains) ?? true }) ?? true else {
                    throw NoteError.invalid("目录目标页已移除")
                }
                inverse = .contents(page:page,value:before)
                contents = after; focus = page; target = page; name = "editContents"
            case let .updateBookmark(page,before,after):
                let i = try index(page)
                var rows = pages[i].bookmarks ?? []
                guard let id = before?.id ?? after?.id, before == nil || after == nil || before?.id == after?.id,
                      rows.first(where:{ $0.id == id }) == before else { throw NoteError.invalid("书签已改变，请重新打开") }
                if let after {
                    try after.validate(on:pages[i])
                    if let slot = rows.firstIndex(where:{ $0.id == id }) { rows[slot] = after }
                    else {
                        guard !pages.contains(where:{ $0.bookmarks?.contains(where:{ $0.id == id }) == true }) else { throw NoteError.invalid("重复书签身份") }
                        rows.append(after)
                    }
                } else { rows.removeAll { $0.id == id } }
                if before == after {
                    return PageEditResult(notebook:current,focus:page,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id))
                }
                inverse = try apply(.bookmarks(page:page,rows:rows)).reverse
                focus = page; target = id; name = "updateBookmark"
            case let .resizePage(id,bounds):
                let original = pages[try index(id)]
                let page = try original.resized(to:bounds)
                if page.mapping == original.mapping {
                    return PageEditResult(notebook:current,focus:id,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id))
                }
                let delta = page.mapping.canonical(original.mapping.source(Point(0,0)))
                let objects = try readContent(on:id).objects.map {
                    try delta == Point(0,0) ? $0 : $0.transformed(scale:1,about:Point(0,0),delta:delta,copy:false)
                }
                inverse = try apply(.pageGeometry(page,objects:objects)).reverse
                focus = id; target = id; name = "resizePage"
            case let .rotatePage(id,clockwise):
                let original = pages[try index(id)], before = original.mapping
                let after = try PageMapping(crop:before.crop,rotation:before.rotation+(clockwise ? 90 : -90))
                let page = NotePage(id:id,mapping:after,sourceIndex:original.sourceIndex,
                    hasSourceAnnotations:original.hasSourceAnnotations,template:original.template,assetHash:original.assetHash,
                    originalMapping:after == original.physicalMapping ? nil : original.physicalMapping,retainedCrop:original.retainedCrop).withBookmarks(original.bookmarks ?? [])
                let pivot = (clockwise ? before.height : before.width)/2
                let objects = try readContent(on:id).objects.map {
                    try $0.rotated(by:clockwise ? .pi/2 : -.pi/2,around:Point(pivot,pivot))
                }
                inverse = try apply(.pageGeometry(page,objects:objects)).reverse
                focus = id; target = id; name = "rotatePage"
            case let .move(id,to:destination):
                let old = try move(id,to:destination)
                if old == destination { return PageEditResult(notebook:current,focus:id,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id)) }
                focus = id; target = id; inverse = .move(id,to:old); name = "movePage"
            case let .insert(anchor, side, template):
                let i = try index(anchor)
                let upright = pages[i].mapping
                let mapping = try PageMapping(crop:PageBox(width:upright.width, height:upright.height))
                let page = NotePage(mapping:mapping, sourceIndex:nil, template:template)
                try install(page, at:side == .before ? i : i+1, strokes:[])
                focus = page.id; target = page.id; inverse = .removeBatch([page.id],anchor:anchor); name = "insertPage"
            case let .insertTemplate(anchor,side,id):
                let i = try index(anchor)
                let saved = try pdfTemplate(id)
                guard try Self.hash(asset(saved.hash)) == saved.hash else { throw NoteError.invalid("模板原件校验失败") }
                let original = saved.page
                let page = NotePage(mapping:original.mapping,sourceIndex:original.sourceIndex,hasSourceAnnotations:original.hasSourceAnnotations,
                                    assetHash:saved.hash,originalMapping:original.originalMapping,retainedCrop:original.retainedCrop)
                try db.run("INSERT OR IGNORE INTO document_assets(doc,hash) VALUES(?,?)",[document,.text(saved.hash)])
                try install(page,at:side == .before ? i : i+1,strokes:[])
                focus = page.id; target = anchor; inverse = .removeBatch([page.id],anchor:anchor); name = "insertTemplate"
            case let .insertPDF(anchor, side, hash, indices):
                let position = try index(anchor) + (side == .after ? 1 : 0)
                guard let external, external.hash == hash, !indices.isEmpty,
                      Set(indices).count == indices.count, indices.allSatisfy(external.pages.indices.contains) else {
                    throw NoteError.invalid("外部 PDF 或选页顺序无效")
                }
                try retain(external, for:current.id)
                let inserted = indices.map { i in
                    let original = external.pages[i]
                    return NotePage(mapping:original.mapping,sourceIndex:i,
                                    hasSourceAnnotations:original.hasSourceAnnotations,assetHash:hash)
                }
                for page in inserted {
                    try db.run("INSERT INTO pages(id,doc) VALUES(?,?)", [.text(page.id.uuidString),document])
                }
                pages.insert(contentsOf:inserted,at:position)
                focus = inserted[0].id; target = anchor
                inverse = .removeBatch(inserted.map(\.id),anchor:anchor); name = "insertPDFPages"
            case .duplicate(let id):
                let copy = try duplicate([pages[index(id)]],after:id)[0]
                focus = copy; target = copy; inverse = .remove(copy); name = "copyPage"
            case let .transferPages(ids,to:destination,before:anchor):
                let move = try prepareTransfer(current,ids:ids,to:destination,before:anchor,operation:requestID)
                pages = try applyTransfer(move,forward:true,acting:current.id).pages
                inverse = .transfer(move,forward:false)
                focus = move.sourceFocus; target = move.destinationOperation; name = "transferPages"
                try journalPeer(move,command:command,name:name,forward:true,inverse:inverse)
            case let .duplicatePages(ids):
                let originals = try selectedPages(ids)
                let anchor = originals[originals.count-1].id
                let copies = try duplicate(originals,after:anchor)
                focus = copies[0]; target = anchor
                inverse = .removeBatch(copies,anchor:anchor); name = "copyPages"
            case let .deletePages(ids):
                let originals = try selectedPages(ids)
                let removed = Set(ids)
                guard let remaining = pages.first(where:{ !removed.contains($0.id) }) else {
                    throw NoteError.invalid("文档需要保留至少一页")
                }
                let start = try index(originals[0].id)
                let next = pages[start...].first { !removed.contains($0.id) } ?? pages[..<start].last { !removed.contains($0.id) } ?? remaining
                let result = try apply(.removeBatch(originals.map(\.id),anchor:next.id))
                focus = result.focus; target = originals[0].id; inverse = result.reverse; name = "deletePages"
            case let .movePages(ids,to:slot):
                let originals = try selectedPages(ids)
                let moving = Set(ids)
                var reordered = pages.filter { !moving.contains($0.id) }
                guard (0...reordered.count).contains(slot) else { throw NoteError.invalid("目标页码越界") }
                reordered.insert(contentsOf:originals,at:slot)
                focus = originals[0].id
                if reordered == pages {
                    return PageEditResult(notebook:current,focus:focus,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id))
                }
                inverse = .pageOrder(pages.map(\.id),focus:focus)
                pages = reordered; target = focus; name = "movePages"
            case .delete(let id):
                inverse = .restorePages([try savedPage(id)])
                focus = try remove(id); target = id; name = "deletePage"
            case let .partialErase(page,trail,wholeIDs,legacyGlyphs,radius):
                _ = try index(page)
                let eraser = try PartialEraser(trail:trail,radius:radius ?? StrokeHitTarget.eraserRadius)
                var originals = [RemovedStroke](), children = [UUID]()
                let locks = try objectLocks(on:page)
                let selected = wholeIDs.map(Set.init)
                for stroke in try strokes(on:page) where !locks.contains(LayerRef(.ink,stroke.id)) && selected?.contains(stroke.id) != false {
                    let result: [Stroke]?
                    if stroke.highlightedText != nil {
                        result = eraser.textFragments(of:stroke,glyphs:stroke.highlightGlyphs ?? legacyGlyphs?[stroke.id] ?? [])
                    } else {
                        result = selected == nil ? eraser.fragments(of:stroke) : []
                    }
                    guard let fragments = result else { continue }
                    let original = try storedStroke(stroke.id,on:page)
                    originals.append(original)
                    for (i,fragment) in fragments.enumerated() {
                        try restoreInk([RemovedStroke(id:fragment.id,payload:try encoder.encode(fragment))],on:page)
                        try db.run("""
                            INSERT INTO fragment_order(child,rootSequence,branch)
                            SELECT ?,paintOrder,branchOrder || ? FROM ordered_ink WHERE id=?
                            """,[.text(fragment.id.uuidString),.text(String(format:"%08X",i)),.text(stroke.id.uuidString)])
                        children.append(fragment.id)
                    }
                    var slots = try layerSlots(page)
                    if let parent = slots.firstIndex(of:LayerRef(.ink,stroke.id)) {
                        let children = fragments.map { LayerRef(.ink,$0.id) }
                        let childSet = Set(children)
                        slots.removeAll { childSet.contains($0) }
                        slots.insert(contentsOf:children,at:parent+1)
                        try setLayerSlots(slots,on:page)
                    }
                    try db.run("DELETE FROM strokes WHERE id=? AND page=?", [.text(stroke.id.uuidString),.text(page.uuidString)])
                }
                if originals.isEmpty {
                    return PageEditResult(notebook:current,focus:page,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id))
                }
                focus = page; target = page; name = "partialErase"
                inverse = .exchangeInk(page:page,remove:children,insert:originals)
            case let .reorderLayer(page,object,expectedOrder,_),let .placeLayer(page,object,expectedOrder,_):
                _ = try index(page)
                let content = try readContent(on:page)
                var visible = content.objects.map(\.ref)
                guard visible == expectedOrder, let source = visible.firstIndex(of:object) else {
                    throw NoteError.invalid("图层已改变，请重新选择对象")
                }
                let destination:Int
                switch command {
                case let .reorderLayer(_,_,_,direction): destination = direction.destination(from:source,count:visible.count)
                case let .placeLayer(_,_,_,slot) where visible.indices.contains(slot): destination = slot
                default: throw NoteError.invalid("目标层位超出本页范围")
                }
                if destination == source { return PageEditResult(notebook:current,focus:page,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id)) }
                visible.remove(at:source)
                visible.insert(object,at:destination)
                let active = Set(visible)
                var next = visible.makeIterator()
                var slots = content.layerOrder.map { active.contains($0) ? next.next()! : $0 }
                slots.append(contentsOf:next)
                inverse = try apply(.layers(page:page,slots:slots)).reverse
                focus = page; target = object.id; name = "reorderLayer"
            case let .createShape(page,object):
                try object.validate(on:pages[try index(page)].mapping)
                try insertShape(object,on:page)
                inverse = .shape(page:page,id:object.id,value:nil)
                focus = page; target = object.id; name = "createShape"
            case let .moveShape(page,before,_), let .scaleShape(page,before,_):
                let mapping = pages[try index(page)].mapping
                guard try shapeObject(before.id,on:page)==before else { throw NoteError.invalid("形状已改变，请重新选择") }
                let after: PageShape
                switch command {
                case let .moveShape(_,_,delta): after = before.moved(by:delta); name = "moveShape"
                case let .scaleShape(_,_,factor): after = try before.scaled(by:factor); name = "scaleShape"
                default: throw NoteError.invalid("无效形状操作")
                }
                try after.validate(on:mapping)
                if before==after { return PageEditResult(notebook:current,focus:page,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id)) }
                inverse = try apply(.shape(page:page,id:before.id,value:after)).reverse
                focus = page; target = before.id
            case let .insertImage(page,object):
                try validateImage(object,on:pages[try index(page)].mapping)
                guard let image, image.resource==object.resource, try imageObject(object.id,on:page)==nil else {
                    throw NoteError.invalid("图片原件或对象标识不符")
                }
                try retainImage(image)
                try insertImage(object,on:page)
                focus = page; target = object.id; name = "insertImage"
                inverse = .image(page:page,id:object.id,value:nil)
            case let .moveImage(page,before,_), let .scaleImage(page,before,_):
                let mapping = pages[try index(page)].mapping
                guard try imageObject(before.id,on:page)==before else { throw NoteError.invalid("图片已改变，请重新选择") }
                let after: PageImage
                if case let .scaleImage(_,_,factor) = command {
                    after = try before.scaled(by:factor); name = "scaleImage"
                } else if case let .moveImage(_,_,origin) = command {
                    after = before.moved(to:origin); name = "moveImage"
                } else { throw NoteError.invalid("无效图片操作") }
                try validateImage(after,on:mapping)
                if after==before { return PageEditResult(notebook:current,focus:page,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id)) }
                inverse = try apply(.image(page:page,id:before.id,value:after)).reverse
                focus = page; target = before.id
            case let .createTextBox(page,box), let .updateTextBox(page,_,box):
                let prior: TextBox?
                if case let .updateTextBox(_,before,_) = command { prior = before } else { prior = nil }
                let mapping = pages[try index(page)].mapping, f = box.frame
                let actual = try db.query("SELECT payload FROM text_boxes WHERE page=? AND id=?",
                                          [.text(page.uuidString),.text(box.id.uuidString)]) {
                    try decoder.decode(TextBox.self,from:Database.data($0))
                }.first
                guard actual == prior, prior == nil || prior?.id == box.id else { throw NoteError.invalid("文字框已改变，请重新打开") }
                let height = try TextBoxLayout(box).height
                guard box.supportedLayout, box.rotation?.isFinite != false, f.rotatedBounds(box.rotation).fits(mapping),
                      abs(f.height-height) <= 1e-8*max(1,height) else { throw NoteError.invalid("文字框超出页面") }
                if prior == box { return PageEditResult(notebook:current,focus:page,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id)) }
                inverse = try apply(.textBox(page:page,id:box.id,value:box)).reverse
                focus = page; target = box.id
                if let prior { name = prior.moved(to:Point(f.x,f.y)) == box ? "moveTextBox" : "editTextBox" }
                else { name = "createTextBox" }
            case let .scaleInk(page, ids, factor):
                let mapping = pages[try index(page)].mapping
                guard !ids.isEmpty, Set(ids).count == ids.count, factor > 0, factor.isFinite else {
                    throw NoteError.invalid("等比缩放的选区或比例无效")
                }
                let prior = try ids.map { try storedStroke($0,on:page) }
                if factor == 1 {
                    return PageEditResult(notebook:current,focus:page,canUndo:try canUndo(current.id),
                                          canRedo:try canRedo(current.id),selectedIDs:ids)
                }
                let strokes = try prior.map { try decoder.decode(Stroke.self,from:$0.payload) }
                let bounds = strokes.reduce(CGRect.null) { $0.union($1.frozenPath.boundingBoxOfPath) }
                guard !bounds.isNull else { throw NoteError.invalid("选区缺少轮廓") }
                let pivot = Point(bounds.midX,bounds.midY)
                for stroke in strokes {
                    let scaled = try stroke.scaled(by:factor,around:pivot)
                    guard scaled.placedContours.joined().allSatisfy({ point in
                        point.x.isFinite && point.y.isFinite && (factor <= 1 ||
                            (point.x >= 0 && point.y >= 0 && point.x <= mapping.width && point.y <= mapping.height))
                    }) else { throw NoteError.invalid("缩放将超出页面，请移动选区或选择较小比例") }
                    try updateInk(RemovedStroke(id:stroke.id,payload:try encoder.encode(scaled)),on:page)
                }
                focus = page; target = page; inverse = .replaceInk(page:page,with:prior); name = "scaleInk"
            case let .recolorInk(page, ids, color):
                _ = try index(page)
                guard !ids.isEmpty, Set(ids).count == ids.count else { throw NoteError.invalid("改色选区无效") }
                var prior = [RemovedStroke]()
                for id in ids {
                    let item = try storedStroke(id,on:page)
                    let stroke = try decoder.decode(Stroke.self,from:item.payload)
                    guard (stroke.inkColor ?? .graphite) != color else { continue }
                    let bytes = try encoder.encode(stroke.recolored(color))
                    try updateInk(RemovedStroke(id:id,payload:bytes),on:page)
                    prior.append(item)
                }
                guard !prior.isEmpty else {
                    return PageEditResult(notebook:current,focus:page,canUndo:try canUndo(current.id),
                                          canRedo:try canRedo(current.id),selectedIDs:ids)
                }
                focus = page; target = page; inverse = .replaceInk(page:page,with:prior); name = "recolorInk"
            case let .translateStrokes(page, ids, delta):
                _ = try index(page)
                guard !ids.isEmpty, Set(ids).count == ids.count, delta.x.isFinite, delta.y.isFinite,
                      delta != Point(0,0) else { throw NoteError.invalid("移动目标或位移无效") }
                let prior = try ids.map { try storedStroke($0,on:page) }
                for item in prior {
                    let moved = try decoder.decode(Stroke.self,from:item.payload).translated(by:delta)
                    try updateInk(RemovedStroke(id:item.id, payload:try encoder.encode(moved)),on:page)
                }
                focus = page; target = page; inverse = .replaceInk(page:page,with:prior); name = "translateStrokes"
            case let .recognizeShape(page,id):
                let mapping = pages[try index(page)].mapping
                let original = try storedStroke(id,on:page)
                let stroke = try decoder.decode(Stroke.self,from:original.payload)
                let shape = try HanddrawnShape.recognize(stroke,on:mapping)
                let source = LayerRef(.ink,id), replacement = PageObject.shape(shape).linked(to:stroke.link)
                let slots = try selectionSlots(readContent(on:page)).map { $0 == source ? replacement.ref : $0 }
                inverse = try apply(.objects(page:page,remove:[source],install:[replacement],order:slots)).reverse
                focus = page; target = shape.id; name = "recognizeShape"
            case let .moveObjects(page,refs,delta):
                let mapping = pages[try index(page)].mapping
                let selected = try ObjectSelection(selectedObjects(refs,on:page))
                let moved = try selected.moved(by:delta,on:mapping)
                let order = try selectionSlots(readContent(on:page))
                inverse = try apply(.objects(page:page,remove:refs,install:moved,order:order)).reverse
                focus = page; target = page; name = "moveObjects"
            case let .recolorObjects(page,refs,color):
                _ = try index(page)
                let selected = try selectedObjects(refs,on:page)
                var updates = [PageObject]()
                for object in selected {
                    switch object {
                    case .ink(let stroke) where (stroke.inkColor ?? .graphite) != color:
                        updates.append(.ink(stroke.recolored(color)))
                    case .text(let box) where box.recolored(color) != box:
                        updates.append(.text(box.recolored(color)))
                    case .shape(let shape) where shape.color != color:
                        updates.append(.shape(shape.recolored(color)))
                    default: continue
                    }
                }
                guard !updates.isEmpty else {
                    return PageEditResult(notebook:current,focus:page,canUndo:try canUndo(current.id),
                                          canRedo:try canRedo(current.id),selectedRefs:refs)
                }
                let order = try selectionSlots(readContent(on:page))
                inverse = try apply(.objects(page:page,remove:updates.map(\.ref),install:updates,order:order)).reverse
                focus = page; target = page; name = "recolorObjects"
            case let .rotateObjects(page,refs,value),let .scaleObjects(page,refs,value):
                let mapping = pages[try index(page)].mapping
                let selected = try ObjectSelection(selectedObjects(refs,on:page))
                let changed: [PageObject]
                if case .rotateObjects = command {
                    changed = try selected.rotated(radians:value.truncatingRemainder(dividingBy:360) * .pi/180,on:mapping)
                    name = "rotateObjects"
                } else {
                    changed = try selected.scaled(by:value,on:mapping)
                    name = "scaleObjects"
                }
                let order = try selectionSlots(readContent(on:page))
                inverse = try apply(.objects(page:page,remove:refs,install:changed,order:order)).reverse
                focus = page; target = page
            case let .deleteObjects(page,refs):
                _ = try index(page)
                let chosen = Set(refs)
                let order = try selectionSlots(readContent(on:page)).filter { !chosen.contains($0) }
                guard !chosen.isEmpty else { throw NoteError.invalid("请先选择对象") }
                inverse = try apply(.objects(page:page,remove:refs,install:[],order:order)).reverse
                focus = page; target = page; name = "deleteObjects"
            case let .highlightPassage(page,text,boxes,color,glyphs):
                let source = pages[try index(page)]
                guard source.sourceIndex != nil, !text.isEmpty, !boxes.isEmpty else { throw NoteError.invalid("缺少 PDF 文字选区") }
                let rings = try boxes.compactMap { box -> [Point]? in
                    guard [box.x,box.y,box.width,box.height].allSatisfy(\.isFinite), box.width > 0, box.height > 0 else {
                        throw NoteError.invalid("文字选区范围无效")
                    }
                    let x = max(0,box.x), y = max(0,box.y)
                    let endX = min(source.mapping.width,box.x+box.width), endY = min(source.mapping.height,box.y+box.height)
                    guard endX > x, endY > y else { return nil }
                    return [Point(x,y),Point(endX,y),Point(endX,endY),Point(x,endY)]
                }
                guard let first = rings.first else { throw NoteError.invalid("文字选区在纸面之外") }
                let mark = Stroke(raw:[],center:[],outline:first,brush:Brush(kind:.highlighter),
                                  additionalContours:rings.count > 1 ? Array(rings.dropFirst()) : nil,highlightedText:text,highlightGlyphs:glyphs).recolored(color)
                let object = PageObject.ink(mark)
                let order = try selectionSlots(readContent(on:page))+[object.ref]
                inverse = try apply(.objects(page:page,remove:[],install:[object],order:order)).reverse
                focus = page; target = page; name = "highlightPassage"
            case let .pasteObjects(page,token), let .insertElement(page,token):
                let destination = pages[try index(page)]
                let copies: [PageObject]
                if case .insertElement = command {
                    copies = try elementCopies(token,on:destination.mapping)
                    name = "insertElement"
                } else {
                    copies = try objectCopies(on:destination,token:token)
                    name = "pasteObjects"
                }
                let order = try selectionSlots(readContent(on:page))+copies.map(\.ref)
                inverse = try apply(.objects(page:page,remove:[],install:copies,order:order)).reverse
                focus = page; target = page
            case let .pasteInk(page,token):
                let destination = pages[try index(page)]
                let pasted = try pastedInk(on:destination,token:token)
                let rows = try pasted.map { RemovedStroke(id:$0.id,payload:try encoder.encode($0)) }
                try restoreInk(rows,on:page)
                inverse = .removeStrokes(page:page,ids:rows.map(\.id))
                focus = page; target = page; name = "pasteInk"
            case let .deleteInk(page, ids):
                let result = try apply(.removeStrokes(page:page,ids:ids))
                focus = page; target = page; inverse = result.reverse; name = "deleteInk"
            case let .eraseStrokes(page, ids):
                _ = try index(page)
                let locks = try objectLocks(on:page)
                guard !ids.isEmpty, Set(ids).count == ids.count else { throw NoteError.invalid("笔画选区无效") }
                let unlocked = ids.filter { !locks.contains(LayerRef(.ink,$0)) }
                if unlocked.isEmpty {
                    return PageEditResult(notebook:current,focus:page,canUndo:try canUndo(current.id),canRedo:try canRedo(current.id))
                }
                let result = try apply(.removeStrokes(page:page,ids:unlocked))
                focus = page; target = page; inverse = result.reverse; name = "eraseStrokes"
            case .undo:
                guard let op = try db.query("""
                    SELECT id,command,target,detail FROM operations
                    WHERE \(Self.undoCandidate) ORDER BY revision DESC LIMIT 1
                    """, [document], read:{ row in
                        (String(cString:sqlite3_column_text(row,0)),String(cString:sqlite3_column_text(row,1)),
                         String(cString:sqlite3_column_text(row,2)),Database.data(row,3))
                    }).first, let operationID = UUID(uuidString:op.0) else { throw NoteError.invalid("没有可撤销的编辑") }
                let entry: RedoEntry
                if op.1 == "addStroke" {
                    guard let id = UUID(uuidString:op.2),
                          let page = try db.query("SELECT page FROM strokes WHERE id=?", [.text(op.2)],read:{
                              UUID(uuidString:String(cString:sqlite3_column_text($0,0)))
                          }).first ?? nil else { throw NoteError.invalid("找不到待撤销笔画") }
                    let result = try apply(.removeStrokes(page:page,ids:[id]))
                    appliedEffect = .removeStrokes(page:page,ids:[id])
                    focus = page
                    entry = RedoEntry(effect:result.reverse, focus:page)
                } else {
                    let previous = try decoder.decode(PageOperation.self,from:op.3)
                    guard let effect = previous.inverse else { throw NoteError.invalid("逆操作缺失") }
                    appliedEffect = effect
                    let result = try apply(effect)
                    switch previous.request {
                    case .duplicate(let anchor), .insert(let anchor, _, _), .insertTemplate(let anchor,_,_): focus = anchor
                    default: focus = result.focus
                    }
                    entry = RedoEntry(effect:result.reverse, focus:previous.focus)
                }
                try db.run("INSERT INTO redo_stack(doc,undoRevision,operation,forward) SELECT id,revision+1,?,? FROM docs WHERE id=?",
                           [.text(op.0),.blob(try encoder.encode(entry)),document])
                try db.run("UPDATE operations SET undoneBy=? WHERE id=?", [identity,.text(op.0)])
                target = operationID; inverse = nil; name = "undo"
            case .redo:
                guard let row = try db.query("SELECT operation,forward FROM redo_stack WHERE doc=? ORDER BY undoRevision DESC LIMIT 1",
                                             [document],read:{ (String(cString:sqlite3_column_text($0,0)), Database.data($0,1)) }).first,
                      let operation = UUID(uuidString:row.0) else { throw NoteError.invalid("没有可重做的编辑") }
                let entry = try decoder.decode(RedoEntry.self,from:row.1)
                appliedEffect = entry.effect
                _ = try apply(entry.effect)
                _ = try index(entry.focus)
                focus = entry.focus
                try db.run("UPDATE operations SET undoneBy=NULL WHERE id=? AND doc=?", [.text(row.0),document])
                try db.run("DELETE FROM redo_stack WHERE operation=? AND doc=?", [.text(row.0),document])
                target = operation; inverse = nil; name = "redo"
            }
            let note = Notebook(id:current.id,title:current.title,sourceHash:current.sourceHash,pages:pages,coverPageID:current.coverPageID,contents:contents)
            if pages == current.pages && contents == current.contents {
                try db.run("UPDATE docs SET revision=revision+1 WHERE id=?", [document])
            } else {
                try db.run("UPDATE docs SET metadata=?,revision=revision+1 WHERE id=?", [.blob(try encoder.encode(note)),document])
            }
            let op = PageOperation(request:command,focus:focus,inverse:inverse)
            try db.run("""
                INSERT INTO operations(id,doc,revision,command,target,detail)
                SELECT ?,id,revision,?,?,? FROM docs WHERE id=?
                """, [identity,.text(name),.text(target.uuidString),.blob(try encoder.encode(op)),document])
            try linkOperation(requestID,on:focus,stroke:nil,time:time)
            let movedTargets: Set<UUID>
            switch command {
            case let .move(id, _):
                movedTargets = [id]
            case let .movePages(ids, _):
                movedTargets = Set(ids)
            default:
                movedTargets = []
            }
            let changedContent: Set<UUID>?
            switch command {
            case .undo, .redo:
                changedContent = appliedEffect?.contentPages
            default:
                changedContent = contentPages(for: command)
            }
            try syncStructureAfterEdit(document: current.id, before: current, after: note,
                                       movedTargets: movedTargets, contentPages: changedContent)
            return PageEditResult(notebook:note,focus:focus,canUndo:try canUndo(note.id),canRedo:try canRedo(note.id),selectedRefs:op.selection)
        }
    }
}

extension NotebookStore {
    // The caller owns the queued stroke's savepoint. Keep the source UUID in
    // the journal so reopening, renaming a bookmark or reordering sheets cannot
    // accidentally route later strokes into a different recovery page.
    func inkRecoveryPage(for captured: NotePage, in note: Notebook) throws -> NotePage {
        let owner = Value.text(note.id.uuidString), source = Value.text(captured.id.uuidString)
        let previous = try db.query("""
            SELECT detail FROM operations
            WHERE doc=? AND command='recoverInkPage' AND target=? AND undoneBy IS NULL
            ORDER BY revision DESC
            """, [owner, source]) {
                try decoder.decode(PageOperation.self, from: Database.data($0)).focus
            }
        for id in previous {
            if let page = note.pages.first(where: { $0.id == id && $0.physicalMapping == captured.physicalMapping }) {
                return page
            }
        }
        guard let anchor = note.pages.last?.id else { throw NoteError.invalid("页面同步记录缺失") }
        let bookmark = ReadingBookmark(title: String(localized: "恢复页"),
            point: Point(captured.physicalMapping.width / 2, captured.physicalMapping.height / 2),
            alignment: Point(0.5, 0.5), zoom: 1)
        let page = NotePage(mapping: captured.mapping, sourceIndex: nil, template: .blank,
                            originalMapping: captured.originalMapping, retainedCrop: captured.retainedCrop)
            .withBookmarks([bookmark])
        try bookmark.validate(on: page)
        let updated = Notebook(id: note.id, title: note.title, sourceHash: note.sourceHash,
                               pages: note.pages + [page], coverPageID: note.coverPageID, contents: note.contents)
        let operation = PageOperation(request: .insert(relativeTo: anchor, side: .after, template: .blank),
                                      focus: page.id, inverse: .removeBatch([page.id], anchor: anchor))
        try db.run("INSERT INTO pages(id,doc) VALUES(?,?)", [.text(page.id.uuidString), owner])
        try db.run("UPDATE docs SET metadata=?,revision=revision+1 WHERE id=?",
                   [.blob(try encoder.encode(updated)), owner])
        try db.run("""
            INSERT INTO operations(id,doc,revision,command,target,detail)
            SELECT ?,id,revision,'recoverInkPage',?,? FROM docs WHERE id=?
            """, [.text(UUID().uuidString), source, .blob(try encoder.encode(operation)), owner])
        try syncStructureAfterEdit(document: note.id, before: note, after: updated, contentPages: [page.id])
        return page
    }

    // Deleting a page, moving it to another document or undoing its creation
    // preserves cover/outline targets so they can come back on undo or redo.
    // Consult the journal only when a target is absent from the current pages.
    static func detachedPageIDs(in db:Database,document:UUID) throws -> Set<UUID> {
        let decoder = PropertyListDecoder()
        var ids = Set<UUID>()
        _ = try db.query("""
            SELECT detail FROM operations WHERE doc=? AND detail IS NOT NULL AND command IN
            ('deletePage','deletePages','transferPages','copyPage','copyPages','insertPage','insertTemplate','insertPDFPages','recoverInkPage')
            """,[.text(document.uuidString)]) { row in
            let op = try decoder.decode(PageOperation.self,from:Database.data(row))
            switch op.inverse {
            case .restorePages(let rows): ids.formUnion(rows.map { $0.page.id })
            case .restore(let page,_,_): ids.insert(page.id)
            case .transfer(let move,_):
                ids.formUnion(move.entries.map { $0.original.id })
                if let replacement = move.replacement { ids.insert(replacement.id) }
            case .remove(let id): ids.insert(id)
            case .removeBatch(let batch,_): ids.formUnion(batch)
            default: break
            }
        }
        return ids
    }
}

extension NotebookStore {
    /// For a pre-clock checkpoint, recover only removals that actually ran.
    /// The request can include locked strokes which the eraser skipped.
    func removedInkFamilies(document: UUID, page: UUID, since revision: Int) throws -> Set<UUID> {
        let rows = try db.query("""
            SELECT detail FROM operations
            WHERE doc=? AND target=? AND undoneBy IS NULL
              AND command IN ('eraseStrokes','deleteInk','partialErase','deleteObjects')
              AND (revision>? OR id IN (
                  SELECT target FROM operations WHERE doc=? AND command='redo' AND revision>?
              ))
            """, [.text(document.uuidString), .text(page.uuidString), .int(Int64(revision)),
                  .text(document.uuidString), .int(Int64(revision))]) { Database.data($0) }
        var removed = Set<UUID>()
        for data in rows {
            guard let inverse = (try? decoder.decode(PageOperation.self, from: data))?.inverse else { continue }
            switch inverse {
            case .restoreStrokes(let target, let originals), .exchangeInk(let target, _, let originals):
                guard target == page else { continue }
                for item in originals {
                    guard let mark = try? decoder.decode(Stroke.self, from: item.payload), mark.id == item.id else { continue }
                    removed.insert(mark.fragmentOf ?? mark.id)
                }
            case .objects(let target, _, let originals, _) where target == page:
                for case .ink(let mark) in originals { removed.insert(mark.fragmentOf ?? mark.id) }
            default: break
            }
        }
        // Undoing an add removes its exact ID. A later redo clears undoneBy.
        let undone = try db.query("""
            SELECT a.target,u.detail FROM operations a JOIN operations u ON u.id=a.undoneBy
            WHERE a.doc=? AND a.command='addStroke' AND a.target=a.id AND u.doc=a.doc AND u.command='undo'
              AND u.revision>? AND u.target=a.id
            """, [.text(document.uuidString), .int(Int64(revision))]) {
                (UUID(uuidString: String(cString: sqlite3_column_text($0, 0))), Database.data($0, 1))
            }
        for (id, data) in undone {
            if let id, (try? decoder.decode(PageOperation.self, from: data))?.focus == page { removed.insert(id) }
        }
        return removed
    }

    /// Objects removed by a local delete operation after the published
    /// checkpoint. Used to create tombstones when no object clock existed yet.
    func deletedObjects(document:UUID, page:UUID, since:Int) throws -> [LayerRef] {
        let rows = try db.query("""
            SELECT detail FROM operations
            WHERE doc=? AND revision>? AND command='deleteObjects' AND target=?
            """,[.text(document.uuidString),.int(Int64(since)),.text(page.uuidString)]) { Database.data($0) }
        var refs = [LayerRef]()
        for data in rows {
            guard let operation = try? decoder.decode(PageOperation.self,from:data),
                  let inverse = operation.inverse else { continue }
            if case let .objects(p,_,install,_) = inverse, p == page {
                refs.append(contentsOf:install.map(\.ref))
            }
        }
        return refs
    }
}
