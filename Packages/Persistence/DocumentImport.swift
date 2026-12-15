import DocumentCore
import Darwin
import Foundation
import NativeDocumentIO

public struct DocumentImportRequest: Sendable {
    public enum SourcePolicy: Sendable {
        /// Files picked from another app or another provider must never be
        /// moved or deleted by the importer.
        case keep
        /// Files already copied into this app's Documents directory are USB /
        /// Files staging input. They move to a visible recovery directory only
        /// after the published package has been verified.
        case quarantine
    }

    public let url: URL
    public let destination: URL
    public let policy: SourcePolicy
    public let deduplicate: Bool
    public let delivery: NotebookStore.Delivery?
    /// A folder authorized by the picker must already exist. Only subfolders
    /// in the imported hierarchy may be created beneath it.
    public let externalDestination: Bool

    public init(url: URL, destination: URL, policy: SourcePolicy = .keep, deduplicate: Bool = false,
                delivery: NotebookStore.Delivery? = nil, externalDestination: Bool = false) {
        self.url = url
        self.destination = destination
        self.policy = policy
        self.deduplicate = deduplicate
        self.delivery = delivery
        self.externalDestination = externalDestination
    }
}

public struct DocumentImportProgress: Sendable {
    public enum Phase: String, Sendable {
        case preparing, extracting, importing, finished
    }
    public let phase: Phase
    public let completed: Int
    public let total: Int
    public let current: String

    public init(phase: Phase, completed: Int, total: Int, current: String) {
        self.phase = phase; self.completed = completed; self.total = total; self.current = current
    }

    public var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, Double(completed) / Double(total))
    }
}

public struct DocumentImportFailure: Sendable, Equatable {
    public let name: String
    public let message: String
}

public struct ImportedDocument: Sendable, Equatable {
    public let id: UUID
    public let title: String
    public let url: URL
    public let version: UUID?
    public let originalID: UUID?

    public init(id: UUID, title: String, url: URL, version: UUID? = nil, originalID: UUID? = nil) {
        self.id = id; self.title = title; self.url = url; self.version = version; self.originalID = originalID
    }
}

public struct DocumentImportReport: Sendable {
    public var imported = [ImportedDocument]()
    public var skipped = [String]()
    public var failures = [DocumentImportFailure]()
    public var canceled = false
    public var sourceWarnings = [String]()

    public var didChangeLibrary: Bool { !imported.isEmpty }
    public var summary: String {
        var parts = [String]()
        if !imported.isEmpty { parts.append(String(localized: "已导入 \(imported.count) 个文档")) }
        if !skipped.isEmpty { parts.append(String(localized: "跳过 \(skipped.count) 个未支持项目")) }
        if !failures.isEmpty { parts.append(String(localized: "\(failures.count) 个失败")) }
        if canceled { parts.append(String(localized: "已取消")) }
        return parts.isEmpty ? String(localized: "没有发现可导入的文件") : parts.joined(separator:"，")
    }
}

