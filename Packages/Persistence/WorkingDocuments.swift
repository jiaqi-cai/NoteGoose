import CSQLite
import DocumentCore
import Foundation
import OSLog
import NativeDocumentIO
import NativeDocumentReader

private actor DocumentOpenQueue {
    static let shared = DocumentOpenQueue()
    private struct Key: Hashable { let library, file: URL }
    private var pending = [Key:Task<Notebook,Error>]()
    private var last = [URL:(UUID,Task<Notebook,Error>)]()

    func open(library: URL, file: URL, ownedImport: Bool = false,
              perform: @escaping @Sendable () async throws -> Notebook) async throws -> Notebook {
        let key = Key(library:library,file:file.standardizedFileURL)
        if let task = pending[key] { return try await task.value }
        // Identical packages at distinct URLs may be opened by two scenes
        // while rebuilding the same index. Only one may adopt the original ID.
        let previous = last[library]?.1, token = UUID()
        let task = Task {
            _ = try? await previous?.value
            try Task.checkCancellation()
            return try await perform()
        }
        last[library] = (token,task)
        pending[key] = task
        defer {
            pending[key] = nil
            if last[library]?.0 == token { last[library] = nil }
        }
        // A Files import owns its newly published target. An ordinary window or
        // a later waiter must not cancel a different owner's shared open.
        if ownedImport {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
        }
        return try await task.value
    }
}

extension NotebookStore {
    struct FileLink: Codable {
        var bookmark: Data
        let writer: UUID
        var digest: Data
        var revision: Int
        var fileRevision: Int?
        // The link's filename identifies the local row. A Files duplicate may
        // still carry its source UUID until its first content publication.
        var fileDocumentID: UUID?
        var path: String? = nil
        // Explicit per-document consent. A stale link outside the current
        // home (e.g. a restored library) is not itself an external selection.
        var external: Bool? = nil
        // Private to this writer. Never trust an imported package to name files to remove.
        var retired: [NativePackage.Entry]? = nil
        var publication: ObjectPublicationReceipt? = nil
        var inkClock: Data? = nil
        var blocked: String? = nil
        var conflictDigest: Data? = nil
        var metadata: DocumentMetadata? = nil

        func accepts(_ state: NotebookFilePackage.State, localID: UUID, localRevision: Int) -> Bool {
            let actual = state.manifest.document.id
            // An older checkpoint did not record the UUID, but its exact
            // manifest checksum still authenticates an unedited duplicate.
            if digest == state.digest { return fileDocumentID == nil || actual == fileDocumentID }
            // After editing a duplicate, publication changes the embedded ID
            // to the local one. A crash can interrupt this single transition.
            let publishedCopy = actual == localID && state.manifest.revision > revision
            guard actual == (fileDocumentID ?? localID) || publishedCopy else { return false }
            // A crash may leave a fully published manifest but the previous
            // binding, including when only its reading position changed.
            return state.manifest.fileWriter == writer && state.manifest.revision >= (fileRevision ?? revision)
                && state.manifest.revision <= localRevision
        }

        func url() throws -> URL {
            var stale = false
            return try URL(resolvingBookmarkData:bookmark,options:.withoutUI,relativeTo:nil,bookmarkDataIsStale:&stale)
        }

        func isPausedExternal(_ id: UUID) -> Bool {
            external == true && fileDocumentID == id && blocked != nil
        }

        func availableURL() -> URL? {
            guard let url = try? url() else { return nil }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            return FileManager.default.fileExists(atPath:url.path) ? url : nil
        }

        func visible(_ url:URL, in home:URL?, includingExternal:Bool) -> Bool {
            guard let home, !LocalDocuments.contains(url,in:home) else { return true }
            return includingExternal && external == true && LocalDocuments.isOutsideDocuments(url)
        }
    }

    static let checkpointLog = Logger(subsystem: "io.github.jiaqi-cai.NoteGoose", category: "WorkingDocuments")
    private var linksDirectory: URL { root.appendingPathComponent("DocumentLinks",isDirectory:true) }
    // File coordination protects the package, but a failed operation can
    // report its status after the coordinator releases the grant. Serialize
    // local link replacement with status read-modify-write across all scenes.
    private static let linkWriteLock = NSLock()
    private func linkURL(_ id: UUID) -> URL { linksDirectory.appendingPathComponent(id.uuidString) }
    func link(_ id: UUID) throws -> FileLink? {
        let url = linkURL(id)
        guard FileManager.default.fileExists(atPath:url.path) else { return nil }
        return try decoder.decode(FileLink.self,from:Data(contentsOf:url))
    }
    func bind(_ id: UUID, at url: URL, writer: UUID, digest: Data, revision: Int, fileDocumentID: UUID?,
                      fileRevision: Int? = nil, retired:[NativePackage.Entry]? = nil, external:Bool = false, inkClock:Data? = nil,
                      metadata: Notebook? = nil, publication: ObjectPublicationReceipt? = nil, replacing expected: FileLink? = nil) throws {
        let bookmark = try url.bookmarkData(options:.minimalBookmark,includingResourceValuesForKeys:nil,relativeTo:nil)
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        var link = FileLink(bookmark:bookmark,writer:writer,digest:digest,revision:revision,fileRevision:fileRevision ?? revision,
                            fileDocumentID:fileDocumentID,path:path,external:external ? true : nil,retired:retired,
                            publication:publication,inkClock:inkClock,metadata:external ? metadata.map(DocumentMetadata.init) : nil)
        try FileManager.default.createDirectory(at:linksDirectory,withIntermediateDirectories:true)
        // A primary publication can succeed while another NSFileVersion is
        // still unavailable. Only the final version check can lift that pause.
        let cloud = external && fileDocumentID == id && Self.cloudPath(url) != nil
        var data = try encoder.encode(link)
        try Self.linkWriteLock.withLock {
            let current = cloud || expected != nil ? try self.link(id) : nil
            if let expected {
                guard let current, current.writer == expected.writer, current.path == expected.path,
                      current.digest == expected.digest, current.revision == expected.revision,
                      current.blocked == expected.blocked, current.conflictDigest == expected.conflictDigest else {
                    throw NoteError.invalid("另一窗口已更新文稿，请重试")
                }
            }
            if cloud, let current, current.writer == writer, current.isPausedExternal(id) {
                link.blocked = current.blocked
                link.conflictDigest = current.conflictDigest
                data = try encoder.encode(link)
            }
            try data.write(to: linkURL(id), options: .atomic)
        }
    }

