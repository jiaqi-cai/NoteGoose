import CSQLite
import DocumentCore
import Foundation

/// Positions and resource ownership that cannot be inferred after a move. Object rows stay on their original page UUID.
struct PageTransfer: Codable {
    struct Entry: Codable {
        let slot: Int
        let original: NotePage
        let received: NotePage
    }
    struct Sound: Codable {
        let original: UUID
        let received: DocumentAudio
        let cues: [AudioCue]
    }
    let source, destination, sourceOperation, destinationOperation: UUID
    let entries: [Entry]
    let destinationSlot: Int
    let sourceFocus, destinationAnchor: UUID
    let replacement: NotePage?
    let sounds: [Sound]

    func peer(of doc:UUID) -> UUID { doc == source ? destination : source }
    func operation(in doc:UUID) -> UUID { doc == source ? sourceOperation : destinationOperation }
    func focus(in doc:UUID,forward:Bool) -> UUID {
        if doc == source { return forward ? sourceFocus : entries[0].original.id }
        return forward ? entries[0].received.id : destinationAnchor
    }
}

extension NotebookStore {
    func prepareTransfer(_ source:Notebook, ids:[UUID], to target:UUID, before anchor:UUID?, operation:UUID) throws -> PageTransfer {
        guard source.id != target else { throw NoteError.invalid("请选择另一本笔记") }
        let destination = try notebook(target), selected = Set(ids)
        let entries = source.pages.enumerated().compactMap { i,page -> PageTransfer.Entry? in
            guard selected.contains(page.id) else { return nil }
            let received = NotePage(id:page.id,mapping:page.mapping,sourceIndex:page.sourceIndex,
                hasSourceAnnotations:page.hasSourceAnnotations,template:page.template,assetHash:source.hash(for:page),
                originalMapping:page.originalMapping,retainedCrop:page.retainedCrop).withBookmarks(page.bookmarks ?? [])
            return .init(slot:i,original:page,received:received)
        }
        guard let first = entries.first, entries.count == ids.count else { throw NoteError.invalid("所选页面已改变") }
        let slot = anchor.flatMap { id in destination.pages.firstIndex { $0.id == id } } ?? destination.pages.count
        guard anchor == nil || slot < destination.pages.count else { throw NoteError.invalid("目标位置已改变") }
        let remaining = source.pages.filter { !selected.contains($0.id) }
        let blank = remaining.isEmpty ? NotePage(mapping:first.original.mapping,sourceIndex:nil,template:.blank) : nil
        let focus = blank?.id ?? remaining[min(first.slot,remaining.count-1)].id
        var sounds: [PageTransfer.Sound] = []
        for clip in try audioClips(in:source.id) {
            let cues = try audioCues(for:clip.id).filter { selected.contains($0.page) }
            if !cues.isEmpty {
                sounds.append(.init(original:clip.id,received:DocumentAudio(name:clip.name,resource:clip.resource),cues:cues))
            }
        }
        return PageTransfer(source:source.id,destination:target,sourceOperation:operation,destinationOperation:UUID(),
            entries:entries,destinationSlot:slot,sourceFocus:focus,destinationAnchor:anchor ?? destination.pages.last!.id,
            replacement:blank,sounds:sounds)
    }