extension NotebookStore {
    /// The caller retains the picker grant throughout creation or import.
    public nonisolated static func validateImportDestination(_ directory:URL) throws {
        var info = stat()
        guard directory.isFileURL, lstat(directory.path,&info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              FileManager.default.isWritableFile(atPath:directory.path),
              !ImportPaths.insidePackage(directory),
              !ImportPaths.insidePackage(directory.resolvingSymlinksInPath()) else {
            throw ImportPaths.unavailable
        }
    }

    /// One conversion path for Files, Finder/USB, drag and drop, the share
    /// extension, folders and ZIP archives. Individual failures never abort
    /// the rest of the batch, and sources are only retired after the package
    /// has been read back successfully.
    public nonisolated func importDocuments(_ requests: [DocumentImportRequest],
                                inspectPDF: @escaping @Sendable (URL) throws -> [NotePage],
                                allowsPDFVersion: @escaping @Sendable (URL) throws -> Bool = { _ in true },
                                recover: (@Sendable (Error) async throws -> Bool)? = nil,
                                progress: @escaping @Sendable (DocumentImportProgress) -> Void = { _ in }) async -> DocumentImportReport {
        // A batch owns its directory walk, provider waits and ZIP decompression.
        // Keep the writer available to the editor, including during cancellation.
        let worker = Task.detached(priority: .utility) {
            let context = ImportContext(store: self, inspectPDF: inspectPDF,
                                        allowsPDFVersion: allowsPDFVersion, recover: recover, progress: progress)
            return await context.run(requests)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// Called on launch and before an automatic import, off the UI thread.
    public nonisolated func purgeImportedOriginals() {
        ImportWorkspace.purgeAbandoned(in: root)
        OriginalRetention(library:root,documents:.documentsDirectory).purge()
    }
}

private extension ImportContext {
    /// Packages are leaves. Expansion is only for user-visible folders and for
    /// a freshly extracted ZIP in private storage.
    func importEngineDirectory(_ source: URL, into destination: URL, policy: DocumentImportRequest.SourcePolicy,
                               deduplicate: Bool) async {
        let name = NotebookStore.documentFilename(source.lastPathComponent)
        let target = ImportPaths.existingDirectory(destination.appendingPathComponent(name,isDirectory:true))
        // The selected parent may be the source's own parent. Check the
        // effective output tree before creating anything or enumerating input.
        do {
            let input = source.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map { $0.lowercased() }
            // Resolve the existing parent, even when the output leaf does
            // not exist yet (e.g. a picked /var path aliasing /private/var).
            let parent = target.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            let output = parent.pathComponents.map { $0.lowercased() } + [target.lastPathComponent.lowercased()]
            guard !output.starts(with:input), !input.starts(with:output) else {
                throw NoteError.invalid("请另选目标文件夹，不能导入到原文件夹或其子文件夹")
            }
            try prepareDestination(target)
        } catch { fail(source.lastPathComponent,error); return }

        let sourcePath = source.standardizedFileURL.resolvingSymlinksInPath().path
        guard let enumerator = fm.enumerator(at:source,includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey,.fileSizeKey],
                                              options:[.skipsHiddenFiles]) else {
            fail(source.lastPathComponent,NoteError.invalid("无法读取文件夹"))
            return
        }
        while let item = enumerator.nextObject() as? URL {
            if canceled || Task.isCancelled { canceled = true; return }
            let values = try? item.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                enumerator.skipDescendants()
                skip(item.lastPathComponent,String(localized: "符号链接不会导入"))
                continue
            }
            let itemPath = item.standardizedFileURL.resolvingSymlinksInPath().path
            guard itemPath.hasPrefix(sourcePath + "/") else { continue }
            let relative = itemPath.dropFirst(sourcePath.count).trimmingCharacters(in:CharacterSet(charactersIn:"/"))
            guard !relative.isEmpty else { continue }
            let destinationDirectory = target.appendingPathComponent((relative as NSString).deletingLastPathComponent,isDirectory:true)
            if values?.isDirectory == true {
                let ext = item.pathExtension.lowercased()
                if NotebookFileKind.resolve(ext) == .working {
                    enumerator.skipDescendants()
                    await importPackage(item,destination:destinationDirectory,policy:policy,deduplicate:deduplicate)
                } else if ext == "zip" {
                    enumerator.skipDescendants()
                    await importEngineZIP(item,into:destinationDirectory,policy:policy,deduplicate:deduplicate)
                } else {
                    do { try prepareDestination(destinationDirectory) }
                    catch { fail(item.lastPathComponent,error) }
                }
            } else {
                await importFile(item,destination:destinationDirectory,policy:policy,deduplicate:deduplicate,delivery:nil)
            }
        }
        if policy == .quarantine, !canceled, !Task.isCancelled {
            ImportPaths.removeEmptyDirectories(source)
        }
    }

    func importEngineZIP(_ source: URL, into destination: URL, policy: DocumentImportRequest.SourcePolicy,
                         deduplicate: Bool) async {
        guard zipDepth < 3 else {
            fail(source.lastPathComponent,NoteError.invalid("ZIP 嵌套层级过深"))
            return
        }
        let original = policy == .quarantine ? try? OriginalRetention.capture(source) : nil
        report(.extracting,source.lastPathComponent)
        let workspace: ImportWorkspace
        do { workspace = try ImportWorkspace(library: store.root) }
        catch { fail(source.lastPathComponent,error); return }
        defer { workspace.remove() }
        let staging = workspace.directory
        let extraction = Progress(totalUnitCount:-1)
        do {
            try await withTaskCancellationHandler {
                try ZipExtract.extract(source,to:staging,progress:extraction)
            } onCancel: { extraction.cancel() }
            try Task.checkCancellation()
        } catch is CancellationError {
            cancel()
            return
        } catch {
            fail(source.lastPathComponent,error)
            return
        }
        let failuresBefore = failures.count
        let skippedBefore = skipped.count, importedBefore = imported.count
        zipDepth += 1
        defer { zipDepth -= 1 }

        do {
            let roots = try fm.contentsOfDirectory(at:staging,includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey],
                                                   options:[.skipsHiddenFiles])
            if roots.isEmpty {
                skip(source.lastPathComponent,String(localized: "ZIP 中没有文件"))
            } else if roots.count == 1, let only = roots.first,
                      try only.resourceValues(forKeys:[.isDirectoryKey]).isDirectory == true {
                if NotebookFileKind.resolve(only.pathExtension) == .working {
                    await importPackage(only,destination:destination,policy:.keep,deduplicate:deduplicate)
                } else {
                    await importEngineDirectory(only,into:destination,policy:.keep,deduplicate:deduplicate)
                }
            } else if roots.count == 1, let only = roots.first {
                await importFile(only,destination:destination,policy:.keep,deduplicate:deduplicate,delivery:nil)
            } else {
                let folder = ImportPaths.existingDirectory(destination.appendingPathComponent(
                    NotebookStore.documentFilename(source.deletingPathExtension().lastPathComponent),isDirectory:true))
                try prepareDestination(folder)
                for root in roots.sorted(by:{ $0.lastPathComponent < $1.lastPathComponent }) {
                    if canceled || Task.isCancelled { canceled = true; break }
                    let isDirectory = try root.resourceValues(forKeys:[.isDirectoryKey]).isDirectory == true
                    if isDirectory, NotebookFileKind.resolve(root.pathExtension) == .working {
                        await importPackage(root,destination:folder,policy:.keep,deduplicate:deduplicate)
                    } else if isDirectory {
                        await importEngineDirectory(root,into:folder,policy:.keep,deduplicate:deduplicate)
                    } else {
                        await importFile(root,destination:folder,policy:.keep,deduplicate:deduplicate,delivery:nil)
                    }
                }
            }
        } catch {
            fail(source.lastPathComponent,error)
        }
        if failures.count == failuresBefore, skipped.count == skippedBefore,
           imported.count > importedBefore, !canceled, !Task.isCancelled {
            retire(source,policy,original)
        } else if policy == .quarantine {
            sourceWarnings.append(source.lastPathComponent+String(localized: " 保留在收件位置：部分内容导入失败，可修正后重试"))
        }
    }
}