    /// An existing library entry can be used offline even when the original
    /// security bookmark cannot resolve. This never opens a new external URL.
    public func pausedNotebook(_ id: UUID) throws -> Notebook? {
        guard let value = try link(id), value.isPausedExternal(id) else { return nil }
        let book = try db.transaction(write: false) {
            let note = try notebook(id)
            guard note.id == id, !note.pages.isEmpty, try revision(id) >= value.revision,
                  try db.query("SELECT COUNT(*) FROM pages WHERE doc=?", [.text(id.uuidString)],
                               read: { Int(sqlite3_column_int64($0, 0)) }).first == note.pages.count
            else { throw NativePackage.invalid }
            return note
        }
        guard let current = try link(id), current.isPausedExternal(id),
              current.writer == value.writer, current.path == value.path, current.digest == value.digest else { return nil }
        return book
    }

    public func syncBlockedReason(for id: UUID) throws -> String? {
        try link(id)?.blocked
    }

    public func markSyncBlocked(_ id: UUID, reason: String?) throws {
        _ = try markSyncBlocked(id, reason: reason, matching: nil)
    }

    private func markSyncBlocked(_ id: UUID, reason: String?, matching expected: FileLink?, incoming: Data? = nil) throws -> Bool {
        try Self.linkWriteLock.withLock {
            guard var value = try link(id) else { return false }
            if let expected {
                guard value.writer == expected.writer, value.path == expected.path,
                      value.digest == expected.digest, value.revision == expected.revision,
                      value.blocked == expected.blocked, value.conflictDigest == expected.conflictDigest else { return false }
            }
            let digest = reason == nil ? nil : (expected == nil && value.blocked == reason ? value.conflictDigest : incoming)
            if value.blocked != reason || value.conflictDigest != digest {
                value.blocked = reason
                value.conflictDigest = digest
                try encoder.encode(value).write(to: linkURL(id), options: .atomic)
            }
            return true
        }
    }

    func recordingSyncBlock<T>(_ id: UUID, binding: FileLink, _ operation: () throws -> T) throws -> T {
        do { return try operation() }
        catch let blocked as SyncBlockedError {
            let recorded: Bool
            do {
                recorded = try markSyncBlocked(id, reason: blocked.reason, matching: binding, incoming: blocked.incomingDigest)
            } catch {
                // The current session can still show the reason. Let the next
                // coordinated attempt recheck the binding before persisting it.
                Self.checkpointLog.error("Could not persist a sync pause, code=\((error as NSError).code)")
                throw blocked
            }
            guard recorded else { throw NoteError.invalid("另一窗口已更新文稿，请重试") }
            throw blocked
        }
    }

    func clearVersionPause(_ id: UUID, after paused: FileLink) throws {
        guard let current = try link(id), current.isPausedExternal(id), current.writer == paused.writer,
              current.blocked == paused.blocked, current.conflictDigest == paused.conflictDigest,
              try markSyncBlocked(id, reason: nil, matching: current)
        else { throw NoteError.invalid("另一窗口已更新文稿，请重试") }
    }

    private func unbind(_ id: UUID) throws {
        try Self.linkWriteLock.withLock { try FileManager.default.removeItem(at: linkURL(id)) }
        discardSearchIndex(for:id)
    }

    public func workingFile(for id: UUID) throws -> URL? { try link(id)?.url() }

    /// A window can resume from SQLite without opening the Files item again.
    /// Read the shared publication checkpoint, including commits by other scenes.
    public func hasUnpublishedEdits(_ id:UUID) throws -> Bool {
        guard let binding = try link(id) else { return true }
        return try revision(id) != binding.revision || hasPending(for: id)
    }

    package struct WorkingCheckpoints: Sendable {
        package var unpublished: [UUID] = []
        package var blocked: [UUID: String] = [:]
    }

    func workingCheckpoints() throws -> WorkingCheckpoints {
        // Do not resolve a bookmark or read an external manifest at startup.
        // A broken checkpoint must not prevent recovery of the other books.
        struct Checkpoint: Decodable {
            let revision: Int
            let blocked: String?
        }
        let rows = try db.query("""
            SELECT docs.id, docs.revision, doc_sync.pending IS NOT NULL
            FROM docs JOIN library ON library.doc=docs.id
            LEFT JOIN doc_sync ON doc_sync.doc=docs.id
            WHERE library.trashed=0
            """) { row in
                (UUID(uuidString: String(cString: sqlite3_column_text(row, 0))),
                 Int(sqlite3_column_int64(row, 1)), sqlite3_column_int(row, 2) != 0)
            }
        var result = WorkingCheckpoints()
        for (id, revision, pending) in rows {
            try Task.checkCancellation()
            guard let id else { continue }
            do {
                let data = try Data(contentsOf: linkURL(id), options: .mappedIfSafe)
                let binding = try decoder.decode(Checkpoint.self, from: data)
                if let reason = binding.blocked { result.blocked[id] = reason }
                else if revision != binding.revision || pending { result.unpublished.append(id) }
            } catch CocoaError.fileReadNoSuchFile {
                continue // The notebook is local or has never been published.
            } catch {
                Self.checkpointLog.error("Skipping unreadable file checkpoint, code=\((error as NSError).code)")
            }
        }
        return result
    }