    /// Called inside the journal's write transaction for both the initial action and its inverses.
    func applyTransfer(_ move:PageTransfer,forward:Bool,acting:UUID) throws -> Notebook {
        let source = try notebook(move.source), destination = try notebook(move.destination)
        let ids = Set(move.entries.map { $0.original.id })
        let departing = forward ? source : destination
        for draft in try recordingDrafts(in:departing.id) {
            let cues = try db.query("SELECT payload FROM recording_cues WHERE draft=?",[.text(draft.id.uuidString)]) {
                try decoder.decode(AudioCue.self,from:Database.data($0))
            }
            guard !ids.contains(draft.page), !cues.contains(where:{ ids.contains($0.page) }) else {
                throw NoteError.invalid("请先结束或恢复这些页面尚未保存的录音")
            }
        }
        let currentPages = Dictionary(uniqueKeysWithValues:departing.pages.map { ($0.id,$0) })
        guard move.entries.allSatisfy({ currentPages[$0.original.id] == (forward ? $0.original : $0.received) }) else {
            throw NoteError.invalid("待移动的页面已改变")
        }
        for hash in Set(move.entries.compactMap({ $0.received.assetHash })) {
            guard try Self.hash(asset(hash)) == hash else { throw UndoSourceUnavailable() }
            try db.run("INSERT OR IGNORE INTO document_assets(doc,hash) VALUES(?,?)",[.text(destination.id.uuidString),.text(hash)])
        }
        var imageHashes = Set<String>()
        for id in ids {
            for image in try images(on:id) { imageHashes.insert(image.resource.hash) }
        }
        for hash in imageHashes {
            guard try Self.hash(imageURL(hash)) == hash else { throw NoteError.invalid("页面图片的 SHA-256 不符") }
        }
        for hash in Set(move.sounds.map({ $0.received.resource.hash })) {
            guard try Self.hash(audioURL(hash)) == hash else { throw NoteError.invalid("关联录音的 SHA-256 不符") }
        }
        var left = source.pages, right = destination.pages
        if forward {
            left.removeAll { ids.contains($0.id) }
            guard (0...right.count).contains(move.destinationSlot) else { throw NoteError.invalid("目标页码已改变") }
            right.insert(contentsOf:move.entries.map(\.received),at:move.destinationSlot)
            if let blank = move.replacement {
                guard left.isEmpty else { throw NoteError.invalid("源笔记的占位页已改变") }
                left = [blank]
                try db.run("INSERT INTO pages(id,doc) VALUES(?,?)",[.text(blank.id.uuidString),.text(source.id.uuidString)])
            }
        } else {
            right.removeAll { ids.contains($0.id) }
            if let blank = move.replacement {
                guard left == [blank] else { throw NoteError.invalid("请先撤销源笔记中的后续编辑") }
                try db.run("DELETE FROM pages WHERE id=? AND doc=?",[.text(blank.id.uuidString),.text(source.id.uuidString)])
                left.removeAll()
            }
            for entry in move.entries {
                guard (0...left.count).contains(entry.slot) else { throw NoteError.invalid("原页码已改变") }
                left.insert(entry.original,at:entry.slot)
            }
        }
        for id in ids {
            try db.run("UPDATE pages SET doc=? WHERE id=? AND doc=?",
                [.text((forward ? destination : source).id.uuidString),.text(id.uuidString),.text(departing.id.uuidString)])
        }
        for sound in move.sounds {
            if forward { try insertClip(sound.received,in:destination.id) }
            for cue in sound.cues {
                let clip = forward ? sound.received.id : sound.original
                let changed = AudioCue(id:cue.id,page:cue.page,stroke:cue.stroke,time:AudioStamp(clip:clip,offsetMS:cue.time.offsetMS))
                try db.run("UPDATE audio_cues SET clip=?,payload=? WHERE id=?",
                    [.text(clip.uuidString),.blob(try encoder.encode(changed)),.text(cue.id.uuidString)])
            }
            if !forward { try db.run("DELETE FROM doc_audio WHERE id=?",[.text(sound.received.id.uuidString)]) }
        }
        let src = Notebook(id:source.id,title:source.title,sourceHash:source.sourceHash,pages:left,coverPageID:source.coverPageID,contents:source.contents)
        let dst = Notebook(id:destination.id,title:destination.title,sourceHash:destination.sourceHash,pages:right,coverPageID:destination.coverPageID,contents:destination.contents)
        let peer = acting == src.id ? dst : src
        try db.run("UPDATE docs SET metadata=?,revision=revision+1 WHERE id=?",[.blob(try encoder.encode(peer)),.text(peer.id.uuidString)])
        // The command dispatcher advances the acting notebook. Its peer must
        // also publish the transferred page's order and visibility on undo/redo.
        try syncStructureAfterEdit(document: peer.id, before: peer.id == source.id ? source : destination, after: peer)
        return acting == src.id ? src : dst
    }
}