/// Keep the deduplication lookup and publication in order across windows. Only
/// matching names in the same library and output directory wait for each other.
private actor PDFImportReservations {
    static let shared = PDFImportReservations()

    struct Key: Hashable, Sendable {
        let library, destination, stem: String
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    // An empty queue means a caller owns the reservation.
    private var queues: [Key: [Waiter]] = [:]

    func acquire(_ key: Key) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if queues[key] != nil {
                    queues[key]?.append(Waiter(id: id, continuation: continuation))
                } else {
                    queues[key] = []
                    continuation.resume()
                }
            }
        } onCancel: {
            Task { await self.cancel(key, id: id) }
        }
    }

    private func cancel(_ key: Key, id: UUID) {
        guard let index = queues[key]?.firstIndex(where: { $0.id == id }) else { return }
        queues[key]?.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    func release(_ key: Key) {
        if queues[key]?.isEmpty == false {
            queues[key]?.removeFirst().continuation.resume()
        } else {
            queues[key] = nil
        }
    }
}

/// One sequential task owns the counters and callbacks of a recursive batch.
private final class ImportContext {
    let store: NotebookStore
    let inspectPDF: @Sendable (URL) throws -> [NotePage]
    let allowsPDFVersion: @Sendable (URL) throws -> Bool
    let recover: (@Sendable (Error) async throws -> Bool)?
    let progress: @Sendable (DocumentImportProgress) -> Void
    var imported = [ImportedDocument]()
    var skipped = [String]()
    var failures = [DocumentImportFailure]()
    var sourceWarnings = [String]()
    var canceled = false
    var completed = 0
    var total = 0
    var zipDepth = 0
    private let fm = FileManager.default
    private var reported = Set<String>()
    private var destinationRoot:URL?
    private var selectedIdentity:PackageIdentity?

    init(store: NotebookStore, inspectPDF: @escaping @Sendable (URL) throws -> [NotePage],
         allowsPDFVersion: @escaping @Sendable (URL) throws -> Bool,
         recover: (@Sendable (Error) async throws -> Bool)?,
         progress: @escaping @Sendable (DocumentImportProgress) -> Void) {
        self.store = store
        self.inspectPDF = inspectPDF
        self.allowsPDFVersion = allowsPDFVersion
        self.recover = recover
        self.progress = progress
    }