    private func existingBinding(at url: URL, preferred: UUID) throws -> (UUID,FileLink)? {
        guard FileManager.default.fileExists(atPath:linksDirectory.path) else { return nil }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        func matching(_ id:UUID) throws -> (UUID,FileLink)? {
            guard let value = try link(id) else { return nil }
            // A fresh picker grant can replace an expired bookmark at the
            // same path. The manifest and all objects are verified before use.
            let current = (try? value.url())?.standardizedFileURL.resolvingSymlinksInPath().path
            guard (current ?? (value.external == true ? value.path : nil)) == path else { return nil }
            return (id,value)
        }
        if let match = try matching(preferred) { return match }
        let hint = workingPathHints[path]
        if let hint, hint != preferred, let match = try matching(hint) { return match }
        workingPathHints.removeValue(forKey:path)
        let ids = try FileManager.default.contentsOfDirectory(atPath:linksDirectory.path).compactMap(UUID.init(uuidString:))
        for id in ids where id != preferred && id != hint {
            if let match = try matching(id) { workingPathHints[path] = id; return match }
        }
        return nil
    }

    // A missing provider item can still own its address and pending edits.
    // Explicit copies must have an independent name even when bytes match.
    func importTarget(in directory:URL,stem:String,preferred:UUID) throws -> URL {
        let clean = Self.documentFilename(stem)
        var suffix = 1
        while true {
            try Task.checkCancellation()
            let name = suffix == 1 ? clean : "\(clean) (\(suffix))"
            let file = directory.appendingPathComponent(name + NotebookFileKind.working.suffix,isDirectory:true)
            if !FileManager.default.fileExists(atPath:file.path),
               try existingBinding(at:file,preferred:preferred) == nil { return file }
            suffix += 1
        }
    }

    func revision(_ id: UUID) throws -> Int {
        guard let n = try db.query("SELECT revision FROM docs WHERE id=?",[.text(id.uuidString)],read:{ Int(sqlite3_column_int64($0,0)) }).first else {
            throw NoteError.invalid("找不到文稿的本机编辑记录")
        }
        return n
    }

    nonisolated static func coordinatedWrite<T>(_ url: URL, _ write: (URL) throws -> T) throws -> T {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var error: NSError?, result: Result<T,Error>?
        NSFileCoordinator().coordinate(writingItemAt:url,options:[],error:&error) { actual in result = Result { try write(actual) } }
        if let error { throw error }
        guard let result else { throw NoteError.invalid("文件提供者未允许写入文稿") }
        return try result.get()
    }

    /// Publish the package first, then its rebuildable local binding. Never
    /// replace an unrelated file, including a name collision during migration.
    public func createWorkingFile(_ id: UUID, in folder: URL, external:Bool = false) throws -> URL {
        if let existing = try workingFile(for:id) { try saveWorkingFile(id); return existing }
        let (snapshot, state) = try captureForPublication(id) { try readSnapshot(id) }
        let structure = try publicationStructure(snapshot, state: state)
        let clock = try initialInkClock(snapshot)
        let position = try readingPosition(for:snapshot.document)
        let fm = FileManager.default
        let stem = Self.documentFilename(snapshot.document.title)
        let access = external && folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        if external { try Self.validateImportDestination(folder) }
        else { try fm.createDirectory(at:folder,withIntermediateDirectories:true) }
        return try Self.coordinatedWrite(folder) { directory in
            if external { try Self.validateImportDestination(directory) }
            // Another window may have published while the coordinator waited.
            if let existing = try workingFile(for:id) { return existing }
            try fm.createDirectory(at:linksDirectory,withIntermediateDirectories:true)
            let intent = linksDirectory.appendingPathComponent(id.uuidString+".creating")
            let writer: UUID
            if fm.fileExists(atPath:intent.path) {
                guard let saved = UUID(uuidString:try String(contentsOf:intent,encoding:.utf8)) else { throw NoteError.invalid("文稿创建记录损坏") }
                writer = saved
            } else {
                writer = UUID(); try Data(writer.uuidString.utf8).write(to:intent,options:.atomic)
            }
            var name = stem, suffix = 1
            // Resume an interrupted publication without claiming another document.
            while true {
                let file = directory.appendingPathComponent(name + NotebookFileKind.working.suffix,isDirectory:true)
                if !fm.fileExists(atPath:file.path) {
                    if external, try existingBinding(at:file,preferred:id) != nil {
                        suffix += 1; name = "\(stem) (\(suffix))"
                        continue
                    }
                    break
                }
                if let state = try? NotebookFilePackage.read(file), state.manifest.document.id == id,
                   state.manifest.fileWriter == writer {
                    try NotebookFilePackage.verifyPublication(state, in: file)
                    try bind(id,at:file,writer:writer,digest:state.digest,revision:state.manifest.revision,fileDocumentID:id,
                             external:external,inkClock:bindingClock(for:state.manifest,in:file),metadata:state.manifest.document)
                    try? fm.removeItem(at:intent)
                    return file
                }
                suffix += 1; name = "\(stem) (\(suffix))"
            }
            let file = directory.appendingPathComponent(name + NotebookFileKind.working.suffix,isDirectory:true)
            let temp = directory.appendingPathComponent("."+UUID().uuidString,isDirectory:true)
            defer { try? fm.removeItem(at:temp) }
            try Self.beforeWorkingFileWrite?()
            let state = try NotebookFilePackage.write(snapshot,at:temp,replacing:nil,writer:writer,position:position,pdf:asset,image:imageURL,audio:audioURL,
                                                      pageInkClocks:clock?.pages,pageStructure:structure.data,extraResources:structure.resources)
            try fm.moveItem(at:temp,to:file)
            try NativePackage.syncDirectory(directory)
            try bind(id,at:file,writer:writer,digest:state.digest,revision:snapshot.revision,fileDocumentID:id,
                     external:external,inkClock:clock?.binding,metadata:state.manifest.document)
            try? fm.removeItem(at:intent)
            return file
        }
    }

