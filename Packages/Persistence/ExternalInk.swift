import CSQLite
import CryptoKit
import DocumentCore
import Foundation
import NativeDocumentIO
import NativeDocumentReader

extension NotebookStore {
    struct InkReceipt {
        let publication: NotebookFilePackage.State
        let changed: Set<UUID>
    }

    /// Called inside a coordinated read (receive only) or write (save). The
    /// remote package must contain every stroke from the published baseline,
    /// in order, with its original geometry. Revision numbers alone cannot
    /// establish this, even when both writers picked the same next revision.
    func receiveInk(_ id:UUID, baseline:Int, local:Int, remote:NotebookFilePackage.State,
                    file:URL, publishing:Bool) throws -> InkReceipt? {
        let manifest = remote.manifest
        guard local >= baseline, manifest.revision >= baseline,
              local == baseline || publishing, manifest.fileWriter != nil,
              manifest.audio == nil, manifest.cues == nil else { return nil }
        try NotebookFilePackage.verifyObjects(remote,in:file)
        let objects = try NotebookFilePackage.objects(file)
        let entries = manifest.entries.filter { $0.kind == .page }
        let note = try notebook(id)
        guard note == manifest.document, entries.map(\.key) == note.pages.map({ $0.id.uuidString }),
              manifest.entries.allSatisfy({ $0.kind == .page || $0.kind == .pdf }),
              try tags(for:id) == (manifest.tags ?? []), try audioClips(in:id).isEmpty else { return nil }
        var pdfs = Set(note.pages.compactMap(note.hash(for:)))
        if let hash = note.sourceHash { pdfs.insert(hash) }
        guard pdfs == Set(manifest.entries.filter { $0.kind == .pdf }.map(\.key)) else { return nil }

        // The only local difference we can replay is an uninterrupted suffix
        // of addStroke operations. A previous commit can also have succeeded
        // before the link was checkpointed, in which case require exact equality.
        let operations = try db.query("""
            SELECT revision,target FROM operations
            WHERE doc=? AND revision>? AND command='addStroke' AND target IS NOT NULL AND undoneBy IS NULL ORDER BY revision
            """,[.text(id.uuidString),.int(Int64(baseline))]) {
            (Int(sqlite3_column_int64($0,0)),String(cString:sqlite3_column_text($0,1)))
        }
        let appendOnly = operations.count == local-baseline &&
            operations.enumerated().allSatisfy { $0.element.0 == baseline + $0.offset + 1 }
        guard appendOnly || local == manifest.revision else { return nil }
        var pending = Set(appendOnly ? operations.map { $0.1 } : [])
        var validation = try DocumentValidation(note,images:[:])
        var additions = [UUID:[Stroke]](), outgoing = [UUID:[Stroke]]()
        var remoteCount = 0
        for (entry,page) in zip(entries,note.pages) {
            try Task.checkCancellation()
            let source = objects.appendingPathComponent(entry.sha256)
            guard try NotebookFilePackage.size(source) == entry.size else { throw NativePackage.invalid }
            let handle = try FileHandle(forReadingFrom:source)
            defer { try? handle.close() }
            let data = try handle.read(upToCount:entry.size+1) ?? Data()
            guard data.count == entry.size, SHA256.hash(data:data).map({ String(format:"%02x",$0) }).joined() == entry.sha256 else {
                throw NativePackage.invalid
            }
            let incoming = try decoder.decode(CommittedPage.self,from:data)
            let here = try committedPage(page)
            guard incoming.page == page, incoming.shapes == here.shapes, incoming.textBoxes == here.textBoxes,
                  incoming.images.isEmpty, here.images.isEmpty, incoming.lockedRefs == here.lockedRefs,
                  incoming.layerOrder == here.layerOrder, manifest.supportsColors(of:incoming),
                  manifest.version >= 2 || !incoming.hasRotatedObjects,
                  manifest.version >= 5 || incoming.objectLinks.isEmpty else { return nil }
            try validation.validate(incoming)
            if incoming == here {
                for stroke in here.strokes where pending.remove(stroke.id.uuidString) != nil { remoteCount += 1 }
                continue
            }
            guard appendOnly, incoming.layerOrder.isEmpty else { return nil }
            let original = here.strokes.prefix { !pending.contains($0.id.uuidString) }
            let tail = Array(here.strokes.dropFirst(original.count))
            guard incoming.strokes.starts(with:original),
                  tail.allSatisfy({ pending.remove($0.id.uuidString) != nil && $0.fragmentOf == nil }) else { return nil }
            let extra = incoming.strokes.dropFirst(original.count)
            remoteCount += extra.count
            // A crash after file publication but before COMMIT can leave
            // [remote, local] on disk and [local, next] in SQLite. Accept
            // overlap only if the complete shared run is byte-for-byte ink.
            var received = extra
            if let first = tail.first, let pivot = extra.firstIndex(where:{ $0.id == first.id }) {
                guard tail.starts(with:extra[pivot...]) else { return nil }
                received = extra[..<pivot]
            }
            if !received.isEmpty {
                guard received.allSatisfy({ $0.fragmentOf == nil }) else { return nil }
                additions[page.id] = Array(received)
            }
            if !tail.isEmpty {
                guard manifest.version >= 5 || tail.allSatisfy({ $0.link == nil && (manifest.version >= 2 || $0.rotation == nil) }) else { return nil }
                outgoing[page.id] = tail
            }
        }
        guard pending.isEmpty, !appendOnly || remoteCount == manifest.revision-baseline else { return nil }
        let newCount = additions.values.reduce(0) { $0 + $1.count }
        guard local < Int.max-newCount else { throw NativePackage.invalid }
        let mergedRevision = local + newCount
        guard mergedRevision >= manifest.revision, mergedRevision == manifest.revision || publishing else { return nil }

        return try db.transaction {
            guard try revision(id) == local, try NotebookFilePackage.verifiedDigest(file) == remote.digest else {
                throw NoteError.invalid("文稿在打开期间改变，请重新打开")
            }
            // Incoming strokes form part of the base document, not local undo
            // commands. Never reuse an ID held by deleted ink or another page.
            for strokes in additions.values {
                for stroke in strokes {
                    guard try db.query("SELECT 1 FROM stroke_order WHERE stroke=?",[.text(stroke.id.uuidString)],
                                       read:{ _ in true }).isEmpty else { return nil }
                }
            }
            for (page,strokes) in additions {
                for stroke in strokes {
                    try Task.checkCancellation()
                    try db.run("INSERT INTO strokes(id,page,payload) VALUES(?,?,?)",
                               [.text(stroke.id.uuidString),.text(page.uuidString),.blob(try encoder.encode(stroke))])
                }
                // Preserve the on-disk paint order. Only the unpublished tail
                // moves, never an existing fragment or an explicit layer.
                for stroke in outgoing[page] ?? [] {
                    try db.run("UPDATE stroke_order SET sequence=(SELECT MAX(sequence)+1 FROM stroke_order) WHERE stroke=?",
                               [.text(stroke.id.uuidString)])
                }
            }
            if newCount > 0 {
                try db.run("UPDATE docs SET revision=? WHERE id=?",[.int(Int64(mergedRevision)),.text(id.uuidString)])
            }
            let result: NotebookFilePackage.State
            if mergedRevision == manifest.revision {
                guard try NotebookFilePackage.verifiedDigest(file) == remote.digest else { throw NativePackage.invalid }
                result = remote
            } else {
                let pages = try note.pages.filter { outgoing[$0.id] != nil }.map(committedPage)
                // A merge introduces ink that is not yet committed locally.
                // Never let the previous writer's interrupted-save shortcut
                // acknowledge this publication by revision alone.
                result = try NotebookFilePackage.update(remote,at:file,pages:pages,revision:mergedRevision,cues:nil,
                                                        writer:UUID(),position:readingPosition(for:note))
            }
            return InkReceipt(publication:result,changed:Set(additions.keys))
        }
    }
}