    /// A password challenge or a provider operation can suspend the batch.
    /// Recheck the selected directory and walk each output component without
    /// following pre-existing links, including those in merged folder trees.
    func prepareDestination(_ directory:URL) throws {
        guard let root = destinationRoot, !ImportPaths.insidePackage(directory) else { throw ImportPaths.unavailable }
        let base = root.standardizedFileURL.pathComponents
        let path = directory.standardizedFileURL.pathComponents
        guard path.starts(with:base) else { throw ImportPaths.unavailable }
        if let selectedIdentity {
            guard (try? PackageIdentity(root)) == selectedIdentity else { throw ImportPaths.unavailable }
        } else {
            try fm.createDirectory(at:root,withIntermediateDirectories:true)
            try NotebookStore.validateImportDestination(root)
        }
        var folder = root
        for component in path.dropFirst(base.count) {
            folder.appendPathComponent(component,isDirectory:true)
            var info = stat()
            if lstat(folder.path,&info) != 0 {
                guard errno == ENOENT else { throw ImportPaths.unavailable }
                try fm.createDirectory(at:folder,withIntermediateDirectories:false)
            } else if info.st_mode & S_IFMT != S_IFDIR { throw ImportPaths.unavailable }
        }
    }

    // Only retry a read/inspection that failed before its commit. Keep the
    // enclosing archive, earlier successes and publication steps out of the loop.
    private func retrying<T>(_ inspect: () async throws -> T) async throws -> T {
        while true {
            try Task.checkCancellation()
            do { return try await inspect() }
            catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                guard let recover, try await recover(error) else { throw error }
            }
        }
    }

    func run(_ requests: [DocumentImportRequest]) async -> DocumentImportReport {
        if requests.contains(where:{ $0.policy == .quarantine }) { purgeHistory() }
        report(.preparing,String(localized: "准备导入"))
        for request in requests {
            if canceled || Task.isCancelled { canceled = true; break }
            reported.removeAll()
            report(.importing,request.url.lastPathComponent)
            destinationRoot = request.destination
            selectedIdentity = nil
            if request.externalDestination {
                do {
                    try NotebookStore.validateImportDestination(request.destination)
                    selectedIdentity = try PackageIdentity(request.destination)
                } catch { fail(request.url.lastPathComponent,error); continue }
            }
            if request.policy == .quarantine {
                guard ImportPaths.isInsideDocuments(request.url) else {
                    fail(request.url.lastPathComponent,NoteError.invalid("只处理 App 文件共享目录中的自动导入文件"))
                    continue
                }
            }
            if request.url.pathExtension.lowercased() == "zip" {
                await importEngineZIP(request.url,into:request.destination,policy:request.policy,
                                      deduplicate:request.deduplicate)
            } else {
                await importFile(request.url,destination:request.destination,policy:request.policy,
                                 deduplicate:request.deduplicate,delivery:request.delivery)
            }
        }
        report(.finished,String(localized: "完成"))
        var result = DocumentImportReport()
        result.imported = imported; result.skipped = skipped; result.failures = failures
        result.canceled = canceled; result.sourceWarnings = sourceWarnings
        return result
    }

    func importFile(_ source: URL, destination: URL, policy: DocumentImportRequest.SourcePolicy,
                    deduplicate: Bool, delivery: NotebookStore.Delivery?) async {
        if canceled || Task.isCancelled { canceled = true; return }
        let values = try? source.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        if values?.isSymbolicLink == true { skip(source.lastPathComponent,String(localized: "符号链接不会导入")); return }
        if values?.isDirectory == true {
            if NotebookFileKind.resolve(source.pathExtension) == .working {
                await importPackage(source,destination:destination,policy:policy,deduplicate:deduplicate)
            } else if source.pathExtension.lowercased() == "zip" {
                await importEngineZIP(source,into:destination,policy:policy,deduplicate:deduplicate)
            } else {
                await importEngineDirectory(source,into:destination,policy:policy,deduplicate:deduplicate)
            }
            return
        }
        let ext = source.pathExtension.lowercased()
        let countsAsDocument = ["pdf","png","jpeg","jpg"].contains(ext) || NotebookFileKind.isExchangeFile(ext)
        let original = policy == .quarantine && countsAsDocument ? try? OriginalRetention.capture(source) : nil
        if countsAsDocument { total += 1 }
        defer { if countsAsDocument { completed += 1 } }
        do {
            if countsAsDocument, selectedIdentity != nil { try prepareDestination(destination) }
            switch ext {
            case "pdf":
                let key = deduplicate ? PDFImportReservations.Key(
                    library: store.root.standardizedFileURL.resolvingSymlinksInPath().path,
                    destination: destination.standardizedFileURL.resolvingSymlinksInPath().path,
                    stem: NotebookStore.documentFilename(source.deletingPathExtension().lastPathComponent)
                ) : nil
                if let key { try await PDFImportReservations.shared.acquire(key) }
                defer { if let key { Task { await PDFImportReservations.shared.release(key) } } }
                if let key {
                    try Task.checkCancellation()
                    let hash = try original?.digest ?? NotebookStore.readSelectedFile(source, ImportFileStamp.digest)
                    for note in try await store.notebooks()
                        where note.sourceHash == hash && NotebookStore.documentFilename(note.title) == key.stem {
                        guard let existing = try? await store.workingFile(for:note.id) else { continue }
                        if existing.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path == key.destination,
                           let state = try? NotebookFilePackage.read(existing), state.manifest.document.sourceHash == hash,
                           state.manifest.entries.contains(where:{ $0.kind == .pdf && $0.key == hash }),
                           (try? NotebookFilePackage.verifyObjects(state,in:existing)) != nil {
                            skip(source.lastPathComponent,String(localized: "资料库已包含同一 PDF"))
                            retire(source,policy,original)
                            return
                        }
                    }
                }
                let note = try await retrying {
                    try await store.importPDF(source,folder:nil,delivery:delivery) { [inspectPDF,selectedIdentity,destinationRoot] input in
                        let pages = try inspectPDF(input)
                        // Detect a revoked or replaced picker grant before the
                        // PDF transaction commits a notebook with no output.
                        if let selectedIdentity, let destinationRoot,
                           (try? PackageIdentity(destinationRoot)) != selectedIdentity { throw ImportPaths.unavailable }
                        return pages
                    }
                }
                let url = try await verifyWorkingFile(note,in:destination)
                imported.append(ImportedDocument(id:note.id,title:note.title,url:url))
                retire(source,policy,original)
            case "png","jpeg","jpg":
                let note = try await store.importImage(source,folder:nil,delivery:delivery)
                let url = try await verifyWorkingFile(note,in:destination)
                imported.append(ImportedDocument(id:note.id,title:note.title,url:url))
                retire(source,policy,original)
            case _ where NotebookFileKind.resolve(ext) == .working:
                throw NativePackage.invalid
            case _ where NotebookFileKind.isExchangeFile(ext):
                let received = try await retrying {
                    try await store.importFileVersion(source,folder:nil,delivery:delivery,
                        allowsVersion:allowsPDFVersion,inspectPDF:inspectPDF)
                }
                let note = received.notebook
                let url = try await verifyWorkingFile(note,in:destination)
                imported.append(ImportedDocument(id:note.id,title:note.title,url:url,
                                                 version:received.version,originalID:received.originalID))
                retire(source,policy,original)
            case "zip":
                await importEngineZIP(source,into:destination,policy:policy,deduplicate:deduplicate)
            case _ where NotebookFileKind.resolve(ext) == .backup:
                skip(source.lastPathComponent,String(localized: "资料库备份请在维护页恢复"))
            default:
                skip(source.lastPathComponent,String(localized: "不支持的文件类型"))
            }
        } catch is CancellationError {
            canceled = true
        } catch {
            fail(source.lastPathComponent,error)
        }
    }

    func importPackage(_ source: URL, destination: URL, policy: DocumentImportRequest.SourcePolicy, deduplicate: Bool) async {
        do {
            try Task.checkCancellation()
            let state = try NotebookStore.readSelectedFile(source,NotebookFilePackage.read)
            if deduplicate, let existing = try await store.workingFile(for:state.manifest.document.id),
               fm.fileExists(atPath:existing.path),
               let current = try? NotebookFilePackage.read(existing), current.digest == state.digest,
               (try? NotebookFilePackage.verifyObjects(current,in:existing)) != nil {
                skip(source.lastPathComponent,String(localized: "资料库已包含此工作文稿"))
                // A package is a directory. Never schedule recursive deletion.
                return
            }
            try prepareDestination(destination)
            let target = try await store.importTarget(in:destination,stem:source.deletingPathExtension().lastPathComponent,
                                                      preferred:state.manifest.document.id)
            let identity: PackageIdentity
            if policy == .quarantine {
                identity = try PackageIdentity(source)
                try Task.checkCancellation()
                try fm.moveItem(at:source,to:target)
            } else {
                let staging = destination.appendingPathComponent("."+UUID().uuidString,isDirectory:true)
                try fm.createDirectory(at:staging,withIntermediateDirectories:false)
                identity = try PackageIdentity(staging)
                do {
                    try NotebookStore.readSelectedFile(source) {
                        try NotebookFilePackage.copyPublication(state,from:$0,to:staging)
                    }
                    try Task.checkCancellation()
                    try NotebookStore.coordinatedWrite(destination) { directory in
                        guard try PackageIdentity(directory) == PackageIdentity(destination),
                              try PackageIdentity(staging) == identity else { throw ImportPaths.unavailable }
                        try prepareDestination(destination)
                        try fm.moveItem(at:staging,to:target)
                    }
                } catch {
                    if (try? PackageIdentity(staging)) == identity { try? fm.removeItem(at:staging) }
                    throw error
                }
            }
            do {
                // Import can remap a Files duplicate. The original manifest ID
                // belongs to the source until the first edit of the new copy.
                try NativePackage.syncDirectory(destination)
                let note = try await retrying {
                    guard try PackageIdentity(target) == identity,
                          try NotebookFilePackage.read(target).digest == state.digest else { throw NativePackage.invalid }
                    return try await store.openImportedPackage(target,destination:destination,
                                                               external:selectedIdentity != nil,inspectPDF:inspectPDF)
                }
                imported.append(ImportedDocument(id:note.id,title:note.title,url:target))
            } catch {
                identity.rollback(target,state:state,original:policy == .quarantine ? source : nil)
                throw error
            }
        } catch is CancellationError {
            canceled = true
        } catch {
            fail(source.lastPathComponent,error)
        }
    }

    /// A user-visible name can refer to another package by the time inspection finishes.
    private struct PackageIdentity: Equatable {
        let device:Int32
        let inode:UInt64
        let birth: Int64

        init(_ url:URL) throws {
            var info = stat()
            guard lstat(url.path,&info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw NativePackage.invalid }
            device = info.st_dev
            inode = info.st_ino
            birth = Int64(info.st_birthtimespec.tv_sec) &* 1_000_000_000 &+ Int64(info.st_birthtimespec.tv_nsec)
        }

        func rollback(_ target:URL,state:NotebookFilePackage.State,original:URL?) {
            var error:NSError?
            NSFileCoordinator().coordinate(writingItemAt:target,options:[],error:&error) { folder in
                let fm = FileManager.default
                guard (try? Self(folder)) == self,
                      (try? NotebookFilePackage.verifiedDigest(folder)) == state.digest else { return }
                if let original {
                    try? fm.moveItem(at:folder,to:original)
                    return
                }
                let index = NotebookFilePackage.index
                var hashes = Set(state.manifest.entries.map(\.sha256))
                if let structure = state.manifest.pageStructure { hashes.insert(structure.sha256) }
                guard let objects = try? NotebookFilePackage.objects(folder),
                      (try? Set(fm.contentsOfDirectory(atPath:folder.path))) == [index,"Objects"],
                      (try? Set(fm.contentsOfDirectory(atPath:objects.path))) == hashes else { return }
                for entry in state.manifest.entries {
                    let object = objects.appendingPathComponent(entry.sha256)
                    guard (try? NotebookFilePackage.size(object)) == entry.size,
                          (try? NotebookStore.hash(object)) == entry.sha256 else { return }
                }
                if let structure = state.manifest.pageStructure {
                    let object = objects.appendingPathComponent(structure.sha256)
                    guard (try? NotebookFilePackage.size(object)) == structure.size,
                          (try? NotebookStore.hash(object)) == structure.sha256 else { return }
                }
                // Never recursively delete a visible directory. Ignore new, unowned entries.
                guard (try? Self(folder)) == self, (try? NotebookFilePackage.verifiedDigest(folder)) == state.digest else { return }
                for hash in hashes { _ = unlink(objects.appendingPathComponent(hash).path) }
                _ = unlink(folder.appendingPathComponent(index).path)
                _ = rmdir(objects.path)
                _ = rmdir(folder.path)
            }
        }
    }

    private func verifyWorkingFile(_ note: Notebook, in destination: URL) async throws -> URL {
        try prepareDestination(destination)
        if try await store.workingFile(for:note.id) == nil {
            _ = try await store.createWorkingFileInBackground(note.id,in:destination,external:selectedIdentity != nil)
        }
        guard let url = try await store.workingFile(for:note.id), fm.fileExists(atPath:url.path) else {
            throw NoteError.invalid("工作文稿未发布")
        }
        let state = try NotebookFilePackage.read(url)
        try NotebookFilePackage.verifyObjects(state,in:url)
        guard state.manifest.document.id == note.id,
              state.manifest.document.sourceHash == note.sourceHash,
              state.manifest.document.pages.map(\.id) == note.pages.map(\.id) else {
            throw NoteError.invalid("工作文稿发布校验失败")
        }
        return url
    }

    func fail(_ name: String, _ error: Error) {
        failures.append(DocumentImportFailure(name:name,message:error.localizedDescription))
        progress(DocumentImportProgress(phase:.importing,completed:completed,total:max(total,completed+1),current:name))
    }

    func skip(_ name: String, _ message: String) {
        if reported.insert(name+"\u{0}"+message).inserted { skipped.append(name+" · "+message) }
    }

    func cancel() { canceled = true }

    func report(_ phase: DocumentImportProgress.Phase,_ current: String) {
        progress(DocumentImportProgress(phase:phase,completed:completed,total:max(total,completed+1),current:current))
    }

    func retire(_ source: URL,_ policy: DocumentImportRequest.SourcePolicy,_ original:OriginalRetention.Fingerprint?) {
        guard policy == .quarantine,!canceled,!Task.isCancelled else { return }
        do {
            guard let original else { throw CocoaError(.fileReadUnknown) }
            try OriginalRetention(library:store.root,documents:.documentsDirectory).retire(source,matching:original)
        } catch {
            sourceWarnings.append(source.lastPathComponent+String(localized: " 已导入，但原件未能移入 ImportedOriginals：")+error.localizedDescription)
        }
    }

    private func purgeHistory() {
        store.purgeImportedOriginals()
    }
}