    public nonisolated static func documentFilename(_ title: String) -> String {
        let excluded = CharacterSet(charactersIn:"/:").union(.controlCharacters)
        let clean = title.components(separatedBy:excluded).joined(separator:"-")
            .trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:".")))
        var stem = ""
        for c in clean {
            guard stem.utf8.count + String(c).utf8.count <= 200 else { break }
            stem.append(c)
        }
        return stem.isEmpty ? String(localized: "笔记") : stem
    }

    public func externalWorkingFile(for id:UUID) throws -> URL? {
        guard let binding = try link(id), binding.external == true else { return nil }
        let url = try binding.url()
        return LocalDocuments.isOutsideDocuments(url) ? url : nil
    }

    // Keep this separate from FileLink.accepts. A remote writer's digest
    // cannot become a local checkpoint until the actual records are in SQLite.
    private func acceptInk(_ id:UUID, binding:FileLink, file:URL, url:URL, state:NotebookFilePackage.State,
                           publishing:Bool) throws -> Set<UUID>? {
        guard binding.external == true, binding.fileDocumentID == id, state.manifest.document.id == id,
              binding.digest != state.digest,
              let current = try link(id), current.writer == binding.writer, current.digest == binding.digest,
              current.revision == binding.revision, current.external == true,
              try !hasPending(for: id) else { return nil }
        return try receiveInk(id, binding: binding, local: revision(id), remote: state,
                              file: file, url: url, publishing: publishing)
    }

    /// A provider notification can race an active writer. Never publish or
    /// acknowledge pending local changes from a background read.
    public func refreshExternalInk(_ id:UUID) throws -> Set<UUID> {
        guard let url = try externalWorkingFile(for:id), let binding = try link(id),
              try revision(id) == binding.revision || hasPending(for: id) else { return [] }
        let cloud = try recordingSyncBlock(id, binding: binding) {
            try reconcileCloud(id,at:url,binding:binding,receiveOnly:true)
        }
        if let received = cloud {
            if try hasUnpublishedEdits(id) { return received }
            return received.union(try reconcileVersions(id,at:url, retrying: binding))
        }
        return try recordingSyncBlock(id, binding: binding) {
            try Self.readSelectedFile(url) { file in
                let state = try NotebookFilePackage.read(file)
                return try acceptInk(id,binding:binding,file:file,url:url,state:state,publishing:false) ?? []
            }
        }
    }

    public func saveWorkingFile(_ id: UUID) throws {
        _ = try saveWorkingFileReceivingInk(id)
    }

    public func saveWorkingFileReceivingInk(_ id: UUID) throws -> Set<UUID> {
        try Task.checkCancellation()
        guard let binding = try link(id) else { throw NoteError.invalid("工作文稿未发布") }
        let url = try binding.url()
        let received = try recordingSyncBlock(id, binding: binding) {
            try saveWorkingFileReceivingInk(id, binding: binding, at: url)
        }
        // Each peer records a failure against its own current binding. Do not
        // try to record it again against the pre-publication checkpoint.
        guard binding.isPausedExternal(id), Self.cloudPath(url) != nil,
              try !hasUnpublishedEdits(id) else { return received }
        return received.union(try reconcileVersions(id, at: url, retrying: binding))
    }

    private func saveWorkingFileReceivingInk(_ id: UUID, binding: FileLink, at url: URL) throws -> Set<UUID> {
        if binding.external == true, !LocalDocuments.isOutsideDocuments(url),
           !LocalDocuments.contains(url,in:LocalDocuments.home(for:root)) {
            throw NoteError.invalid("文件提供者未允许写入文稿")
        }
        if let received = try reconcileCloud(id,at:url,binding:binding) {
            return received
        }
        // Don't notify Files of a replacement just for leaving a reader at
        // the already published position. A real update rechecks inside the write.
        if try revision(id) == binding.revision, let changed = try Self.readSelectedFile(url, { file -> Set<UUID>? in
            let published = try NotebookFilePackage.read(file)
            guard let current = try link(id), current.digest == binding.digest,
                  current.revision == (try revision(id)) else { return nil }
            if published.digest != current.digest {
                return try acceptInk(id,binding:current,file:file,url:url,state:published,publishing:false)
            }
            guard current.accepts(published,localID:id,localRevision:current.revision) else { return nil }
            // Scrolling on one device should not create a cloud version that
            // can compete with the other device's edits.
            if current.external != true {
                guard try positionInUnchangedPackage(id,published:published) == published.manifest.readingPosition else { return nil }
            }
            try NotebookFilePackage.verifyObjects(published,in:file)
            if binding.blocked != nil, try !markSyncBlocked(id, reason: nil, matching: binding) {
                throw NoteError.invalid("另一窗口已更新文稿，请重试")
            }
            return []
        }) { return changed }
        return try Self.coordinatedWrite(url) { file in
            guard let link = try self.link(id), link.writer == binding.writer, try !hasPending(for: id),
                  try link.url().standardizedFileURL.resolvingSymlinksInPath().path == file.standardizedFileURL.resolvingSymlinksInPath().path else {
                throw NoteError.invalid("工作文稿未发布")
            }
            let old = try NotebookFilePackage.read(file)
            let localRevision = try revision(id)
            guard link.accepts(old,localID:id,localRevision:localRevision) else {
                if let changed = try acceptInk(id,binding:link,file:file,url:url,state:old,publishing:true) { return changed }
                throw NoteError.invalid("工作文稿暂时不可写")
            }
            let state: NotebookFilePackage.State
            var clockArchive: ClockArchive?
            var publishedClock: SyncVersionVector?
            if localRevision == link.revision {
                let filePosition = try positionInUnchangedPackage(id,published:old)
                if filePosition == old.manifest.readingPosition {
                    try NotebookFilePackage.verifyObjects(old,in:file)
                    state = old
                }
                else {
                    state = try NotebookFilePackage.update(old,at:file,pages:[],revision:old.manifest.revision,cues:old.manifest.cues,
                                                           writer:link.writer,position:filePosition)
                }
            } else {
                let position = try readingPosition(for:id)
                if old.manifest.document.id == id, let result = try updateWrittenPages(id,in:file,old:old,writer:link.writer,position:position) {
                    state = result
                } else {
                    let (snapshot, mergeState) = try captureForPublication(id) { try readSnapshot(id) }
                    let position = try readingPosition(for: snapshot.document)
                    let structure = try publicationStructure(snapshot, state: mergeState)
                    // A Files duplicate switches to its own document ID on
                    // this write. Its next save can use cloud reconciliation.
                    if link.external == true { publishedClock = mergeState.clock }
                    let clock = try clockForFullSave(snapshot,from:old,link:link)
                    clockArchive = clock
                    try Self.beforeWorkingFileWrite?()
                    state = try NotebookFilePackage.write(snapshot,at:file,replacing:old,writer:link.writer,position:position,pdf:asset,image:imageURL,audio:audioURL,pageInkClocks:clock?.pages,
                                                          pageStructure:structure.data,extraResources:structure.resources)
                }
            }
            if state.digest != link.digest || localRevision != link.revision {
                let local = LocalDocuments.contains(file, in: LocalDocuments.home(for: root))
                let retention = PublicationRetention(binding: link, disk: old, target: state,
                                                     targetClock: local ? nil : publishedClock)
                let pending = local || retention.retired.isEmpty ? nil : retention.retired
                try bind(id,at:url,writer:link.writer,digest:state.digest,revision:localRevision == link.revision ? localRevision : state.manifest.revision,
                         fileDocumentID:state.manifest.document.id,fileRevision:state.manifest.revision,retired:pending,
                         external:link.external == true,inkClock:clockArchive?.binding ?? state.manifest.inkClock,
                         metadata:state.manifest.document,publication:local ? nil : retention.publication)
                if local {
                    NotebookFilePackage.retire(retention.expired + retention.retired, after: state, in: file)
                } else {
                    retireExternalObjects(retention, after: state, in: file, binding: link)
                }
            }
            return []
        }
    }

    private func positionInUnchangedPackage(_ id:UUID,published:NotebookFilePackage.State) throws -> ReadingPosition? {
        let original = published.manifest.document
        if original.id == id { return try readingPosition(for:original) }
        let copy = try notebook(id)
        guard let position = try readingPosition(for:copy) else { return nil }
        guard let index = copy.pages.firstIndex(where:{ $0.id == position.pageID }), original.pages.indices.contains(index) else {
            throw NoteError.invalid("文稿的阅读页已改变")
        }
        return ReadingPosition(pageID:original.pages[index].id,point:position.point,alignment:position.alignment,zoom:position.zoom)
    }

    /// The revision, page payloads and causal history must come from the same
    /// WAL snapshot. File coordination and provider writes never hold this read.
    private func captureForPublication<T>(_ id: UUID, read: () throws -> T) throws -> (T, SyncDocumentState) {
        let (value, state, initialRevision) = try db.transaction(write: false) { () -> (T, SyncDocumentState, Int?) in
            let value = try read()
            if let state = try loadMergeState(for: id) { return (value, state, nil) }
            return (value, try ensureMergeState(for: id, persist: false), try revision(id))
        }
        if let initialRevision {
            // A new or legacy notebook may not have its first clock yet. Never
            // replace history that the editor installed while preparing it.
            try db.transaction {
                guard try revision(id) == initialRevision else { throw NoteError.invalid("文稿在保存期间改变，请重试") }
                if let current = try loadMergeState(for: id) {
                    guard current == state else { throw NoteError.invalid("文稿在保存期间改变，请重试") }
                } else {
                    try saveMergeState(state, for: id)
                }
            }
        }
        return (value, state)
    }

    private func publicationStructure(_ snapshot: DocumentSnapshot, state: SyncDocumentState) throws
        -> (data: Data, resources: [(kind: String, hash: String)]) {
        let archive = try projectedStructureArchive(note: snapshot.document, revision: snapshot.revision, state: state,
            pages: snapshot.pages, audio: snapshot.audio, cues: snapshot.cues, allowLegacyLocalOrder: true)
        return try structurePublicationData(for: archive, audio: snapshot.audio)
    }

    private func updateWrittenPages(_ id: UUID, in file: URL, old: NotebookFilePackage.State, writer: UUID,
                                    position: ReadingPosition?) throws -> NotebookFilePackage.State? {
        guard let base = try Self.readStructure(old.manifest, in: file) else { return nil }
        let (update, state) = try captureForPublication(id) { () -> (pages: [CommittedPage], revision: Int, cues: [AudioCue]?)? in
            guard try notebook(id) == old.manifest.document else { return nil }
            let current = try revision(id), previous = old.manifest.revision
            guard current >= previous else { throw NoteError.invalid("本机内容早于文件，未覆盖文稿") }
            if current == previous && position == old.manifest.readingPosition {
                return ([], current, old.manifest.cues)
            }
            // Read the actual committed revisions. A second window may have
            // edited another page before the first window reaches publication.
            let added = try db.query("""
                SELECT s.page FROM operations o JOIN strokes s ON s.id=o.target
                WHERE o.doc=? AND o.revision>? AND o.command='addStroke'
                """,[.text(id.uuidString),.int(Int64(previous))]) { String(cString:sqlite3_column_text($0,0)) }
            guard added.count == current-previous else { return nil }
            let ids = Set(added)
            let pages = try old.manifest.document.pages.filter { ids.contains($0.id.uuidString) }.map(committedPage)
            guard pages.count == ids.count else { return nil }
            // Ink can arrive from a window that was still showing a rotated page.
            // Let the full writer choose the format when the old one cannot encode it.
            let version = old.manifest.version
            if version < 5 && pages.contains(where: { page in
                page.strokes.contains { $0.link != nil || (version < 2 && $0.rotation != nil) }
            }) { return nil }
            // As in snapshot(), keep deleted pages' cues in SQLite for undo only.
            let cues = try old.manifest.audio.map { clips in
                let included = Set(old.manifest.document.pages.map(\.id))
                return try clips.flatMap { try audioCues(for:$0.id) }.filter { included.contains($0.page) }
            }
            return (pages, current, cues?.isEmpty == true ? nil : cues)
        }
        guard let update else { return nil }
        if update.revision == old.manifest.revision, position == old.manifest.readingPosition {
            try NotebookFilePackage.verifyObjects(old, in: file)
            return old
        }
        let audio = old.manifest.audio ?? []
        let projection = try projectedStructureArchive(note: old.manifest.document, revision: update.revision,
            state: state, pages: update.pages, audio: audio, cues: update.cues ?? [], reusing: base)
        let structure = try structurePublicationData(for: projection, audio: audio)
        try Self.beforeWorkingFileWrite?()
        return try NotebookFilePackage.update(old,at:file,pages:update.pages,revision:update.revision,cues:update.cues,
                                              writer:writer,position:position,pageStructure:structure.data)
    }

    /// Resolve by file location, not embedded UUID: a Files duplicate initially
    /// has identical bytes but must receive independent editable identities.
    public nonisolated func openWorkingFile(_ url: URL, preservingConflictsIn folder: URL? = nil, external:Bool = false,
                                           inspectPDF: @escaping @Sendable (URL)throws->[NotePage]) async throws -> Notebook {
        try await DocumentOpenQueue.shared.open(library:root,file:url) {
            try await self.readWorkingFile(url,recoveryFolder:folder,external:external,inspectPDF:inspectPDF)
        }
    }

    nonisolated func openImportedPackage(_ url:URL, destination:URL, external:Bool = false,
                                        inspectPDF:@escaping @Sendable (URL)throws->[NotePage]) async throws -> Notebook {
        try Task.checkCancellation()
        return try await DocumentOpenQueue.shared.open(library:root,file:url,ownedImport:true) {
            try await self.readWorkingFile(url,recoveryFolder:destination,external:external,importedCopy:true,inspectPDF:inspectPDF)
        }
    }

    private func readWorkingFile(_ url: URL, recoveryFolder: URL?, external:Bool, importedCopy:Bool = false,
                                 inspectPDF: @escaping @Sendable (URL)throws->[NotePage]) async throws -> Notebook {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        // A bookmark can follow a Files move back into the local library.
        let inHome = !external && recoveryFolder.map { LocalDocuments.contains(url,in:$0) } == true
        if !importedCopy, !inHome,
           let (id,binding) = try existingBinding(at:url,preferred:UUID()),
           try Self.cloudPath(url) != nil || hasPending(for: id) {
            do {
                let cloud = try recordingSyncBlock(id, binding: binding) {
                    try reconcileCloud(id,at:url,binding:binding,opening:true)
                }
                if cloud != nil { return try adoptFileName(id,at:url) }
            } catch let blocked as SyncBlockedError {
                // App opens can resume the verified local identity. Never use
                // this for an import, an unrelated package or a provider error.
                guard recoveryFolder != nil, external, let current = try link(id),
                      current.writer == binding.writer, current.digest == binding.digest,
                      current.path == binding.path, current.blocked == blocked.reason,
                      let local = try pausedNotebook(id) else { throw blocked }
                return local
            }
        }
        // Another scene can publish a new anchor without changing the document
        // revision. Read the manifest, local binding and objects under one grant.
        let (state,old,acceptedRevision) = try Self.readSelectedFile(url) { file -> (NotebookFilePackage.State,(UUID,FileLink)?,Int?) in
            let state = try NotebookFilePackage.read(file)
            let preferred = state.manifest.document.id
            let location = try existingBinding(at:url,preferred:preferred)
            // A second window may have claimed this name after it was chosen.
            if importedCopy, location != nil { throw NoteError.invalid("文稿在打开期间改变，请重新打开") }
            // A provider can implement a move as copy + delete, invalidating the
            // bookmark. Compare the original digest BEFORE trusting the new path.
            var old = location
            // Never infer a move from a provider outage or an explicit copy:
            // a different file can still carry the same embedded UUID/digest.
            if old == nil, !importedCopy, !external, let previous = try self.link(preferred), previous.external != true,
               let path = (try? previous.url().path) ?? previous.path,
               !FileManager.default.fileExists(atPath:path) || path == url.standardizedFileURL.resolvingSymlinksInPath().path {
                old = (preferred,previous)
            }
            guard let (id,link) = old, let local = try? revision(id) else {
                return (state,old,nil)
            }
            if !link.accepts(state,localID:id,localRevision:local) {
                if !inHome, local == link.revision,
                   try acceptInk(id,binding:link,file:file,url:url,state:state,publishing:false) != nil,
                   let received = try self.link(id) {
                    return (state,(id,received),received.revision)
                }
                return (state,old,nil)
            }
            try NotebookFilePackage.verifyObjects(state,in:file)
            // A provider that bypasses coordination can still replace the manifest.
            guard try NotebookFilePackage.verifiedDigest(file) == state.digest else {
                throw NoteError.invalid("文稿在打开期间改变，请重新打开")
            }
            if location == nil || link.fileDocumentID == nil || external || link.external == true {
                try bind(id,at:url,writer:link.writer,digest:link.digest,revision:link.revision,
                         fileDocumentID:link.fileDocumentID ?? preferred,fileRevision:link.fileRevision,retired:link.retired,
                         external:external || (!inHome && link.external == true),inkClock:link.inkClock ?? (try bindingClock(for:state.manifest,in:file)),metadata:state.manifest.document,publication:link.publication)
            }
            return (state,old,local)
        }
        if let (id,link) = old, let local = acceptedRevision {
            // Never request a coordinated write while still inside the read.
            if local != link.revision || state.digest != link.digest { try saveWorkingFile(id) }
            return try adoptFileName(id,at:url)
        }
        if let (id,binding) = old, binding.external == true, !inHome, try revision(id) != binding.revision {
            let received = try Self.coordinatedWrite(url) { file in
                guard try NotebookFilePackage.verifiedDigest(file) == state.digest else {
                    throw NoteError.invalid("文稿在打开期间改变，请重新打开")
                }
                return try acceptInk(id,binding:binding,file:file,url:url,state:state,publishing:true)
            }
            if received != nil { return try adoptFileName(id,at:url) }
        }
        if old == nil, !importedCopy, let recovered = try recoverFileLink(at:url,state:state,external:external) { return recovered }
        // Local publication does not prove that the provider received it.
        // Two offline writers can both have published revision N. Check for
        // actual local work before importing a fork under a different ID.
        var preservePublishedBranch = false
        if let (id,binding) = old, binding.external == true {
            preservePublishedBranch = try binding.fileDocumentID == state.manifest.document.id &&
                !db.query("SELECT 1 FROM operations WHERE doc=? LIMIT 1",[.text(id.uuidString)],read:{ _ in true }).isEmpty
            if recoveryFolder == nil, try revision(id) != binding.revision || preservePublishedBranch {
                // A single-file grant does not authorize a sibling recovery folder.
                throw NoteError.invalid("文件中的版本已改变，本机编辑仍保留。请从「文件」重开以查看外部版本。")
            }
        }
        // importNative commits the catalog entry. Verify the merge history
        // first so a malformed clock cannot leave an unbound copy on each retry.
        let verifiedClock = try Self.readSelectedFile(url) { file in
            guard try NotebookFilePackage.verifiedDigest(file) == state.digest else {
                throw NoteError.invalid("文稿在打开期间改变，请重新打开")
            }
            return try bindingClock(for:state.manifest,in:file)
        }
        let imported = try await importNative(url,copyIfPresent:true,inspectPDF:inspectPDF)
        // Preserve the old local working copy (including its history) if a
        // provider delivered different content. Never publish it over the new file.
        let installed = try Self.readSelectedFile(url,NotebookFilePackage.read)
        guard installed.digest == state.digest else { throw NoteError.invalid("文稿在打开期间改变，请重新打开") }
        if let (id,link) = old, id != imported.id {
            if try revision(id) != link.revision || preservePublishedBranch {
                let folder = (recoveryFolder ?? url.deletingLastPathComponent()).appendingPathComponent(String(localized:"冲突副本"),isDirectory:true)
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                let copy = folder.appendingPathComponent(Self.documentFilename(try notebook(id).title)+"-"+UUID().uuidString + NotebookFileKind.working.suffix,isDirectory:true)
                let temp = folder.appendingPathComponent("."+UUID().uuidString,isDirectory:true)
                defer { try? FileManager.default.removeItem(at:temp) }
                let saved = try NotebookFilePackage.write(snapshot(id),at:temp,replacing:nil,writer:link.writer,
                                                          position:readingPosition(for:id),pdf:asset,image:imageURL,audio:audioURL,
                                                          pageStructure:try structureArchiveData(for:id),
                                                          extraResources:try structurePublication(for:id).resources)
                try FileManager.default.moveItem(at:temp,to:copy)
                try NativePackage.syncDirectory(folder)
                try bind(id,at:copy,writer:link.writer,digest:saved.digest,revision:saved.manifest.revision,fileDocumentID:id)
            } else { try unbind(id) }
        }
        try bind(imported.id,at:url,writer:UUID(),digest:state.digest,revision:state.manifest.revision,
                 fileDocumentID:state.manifest.document.id,external:external || (!inHome && old?.1.external == true),inkClock:verifiedClock,metadata:state.manifest.document)
        if let anchor = state.manifest.readingPosition, anchor.isValid,
           let index = state.manifest.document.pages.firstIndex(where:{ $0.id == anchor.pageID }) {
            let restored = ReadingPosition(pageID:imported.pages[index].id,point:anchor.point,alignment:anchor.alignment,zoom:anchor.zoom)
            try saveReadingPosition(restored,for:imported.id)
        }
        return try adoptFileName(imported.id,at:url)
    }

    /// Losing only the file-link index must not manufacture a second copy of
    /// every existing notebook or discard its undo history. Reattach only if
    /// every independently validated file record matches the local checkpoint.
    private func recoverFileLink(at url: URL, state: NotebookFilePackage.State, external:Bool) throws -> Notebook? {
        let manifest = state.manifest, id = manifest.document.id
        guard try link(id) == nil, let local = try? snapshot(id), local.document == manifest.document,
              local.revision == manifest.revision, local.audio == manifest.audio ?? [],
              local.cues == manifest.cues ?? [], local.tags == manifest.tags ?? [] else { return nil }
        let matches = try Self.readSelectedFile(url) { file in
            let directory = try NativePackage.directory()
            defer { try? FileManager.default.removeItem(at:directory) }
            let verified = try NativePackage.unpack(file,in:directory)
            let pages = verified.entries.enumerated().filter { $0.element.kind == .page }
            guard pages.count == local.pages.count, try NotebookFilePackage.read(file).digest == state.digest else { return false }
            for ((index,entry),page) in zip(pages,local.pages) {
                let data = try Data(contentsOf:directory.appendingPathComponent(String(index)),options:.mappedIfSafe)
                guard entry.key == page.page.id.uuidString, verified.supportsColors(of:page),
                      try decoder.decode(CommittedPage.self,from:data) == page else { return false }
            }
            return true
        }
        guard matches else { return nil }
        try bind(id,at:url,writer:UUID(),digest:state.digest,revision:local.revision,fileDocumentID:id,external:external,
                 inkClock:try bindingClock(for:manifest,in:url),metadata:manifest.document)
        return try adoptFileName(id,at:url)
    }

    private func adoptFileName(_ id: UUID, at url: URL) throws -> Notebook {
        let name = url.deletingPathExtension().lastPathComponent
        let current = try notebook(id)
        if current.title == name { return current }
        if let link = try link(id) {
            let before = try revision(id)
            try perform(.rename(id,title:name))
            // Only the rename is already represented by the file name. Never
            // acknowledge another window's intervening, unpublished edit.
            if before == link.revision, try revision(id) == before + 1 {
                try bind(id,at:url,writer:link.writer,digest:link.digest,revision:before+1,fileDocumentID:link.fileDocumentID,
                         fileRevision:link.fileRevision ?? before,retired:link.retired,external:link.external == true,inkClock:link.inkClock,metadata:current,publication:link.publication)
            }
        }
        return try notebook(id)
    }

    // Only a previously validated binding at the same location can qualify.
    // An unbound Files duplicate with identical bytes still needs its own ID.
    struct IndexedWorkingFile {
        let id:UUID, revision:Int, digest:Data, fileDocumentID:UUID
    }

    func indexedWorkingFiles() throws -> [URL:IndexedWorkingFile] {
        var result = [URL:IndexedWorkingFile]()
        var seen = Set<URL>()
        let rows = try db.query("""
            SELECT library.doc,library.title,docs.revision FROM library JOIN docs ON docs.id=library.doc
            WHERE library.trashed=0
            """) { row in
                (UUID(uuidString:String(cString:sqlite3_column_text(row,0))),
                 String(cString:sqlite3_column_text(row,1)),Int(sqlite3_column_int64(row,2)))
            }
        for (id,title,revision) in rows {
            guard let id, let binding = try link(id), binding.external != true, let url = try? binding.url() else { continue }
            let path = url.standardizedFileURL.resolvingSymlinksInPath()
            guard seen.insert(path).inserted else { result.removeValue(forKey:path); continue }
            if let fileID = binding.fileDocumentID, binding.revision == revision, title == url.deletingPathExtension().lastPathComponent {
                result[path] = IndexedWorkingFile(id:id,revision:revision,digest:binding.digest,fileDocumentID:fileID)
            }
        }
        workingPathHints = Dictionary(result.map { ($0.key.path,$0.value.id) },uniquingKeysWith:{ first,_ in first })
        return result
    }

    func matchesIndexedFile(_ file:URL,entry:IndexedWorkingFile) throws -> Bool {
        try Self.readSelectedFile(file) { coordinated in
            // Another window can change the SQLite revision while the directory is scanned.
            let state = try NotebookFilePackage.read(coordinated)
            return try revision(entry.id) == entry.revision && state.digest == entry.digest &&
                state.manifest.document.id == entry.fileDocumentID
        }
    }

    /// Hide unavailable files, but retain the publication checkpoint for
    /// unsaved revisions so a temporary outage cannot detach local edits.
    public func discardUnavailableWorkingLinks() throws {
        _ = try liveWorkingDocumentIDs()
    }

    func liveWorkingDocumentIDs(checked:[UUID:URL] = [:], home:URL? = nil, includingExternal:Bool = false,
                                unreadable:Set<URL> = []) throws -> Set<UUID> {
        var present = Set<UUID>()
        let fm = FileManager.default
        guard fm.fileExists(atPath:linksDirectory.path) else { return [] }
        for name in try fm.contentsOfDirectory(atPath:linksDirectory.path) {
            guard let id = UUID(uuidString:name) else { continue }
            if let url = checked[id],fm.fileExists(atPath:url.path) {
                present.insert(id)
                continue
            }
            guard let link = try link(id) else { continue }
            if home != nil && !includingExternal && link.external == true { continue }
            if includingExternal && link.isPausedExternal(id) {
                present.insert(id)
                continue
            }
            guard let url = link.availableURL() else {
                // A provider can be offline, locked or waiting for a fresh
                // grant. Even a clean link is needed to retain undo and identity.
                if link.external != true, try revision(id) == link.revision { try unbind(id) }
                continue
            }
            guard link.visible(url,in:home,includingExternal:includingExternal),
                  !unreadable.contains(url.standardizedFileURL.resolvingSymlinksInPath()) else { continue }
            present.insert(id)
        }
        return present
    }

    /// The UI uses only documents that still exist as files. The SQLite rows
    /// remain a rebuildable cache; a deleted/moved file must not appear as a
    /// ghost entry in search, tabs or recent documents.
    public func fileCatalog(in home:URL? = nil, includingExternal:Bool = false) throws -> LibraryCatalog {
        let raw = try catalog()
        let present = Set(raw.entries.compactMap { entry -> UUID? in
            guard !entry.trashed else { return nil }
            do {
                guard let link = try link(entry.id), home == nil || includingExternal || link.external != true else { return nil }
                if includingExternal && link.isPausedExternal(entry.id) { return entry.id }
                guard let url = link.availableURL(), link.visible(url,in:home,includingExternal:includingExternal) else { return nil }
                return entry.id
            } catch {
                // The catalog can omit one unreadable link without deleting
                // the binding or taking the rest of the library offline.
                Self.checkpointLog.error("Cannot read catalog link, code=\((error as NSError).code)")
                return nil
            }
        })
        return LibraryCatalog(folders:[],entries:raw.entries.filter { present.contains($0.id) })
    }

    /// Remove link records whose file was deleted from the app's working
    /// folder. Files outside that folder stay linked so a provider that is
    /// temporarily offline is not mistaken for a deletion.
    public func pruneMissingWorkingFiles(in folder: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath:linksDirectory.path) else { return }
        let links = try fm.contentsOfDirectory(atPath:linksDirectory.path)
        let prefix = folder.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        for name in links {
            guard let id = UUID(uuidString:name),let link = try link(id),link.external != true else { continue }
            let path = (try? link.url())?.standardizedFileURL.resolvingSymlinksInPath().path ?? link.path
            guard let path,path.hasPrefix(prefix),!fm.fileExists(atPath:path) else { continue }
            if try revision(id) == link.revision { try unbind(id) }
        }
    }
}
