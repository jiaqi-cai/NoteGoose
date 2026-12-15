import CSQLite
import CryptoKit
import DocumentCore
import Foundation
import NativeDocumentIO
import NativeDocumentReader

extension NotebookStore {
    /// Called inside a coordinated read (receive only) or write (save). The
    /// remote package must contain every stroke from the published baseline,
    /// in order, with its original geometry. Revision numbers alone cannot
    /// establish this, even when both writers picked the same next revision.
    func receiveInk(_ id:UUID, binding:FileLink, local:Int, remote:NotebookFilePackage.State,
                    file:URL, url:URL, publishing:Bool) throws -> Set<UUID>? {
        let manifest = remote.manifest, baseline = binding.revision
        guard local >= baseline, manifest.revision >= baseline,
              local == baseline || publishing, manifest.fileWriter != nil else { return nil }
        try NotebookFilePackage.verifyObjects(remote,in:file)
        let objects = try NotebookFilePackage.objects(file)
        let entries = manifest.entries.filter { $0.kind == .page }
        let note = try notebook(id)
        guard note == manifest.document, entries.map(\.key) == note.pages.map({ $0.id.uuidString }),
              manifest.entries.allSatisfy({ $0.kind == .page || $0.kind == .pdf || $0.kind == .image || $0.kind == .audio }),
              try tags(for:id) == (manifest.tags ?? []), try sameAudio(note,manifest) else { return nil }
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
        var validation = try DocumentValidation(note,images:[:],requireImageResources:false)
        var additions = [UUID:[Stroke]](), outgoing = [UUID:[Stroke]]()
        var remoteCount = 0, updates = [CommittedPage]()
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
            guard Self.sameNonInk(incoming,here), manifest.supportsColors(of:incoming),
                  manifest.version >= 2 || !incoming.hasRotatedObjects,
                  manifest.version >= 5 || incoming.objectLinks.isEmpty else { return nil }
            try validation.validate(incoming)
            if incoming == here {
                for stroke in here.strokes where pending.remove(stroke.id.uuidString) != nil { remoteCount += 1 }
                continue
            }
            guard appendOnly else { return nil }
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
                updates.append(CommittedPage(page: page, strokes: Array(original) + received + tail,
                    textBoxes: here.textBoxes, images: here.images, shapes: here.shapes,
                    layerOrder: here.layerOrder, lockedRefs: here.lockedRefs ?? []))
            }
        }
        guard pending.isEmpty, !appendOnly || remoteCount == manifest.revision-baseline else { return nil }
        let newCount = additions.values.reduce(0) { $0 + $1.count }
        guard local < Int.max-newCount else { throw NativePackage.invalid }
        let mergedRevision = local + newCount
        guard mergedRevision >= manifest.revision, mergedRevision == manifest.revision || publishing else { return nil }

        let changed = Set(additions.keys)
        let structure = try Self.readStructure(manifest, in: file)
        var state = try ensureMergeState(for: id, note: note, persist: false)
        if let other = structure?.state { state = try state.mergingForPublication(with: other) }
        func apply() throws {
            guard try revision(id) == local, try !hasPending(for: id) else {
                throw NoteError.invalid("文稿在打开期间改变，请重新打开")
            }
            // Incoming strokes form part of the base document, not local undo
            // commands. Never reuse an ID held by deleted ink or another page.
            for strokes in additions.values {
                for stroke in strokes {
                    guard try db.query("SELECT 1 FROM stroke_order WHERE stroke=?",[.text(stroke.id.uuidString)],
                                       read:{ _ in true }).isEmpty else { throw NativePackage.invalid }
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
            try saveMergeState(state, for: id)
            for row in updates {
                guard try strokes(on: row.page.id) == row.strokes else { throw NativePackage.invalid }
            }
        }
        if mergedRevision == manifest.revision {
            guard try NotebookFilePackage.verifiedDigest(file) == remote.digest else {
                throw NoteError.invalid("文稿在打开期间改变，请重新打开")
            }
            try db.transaction { try apply() }
            // Do not retire the provider's objects while accepting a download.
            let live = Set(manifest.entries.map(\.sha256))
            let retired = (binding.retired ?? []).filter { !live.contains($0.sha256) }
            try bind(id, at: url, writer: binding.writer, digest: remote.digest, revision: mergedRevision,
                     fileDocumentID: id, retired: retired.isEmpty ? nil : retired, external: true,
                     inkClock: bindingClock(for: manifest, in: file), metadata: manifest.document)
            return changed
        }
        // This append-only protocol is also used by non-iCloud providers. Keep
        // their remote-first paint order and publish only after the SQL commit.
        let projection = try structure.map { archive in
            try projectedStructureArchive(note: note, revision: mergedRevision, state: state, pages: updates,
                audio: manifest.audio ?? [], cues: manifest.cues ?? [], reusing: archive)
        }
        let structureBytes = try projection.map { try structurePublicationData(for: $0).data }
        return try commitPublication(id, at: url, actual: file, binding: binding, disk: remote,
            local: local, revision: mergedRevision, clock: nil, changed: changed, replacing: nil) { folder in
                try NotebookFilePackage.update(remote, at: file, pages: updates, revision: mergedRevision,
                    cues: manifest.cues, writer: UUID(), position: readingPosition(for: note),
                    pageStructure: structureBytes, staging: folder)
            } apply: {
                try apply()
            }
    }
}