/// Files owns the public folder. Only a private receipt authorizes retiring a
/// single unchanged file. Losing that receipt intentionally leaves the file.
struct OriginalRetention {
    let library:URL
    let documents:URL
    init(library:URL,documents:URL) {
        self.library = library
        self.documents = LocalDocuments.home(for:library,in:documents)
    }

    private var receipts:URL { library.appendingPathComponent("OriginalReceipts",isDirectory:true) }
    private var history:URL { documents.appendingPathComponent("ImportedOriginals",isDirectory:true) }
    private let fm = FileManager.default

    struct Identity:Codable,Equatable {
        let device:Int32
        let inode:UInt64
        let created,modified:Int64
    }
    struct Fingerprint:Codable,Equatable {
        let identity:Identity
        let digest:String
    }
    private struct Receipt:Codable {
        let name:String
        let retired:Date
        let file:Fingerprint
        var day:String { String(ISO8601DateFormatter().string(from:retired).prefix(10)) }
    }

    private static func identity(_ directory:Int32,_ name:String) throws -> Identity {
        var info = stat()
        guard fstatat(directory,name,&info,AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG,info.st_nlink == 1 else { throw CocoaError(.fileReadUnknown) }
        func nanos(_ time:timespec) -> Int64 { Int64(time.tv_sec) &* 1_000_000_000 &+ Int64(time.tv_nsec) }
        return Identity(device:info.st_dev,inode:info.st_ino,created:nanos(info.st_birthtimespec),modified:nanos(info.st_mtimespec))
    }

    static func capture(_ source:URL) throws -> Fingerprint {
        let before = try identity(AT_FDCWD,source.path)
        let hash = try NotebookStore.hash(source)
        guard try identity(AT_FDCWD,source.path) == before else { throw CocoaError(.fileReadUnknown) }
        return Fingerprint(identity:before,digest:hash)
    }

    // The system container may itself be reached through /var. Start at the
    // supplied sandbox root and refuse links for every user-controlled name.
    private func openDay(_ day:String,create:Bool) throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        func child(_ parent:Int32,_ name:String) throws -> Int32 {
            if create,mkdirat(parent,name,0o700) != 0,errno != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
            }
            let fd = openat(parent,name,flags)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
            return fd
        }
        let home = Darwin.open(documents.path,flags)
        guard home >= 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        defer { Darwin.close(home) }
        let directory = try child(home,history.lastPathComponent)
        defer { Darwin.close(directory) }
        return try child(directory,day)
    }

    @discardableResult
    func retire(_ source:URL,matching original:Fingerprint,now:Date = Date()) throws -> URL {
        guard LocalDocuments.contains(source,in:documents),
              try Self.identity(AT_FDCWD,source.path) == original.identity else {
            throw CocoaError(.fileReadUnknown)
        }
        let day = String(ISO8601DateFormatter().string(from:now).prefix(10))
        let folder = history.appendingPathComponent(day,isDirectory:true)
        if !fm.fileExists(atPath:receipts.path) { try fm.createDirectory(at:receipts,withIntermediateDirectories:false) }
        guard try fm.attributesOfItem(atPath:receipts.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let fd = try openDay(day,create:true)
        defer { Darwin.close(fd) }
        let target = ImportPaths.uniqueItem(in:folder,from:source)
        let receipt = Receipt(name:target.lastPathComponent,retired:now,file:original)
        let ticket = receipts.appendingPathComponent(UUID().uuidString)
        let data = try PropertyListEncoder().encode(receipt)
        // No cross-volume copy or replacement. A crash between the move and
        // receipt publication leaves a recoverable, untracked original.
        guard renameatx_np(AT_FDCWD,source.path,fd,receipt.name,UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
        }
        try data.write(to:ticket,options:.atomic)
        return target
    }

    func purge(now:Date = Date()) {
        guard (try? fm.attributesOfItem(atPath:receipts.path)[.type] as? FileAttributeType) == .typeDirectory,
              let tickets = try? fm.contentsOfDirectory(at:receipts,includingPropertiesForKeys:nil,options:.skipsHiddenFiles) else { return }
        for ticket in tickets {
            if Task.isCancelled { return }
            guard UUID(uuidString:ticket.lastPathComponent) != nil,
                  (try? fm.attributesOfItem(atPath:ticket.path)[.type] as? FileAttributeType) == .typeRegular,
                  let data = try? Data(contentsOf:ticket),
                  let entry = try? PropertyListDecoder().decode(Receipt.self,from:data),
                  now.timeIntervalSince(entry.retired) >= 7*86400,
                  !entry.name.isEmpty,entry.name != ".",entry.name != "..",
                  !entry.name.contains("/"),!entry.name.contains("\0") else { continue }
            let folder = history.appendingPathComponent(entry.day,isDirectory:true)
            let target = folder.appendingPathComponent(entry.name)
            // Pin the directory with no symlinks, including at intermediate
            // components. unlinkat without AT_REMOVEDIR never removes trees.
            guard let fd = try? openDay(entry.day,create:false) else { continue }
            defer { Darwin.close(fd) }
            guard (try? Self.identity(fd,entry.name)) == entry.file.identity else { continue }
            var error:NSError?
            NSFileCoordinator().coordinate(writingItemAt:target,options:.forDeleting,error:&error) { item in
                guard item.standardizedFileURL == target.standardizedFileURL,
                      (try? Self.capture(item)) == entry.file,
                      (try? Self.identity(fd,entry.name)) == entry.file.identity,
                      unlinkat(fd,entry.name,0) == 0 else { return }
                _ = unlink(ticket.path)
            }
        }
    }
}

