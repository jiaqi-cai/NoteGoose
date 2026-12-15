// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import EditorKit
import Foundation
import PDFEngine
import Persistence

extension LibraryModel {
    func sourcePermissions(_ note: Notebook, store: NotebookStore) async throws -> PDFPermissions {
        try await withPDFPasswords { try await readSourcePermissions(note, store: store) }
    }

    /// A presented panel needs to host its own password challenge. Sending
    /// a global browser request would dismiss that panel before it can share.
    func readSourcePermissions(_ note: Notebook, store: NotebookStore) async throws -> PDFPermissions {
        let session = passwordSession
        return try await Task.detached {
            var rights = PDFPermissions.unrestricted
            for hash in Set(note.pages.compactMap(note.hash(for:))) {
                rights = try rights.combined(with: PDFProtection.permissions(store.asset(hash), session: session))
            }
            return rights
        }.value
    }

    static func isExternal(_ url:URL,home:URL) throws -> Bool {
        if LocalDocuments.contains(url,in:home) { return false }
        // Keep other restored libraries and the original-recovery area isolated.
        guard LocalDocuments.isOutsideDocuments(url) else {
            throw NoteError.invalid(String(localized:"请选择当前资料库或外部位置的文件或文件夹"))
        }
        return true
    }

    func readDocument(_ url:URL,store:NotebookStore) async throws -> Notebook {
        guard let filesDirectory else { throw NoteError.invalid(String(localized:"资料库尚未就绪")) }
        let external = try Self.isExternal(url,home:filesDirectory)
        let book = try await withPDFPasswords {
            // Retry a partially delivered cloud package outside file coordination.
            // Every attempt still checks the manifest, objects and file binding.
            for pause in [250,750,1500,3000] where external && url.pathComponents.contains("com~apple~CloudDocs") {
                do { return try await store.openWorkingFile(url,preservingConflictsIn:filesDirectory,external:true) { try PDFSource.pages($0) } }
                catch NoteError.invalid(let reason) where reason == "原生笔记包的格式、记录长度或校验和无效" {
                    try await Task.sleep(for:.milliseconds(pause))
                }
            }
            return try await store.openWorkingFile(url,preservingConflictsIn:filesDirectory,external:external) { try PDFSource.pages($0) }
        }
        if let entry = try await store.catalogEntry(forOpenedFile:book.id), !entry.trashed,
           let slot = catalog.entries.firstIndex(where:{ $0.id == book.id }) {
            if catalog.entries[slot] != entry {
                var entries = catalog.entries
                entries[slot] = entry
                catalog = LibraryCatalog(folders:catalog.folders,entries:entries)
            }
        } else {
            // Reconcile both identities after a remote edit or a conflict.
            catalog = try await store.fileCatalog(in:filesDirectory,includingExternal:true)
        }
        return book
    }

    func reopen(_ id:UUID,store:NotebookStore) async throws -> Notebook {
        if let local = try await store.pausedNotebook(id) { return local }
        guard let url = try await store.workingFile(for:id) else {
            throw NoteError.invalid(String(localized:"笔记本当前不可用"))
        }
        return try await readDocument(url,store:store)
    }

    func openEntry(_ id: UUID, at pageID:UUID? = nil, search:SearchSelection? = nil,initialAnchor:ReadingPosition? = nil) async {
        guard await readerViewport?.finishInlineText() != false else { return }
        guard let store, !working else { return }
        working = true; defer { working = false }
        do {
            let book = try await reopen(id,store:store)
            if let search, !book.pages.contains(where:{ $0.id == search.destination.page }) { throw NoteError.invalid(String(localized: "搜索结果的页面已移除")) }
            await open(book,at:pageID,search:search,initialAnchor:initialAnchor)
        }
        catch { message = error.localizedDescription }
    }

    /// A new branch can produce exactly the same localized pause reason.
    func refreshConflictBranch(_ id: UUID) {
        guard let store, blockedReasons[id] != nil else { return }
        Task { [weak self] in
            let key: UUID?
            do { key = try await store.conflictIdentifier(for: id) }
            catch {
                // A transient binding read must not detach a verified copy.
                // The next delivery or foreground refresh will retry.
                return
            }
            guard let self, self.store === store, self.blockedReasons[id] != nil else { return }
            if self.conflictKeys[id] != key {
                self.conflictTasks.removeValue(forKey: id)?.cancel()
                self.conflictCopies[id] = nil
                self.conflictKeys[id] = key
            }
            if key != nil { self.reconcileConflictCopies() }
        }
    }

