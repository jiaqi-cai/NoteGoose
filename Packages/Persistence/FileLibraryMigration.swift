import DocumentCore
import Foundation
import NativeDocumentIO

/// The Files hierarchy is the library. Never submit a user folder or the
/// contents of a working package to the automatic import pipeline.
public enum LocalDocuments {
    /// The scanner and original-file receipts must use the same public root.
    public static func home(for library:URL, in documents:URL = .documentsDirectory) -> URL {
        guard library.deletingLastPathComponent().lastPathComponent == "RestoredLibraries",
              let id = UUID(uuidString:library.lastPathComponent) else { return documents }
        return documents.appendingPathComponent("恢复的笔记-"+id.uuidString,isDirectory:true)
    }

    private static func reserved(_ name:String) -> Bool {
        if name.caseInsensitiveCompare("ImportedOriginals") == .orderedSame { return true }
        for prefix in ["恢复的笔记-","FileChecks-"] where name.hasPrefix(prefix) {
            if UUID(uuidString:String(name.dropFirst(prefix.count))) != nil { return true }
        }
        return false
    }

    /// A resolved bookmark may have followed a move into another local library.
    public static func isOutsideDocuments(_ url:URL, documents:URL = .documentsDirectory) -> Bool {
        let root = documents.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return !url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.starts(with:root)
    }

    public static func contains(_ url:URL, in home:URL) -> Bool {
        let root = home.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let path = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard path.starts(with:root) else { return false }
        let relative = path.dropFirst(root.count)
        guard let first = relative.first else { return true }
        if reserved(first) || relative.contains(where:{ $0.hasPrefix(".") }) ||
            relative.dropLast().contains(where:{ NotebookFileKind.resolve(($0 as NSString).pathExtension) == .working }) {
            return false
        }
        return true
    }

    public static func importSources(in home:URL) throws -> [URL] {
        try leaves(in:home, packages:false)
    }

    public static func workingPackages(in home:URL) throws -> [URL] {
        try leaves(in:home,packages:true)
    }

    private static func leaves(in home:URL, packages:Bool) throws -> [URL] {
        var files = [URL]()
        var failed:Error?
        let keys:Set<URLResourceKey> = [.isDirectoryKey,.isRegularFileKey,.isSymbolicLinkKey]
        guard let entries = FileManager.default.enumerator(at:home,includingPropertiesForKeys:Array(keys),
                options:[.skipsHiddenFiles],errorHandler:{ _,error in failed = error; return false }) else {
            throw NoteError.invalid("无法浏览文稿目录")
        }
        while let file = entries.nextObject() as? URL {
            let attributes = try file.resourceValues(forKeys:keys)
            if attributes.isSymbolicLink == true || (entries.level == 1 && reserved(file.lastPathComponent)) {
                entries.skipDescendants()
                continue
            }
            let ext = file.pathExtension.lowercased()
            if attributes.isDirectory == true {
                if NotebookFileKind.resolve(ext) == .working {
                    entries.skipDescendants()
                    if packages { files.append(file) }
                }
            } else if !packages, attributes.isRegularFile == true,
                      ["pdf","png","jpeg","jpg","zip"].contains(ext) || NotebookFileKind.isExchangeFile(ext) {
                files.append(file)
            }
        }
        if let failed { throw failed }
        return files
    }
}

extension NotebookStore {
    /// The old store remains usable, including trash, cross-notebook undo and
    /// recording history. The independent archive must pass a real restore
    /// before the first working document is made visible.
    public func prepareFileLibrary(in destination: URL) async throws {
        let fm = FileManager.default
        let state = root.appendingPathComponent("FileMigration",isDirectory:true)
        let done = state.appendingPathComponent("completed")
        try fm.createDirectory(at:destination,withIntermediateDirectories:true)
        guard !fm.fileExists(atPath:done.path) else { return }
        try fm.createDirectory(at:state,withIntermediateDirectories:true)
        let catalog = try catalog()
        if !catalog.entries.isEmpty {
            let backup = state.appendingPathComponent("迁移前资料库.ngbackup")
            if !fm.fileExists(atPath:backup.path) { try await exportLibraryBackup(to:backup) }
            let verification = state.appendingPathComponent("verify-"+UUID().uuidString)
            defer { try? fm.removeItem(at:verification) }
            try await Self.restoreLibraryBackup(backup,to:verification)
        }
        var paths = [UUID:URL](), remaining = catalog.folders
        while !remaining.isEmpty {
            let previousCount = remaining.count
            var deferred = [LibraryFolder]()
            for folder in remaining {
                let parent: URL
                if let id = folder.parent {
                    guard let found = paths[id] else { deferred.append(folder); continue }
                    parent = found
                } else { parent = destination }
                let stem = Self.documentFilename(folder.name)
                var path = parent.appendingPathComponent(stem,isDirectory:true)
                var suffix = 1
                while paths.values.contains(where:{ $0.path.caseInsensitiveCompare(path.path) == .orderedSame }) {
                    suffix += 1; path = parent.appendingPathComponent("\(stem) (\(suffix))",isDirectory:true)
                }
                try fm.createDirectory(at:path,withIntermediateDirectories:true)
                paths[folder.id] = path
            }
            guard deferred.count < previousCount else { throw NoteError.invalid("旧资料库文件夹存在循环或缺失父目录") }
            remaining = deferred
        }
        for entry in catalog.entries where !entry.trashed {
            try Task.checkCancellation()
            _ = try createWorkingFile(entry.id,in:entry.folder.flatMap { paths[$0] } ?? destination)
        }
        try Data().write(to:done,options:.atomic)
    }