enum ImportPaths {
    static let fm = FileManager.default

    static var unavailable:NoteError { .invalid("目标文件夹不可写或已更改，请重新选择") }

    static func insidePackage(_ url:URL) -> Bool {
        url.pathComponents.contains { NotebookFileKind.resolve(($0 as NSString).pathExtension) == .working }
    }

    static func uniqueItem(in directory: URL, from source: URL) -> URL {
        let leaf = source.lastPathComponent
        let ext = (leaf as NSString).pathExtension
        let stem = (leaf as NSString).deletingPathExtension
        var candidate = directory.appendingPathComponent(leaf)
        var suffix = 1
        while fm.fileExists(atPath:candidate.path) {
            suffix += 1
            let name = ext.isEmpty ? "\(stem) (\(suffix))" : "\(stem) (\(suffix)).\(ext)"
            candidate = directory.appendingPathComponent(name)
        }
        return candidate
    }

    static func existingDirectory(_ url: URL) -> URL {
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath:url.path,isDirectory:&isDirectory), isDirectory.boolValue { return url }
        if fm.fileExists(atPath:url.path) {
            var suffix = 1
            var candidate = url
            while fm.fileExists(atPath:candidate.path) {
                suffix += 1
                candidate = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent) (\(suffix))",isDirectory:true)
            }
            return candidate
        }
        return url
    }

    static func isInsideDocuments(_ url: URL) -> Bool {
        let documents = URL.documentsDirectory.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return path.hasPrefix(documents)
    }

    static func removeEmptyDirectories(_ root: URL) {
        guard let enumerator = fm.enumerator(at:root,includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey],options:[.skipsHiddenFiles]) else { return }
        guard NotebookFileKind.resolve(root.pathExtension) != .working else { return }
        var directories = [root]
        while let item = enumerator.nextObject() as? URL {
            if Task.isCancelled { return }
            if NotebookFileKind.resolve(item.pathExtension) == .working {
                enumerator.skipDescendants()
                continue
            }
            guard let values = try? item.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]) else { continue }
            if values.isDirectory == true && values.isSymbolicLink != true { directories.append(item) }
        }
        for directory in directories.sorted(by:{ $0.path.count > $1.path.count }) {
            if Task.isCancelled { return }
            // Never recursively delete files delivered between an emptiness check and removal.
            _ = rmdir(directory.path)
        }
    }
}