    /// The local editor never waits for a second provider read. A rejected
    /// copy or an offline provider leaves the pause and its retry action intact.
    func reconcileConflictCopies() {
        conflictKeys = conflictKeys.filter { blockedReasons[$0.key] != nil }
        let remaining = conflictCopies.filter { blockedReasons[$0.key] != nil }
        if remaining != conflictCopies { conflictCopies = remaining }
        for id in Array(conflictTasks.keys) where blockedReasons[id] == nil {
            conflictTasks.removeValue(forKey: id)?.cancel()
        }
        guard let store, let home = filesDirectory,
              home == LocalDocuments.home(for: store.root) else { return }
        for id in blockedReasons.keys where conflictTasks[id] == nil && conflictCopies[id] == nil {
            let session = passwordSession
            conflictTasks[id] = Task(priority: .utility) { [weak self] in
                defer {
                    if !Task.isCancelled, self?.store === store { self?.conflictTasks[id] = nil }
                }
                for delay in [0, 3, 15, 60] {
                    do {
                        if delay != 0 { try await Task.sleep(for: .seconds(delay)) }
                        guard !Task.isCancelled, self?.store === store, self?.blockedReasons[id] != nil else { return }
                        guard let key = try await store.conflictIdentifier(for: id), !Task.isCancelled else { return }
                        self?.conflictKeys[id] = key
                        guard let copy = try await store.preserveConflict(id, in: home, allowsPDF: {
                            try PDFProtection.permissions($0, session: session).copy
                        }, inspectPDF: { try PDFSource.pages($0) }) else { return }
                        let entry = try await store.catalogEntry(forOpenedFile: copy.id)
                        guard try await store.conflictIdentifier(for: id) == key, let self, self.store === store, !Task.isCancelled, self.blockedReasons[id] != nil,
                              let entry, !entry.trashed else { return }
                        if !self.catalog.entries.contains(where: { $0.id == copy.id }) {
                            self.catalog = LibraryCatalog(folders: self.catalog.folders, entries: [entry] + self.catalog.entries)
                        }
                        self.conflictCopies[id] = copy.id
                        return
                    } catch is CancellationError { return }
                    catch is PDFPasswordRequest { return }
                    catch { continue }
                }
            }
        }
    }

    // MARK: - Named versions

    func saveVersion(document:UUID,name:String) async throws {
        guard let store,!working else { throw NoteError.invalid(String(localized: "请等当前操作完成")) }
        working = true
        defer { working = false }
        if active?.id == document {
            readerViewport?.finishInput()
            await flush()
            guard unsaved == 0 else { throw NoteError.invalid(String(localized: "当前笔迹尚未保存")) }
        }
        let note = try await store.notebook(document)
        guard try await sourcePermissions(note,store:store).copy else { throw NoteError.invalid(String(localized: "原件权限禁止保存独立版本")) }
        try await store.createVersion(of:document,label:name)
    }

    func recoverVersion(_ version:NotebookVersion,document:UUID) async throws -> UUID {
        guard let store,let filesDirectory,!working,let entry = catalog.entries.first(where:{ $0.id == document && !$0.trashed }) else { throw NoteError.invalid(String(localized: "笔记本当前不可用")) }
        working = true
        defer { working = false }
        let copy = try await withPDFPasswords {
            try await store.restoreVersion(version.id,of:document,folder:entry.folder,title:entry.title+" · "+version.label) { file in
                guard try PDFProtection.permissions(file).copy else { throw NoteError.invalid(String(localized: "原件权限禁止恢复为独立笔记")) }
                return try PDFSource.pages(file)
            }
        }
        _ = try await store.createWorkingFileInBackground(copy.id,in:filesDirectory)
        catalog = try await store.fileCatalog(in:filesDirectory,includingExternal:true)
        return copy.id
    }
}