    /// Template supplied to the system browser. It is not added to the editing
    /// index until Files finishes creating it at the user's chosen location.
    public nonisolated static func blankWorkingFile(in directory: URL, paper: PaperTemplate = .blank) throws -> URL {
        let page = NotePage(mapping:try PageMapping(crop:PageBox(width:595,height:842)),sourceIndex:nil, template:paper == .blank ? nil : paper)
        let note = Notebook(title:String(localized: "未命名笔记"),sourceHash:nil,pages:[page])
        let snapshot = DocumentSnapshot(document:note,revision:0,pages:[CommittedPage(page:page,strokes:[])])
        let url = directory.appendingPathComponent(note.title + NotebookFileKind.working.suffix,isDirectory:true)
        _ = try NotebookFilePackage.write(snapshot,at:url,replacing:nil,writer:UUID(),position:nil,
                                          pdf:{ _ in directory },image:{ _ in directory },audio:{ _ in directory })
        return url
    }

    /// Rebuild the searchable local index from Files, even when no library
    /// database survived. Packages are leaves; never follow directory symlinks.
    public func indexWorkingFiles(in folder: URL, inspectPDF: @escaping @Sendable (URL)throws->[NotePage]) async throws {
        _ = try await scanWorkingFiles(in:folder,inspectPDF:inspectPDF)
        try pruneMissingWorkingFiles(in:folder)
    }

    /// Omit the filter for a whole-store inventory. App clients supply a
    /// policy: home only, or home plus individually authorized documents.
    /// Never enumerate or download the contents of bookmarked directories.
    public func reconciledFileCatalog(in folder:URL,includingExternal:Bool? = nil,
                                      onUnreadable:(@Sendable (URL,Error) async throws -> Void)? = nil,
                                      inspectPDF:@escaping @Sendable (URL)throws->[NotePage]) async throws -> LibraryCatalog {
        let scan = try await scanWorkingFiles(in:folder,onUnreadable:onUnreadable,inspectPDF:inspectPDF)
        let present = try liveWorkingDocumentIDs(checked:scan.checked,home:includingExternal == nil ? nil : folder,
            includingExternal:includingExternal == true,unreadable:scan.unreadable)
        return try LibraryCatalog(folders:[],entries:catalog().entries.filter { !$0.trashed && present.contains($0.id) })
    }

    private func scanWorkingFiles(in folder:URL,onUnreadable:(@Sendable (URL,Error) async throws -> Void)? = nil,
                                  inspectPDF:@escaping @Sendable (URL)throws->[NotePage]) async throws
        -> (checked:[UUID:URL],unreadable:Set<URL>) {
        let files = try LocalDocuments.workingPackages(in:folder)
        let known = try indexedWorkingFiles()
        var checked = [UUID:URL]()
        var opened = false, unreadable = Set<URL>()
        for file in files {
            try Task.checkCancellation()
            do {
                if let expected = known[file.standardizedFileURL.resolvingSymlinksInPath()],
                   try matchesIndexedFile(file,entry:expected) {
                    checked[expected.id] = file
                    continue
                }
                // Opening a changed file can suspend and rebind other documents.
                // Only reuse resolved paths after an entirely unchanged scan.
                _ = try await openWorkingFile(file,preservingConflictsIn:folder,inspectPDF:inspectPDF)
                opened = true
            } catch {
                guard let onUnreadable, !(error is CancellationError) else { throw error }
                try await onUnreadable(file,error)
                unreadable.insert(file.standardizedFileURL.resolvingSymlinksInPath())
            }
        }
        return (opened ? [:] : checked,unreadable)
    }
}
