import SwiftUI
import Combine
import AudioEngine
import AVFoundation
import DocumentCore
import Persistence
import PDFEngine
import PDFTiles
import ExportEngine
import ImageEngine
import SearchEngine
import InkEngine
import EditorKit

/// A .notegoose document is a file package. File coordination also delivers
/// changes to its contents (including a replaced manifest) to this presenter.
/// Never read or save synchronously while the provider is coordinating a write.
private final class ExternalInkPresenter: NSObject, NSFilePresenter {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()
    private let notify: @MainActor @Sendable (Bool) -> Void

    init(url:URL, notify:@escaping @MainActor @Sendable (Bool) -> Void) {
        presentedItemURL = url
        self.notify = notify
        super.init()
        presentedItemOperationQueue.maxConcurrentOperationCount = 1
    }
    func presentedItemDidChange() {
        Task { @MainActor [notify] in notify(false) }
    }
    func presentedItemDidGain(_ version:NSFileVersion) { presentedItemDidChange() }
    func presentedSubitemDidChange(at url:URL) { presentedItemDidChange() }
    func presentedSubitemDidAppear(at url:URL) { presentedItemDidChange() }
    func presentedItemDidMove(to newURL:URL) {
        // Resolve the saved bookmark again instead of trusting an arbitrary URL.
        Task { @MainActor [notify] in notify(true) }
    }
}

/// Shared by the SwiftUI reader and the browser's separate hosting controller.
/// Writing preferences are global. Each window owns its reading preferences.
@MainActor
enum ReaderPreferences {
    static let store = UserDefaults.standard
    static let paperKey = "notebook.defaultPaper"
    static var defaultPaper: PaperTemplate {
        store.string(forKey:paperKey).flatMap(PaperTemplate.init(rawValue:)) ?? .blank
    }
    static let fingerWriting = "ink.fingerWriting.v1"
    static let leftHanded = "workspace.leftHanded"
    static let partialEraser = "ink.eraser.partial.v1"
    static let nightPaper = "reader.nightPaper"

    static func readingKey(_ prefix:String) -> String {
        prefix + "primary."
    }

    static func scrollAxis(_ key:String) -> AppStorage<ReaderScrollAxis> {
        let previous = store.string(forKey:"reader.scrollAxis").flatMap(ReaderScrollAxis.init(rawValue:)) ?? .vertical
        return AppStorage(wrappedValue:previous,key+"scrollAxis",store:store)
    }

    static func singlePage(_ key:String) -> AppStorage<Bool> {
        AppStorage(wrappedValue:store.bool(forKey:"reader.singlePage"),key+"singlePage",store:store)
    }
}

@MainActor
final class LibraryModel: ObservableObject {
    let tileRenderer: TileRenderer = .application
    struct WindowEdit {
        let source: ObjectIdentifier
        let library: URL
        let document: UUID
        let page: UUID?
        let geometry: Bool
    }
    static let windowEdits = PassthroughSubject<WindowEdit,Never>()
    private var peerEvents = [WindowEdit]()
    private var peerRefresh: Task<Void,Never>?
    private var peerSubscription: AnyCancellable?
    private var externalObservation: AnyCancellable?
    private var externalSetup: Task<Void,Never>?
    private var externalDelay: Task<Void,Never>?
    private var externalToken = UUID()
    private var externalReadPending = false
    let dragWindow = UUID()
    private static let dragWindows = NSMapTable<NSUUID,LibraryModel>.strongToWeakObjects()

    init() {
        Self.dragWindows.setObject(self,forKey:dragWindow as NSUUID)
        peerSubscription = Self.windowEdits.sink { [weak self] event in self?.receiveWindowEdit(event) }
    }
    struct IncomingVersion:Identifiable {
        let id:UUID
        let original:UUID
        let label,title:String
    }
    @Published var incomingVersions:[IncomingVersion] = []
    @Published var catalog = LibraryCatalog()
    @Published private(set) var tabs = WorkspaceTabs()
    private var windowSession: String?
    private var physicalSession: String?
    private var primaryWindow = false
    private static var startedScene = false
    private var primaryRoot: URL?
    @Published private(set) var restoredLibraries = [RestoredLibrary]()
    @Published private(set) var selectedLibraryID: UUID?
    @Published private(set) var filesDirectory: URL?
    @Published private(set) var readyForBrowsing = false
    private static var preparingFiles = [URL:Task<Void,Error>]()
    struct RestoredLibrary: Identifiable {
        let id: UUID
        let created: Date
        var title: String { String(localized: "恢复于 ") + created.formatted(date:.numeric,time:.standard) }
    }
    private var preferences:UserDefaults { ReaderPreferences.store }
    private var restoredDirectory:URL? { primaryRoot?.appendingPathComponent("RestoredLibraries") }
    private func listRestoredLibraries() throws {
        guard let restoredDirectory else { return }
        try FileManager.default.createDirectory(at:restoredDirectory,withIntermediateDirectories:true)
        restoredLibraries = try FileManager.default.contentsOfDirectory(at:restoredDirectory,includingPropertiesForKeys:[.creationDateKey],
            options:[.skipsHiddenFiles]).compactMap { url in
            guard let id = UUID(uuidString:url.lastPathComponent),
                  FileManager.default.fileExists(atPath:url.appendingPathComponent("notes.sqlite").path) else { return nil }
            return RestoredLibrary(id:id,created:try url.resourceValues(forKeys:[.creationDateKey]).creationDate ?? .distantPast)
        }.sorted { $0.created > $1.created }
    }
    @Published private(set) var recentIDs = [UUID]()
    @Published var folderID: UUID?
    @Published var recovery: OriginalRecoverySession?
    private var verifiedContent: NotebookStore.ContentVersion?
    @Published var active: Notebook? {
        didSet {
            verifiedContent = nil
            if oldValue?.id != active?.id { stopObservingInk() }
        }
    }
    @Published private(set) var pageGeneration = 0
    @Published private(set) var canUndoEdit = false
    @Published private(set) var canRedoEdit = false
    @Published var index = 0
    @Published private(set) var mixedClipboard: InkClipboardReference?
    @Published private(set) var inkClipboard: InkClipboardReference?
    @Published var currentStrokeCount = 0
    private(set) var initialPosition: ReadingPosition?
    private(set) var initialSearch: (UUID,[PageBox])?
    struct SearchOrigin {
        let term:String
        let matchID:String
        let limits:[UUID:Int]
    }
    struct SearchSelection {
        let destination:LibrarySearchDestination
        let origin:SearchOrigin
    }
    private(set) var initialSearchOrigin:SearchOrigin?
    var pendingSearchReturn:SearchOrigin?

    struct ReadingOrigin {
        enum Action {
            case link, region, outline, bookmark

            var returnTitle:String {
                switch self {
                case .link: String(localized: "返回链接前的位置")
                case .region: String(localized: "返回框选前的位置")
                case .outline: String(localized: "返回目录跳转前的位置")
                case .bookmark: String(localized: "返回书签跳转前的位置")
                }
            }
        }
        let document:UUID
        let anchor:ReadingPosition
        let action:Action
    }
    @Published private(set) var readingOrigins:[ReadingOrigin] = []
    func recordOrigin(_ origin:ReadingOrigin,after previous:[ReadingOrigin]) {
        readingOrigins = previous + [origin]
    }
    func endRegionNavigation() { readingOrigins.removeAll { $0.action == .region } }
    func returnToReadingOrigin() async {
        guard !working, let origin = readingOrigins.last else { return }
        let rest = Array(readingOrigins.dropLast())
        if origin.document == active?.id {
            guard let readerViewport,active?.pages.contains(where:{ $0.id == origin.anchor.pageID }) == true else {
                readingOrigins = rest; message = String(localized: "原来的阅读页已不存在"); return
            }
            readerViewport.navigate(to:origin.anchor)
        } else {
            await openEntry(origin.document,initialAnchor:origin.anchor)
            guard active?.id == origin.document else { return }
            if active?.pages.contains(where:{ $0.id == origin.anchor.pageID }) != true { message = String(localized: "原来的阅读页已不存在") }
        }
        readingOrigins = rest
    }
    weak var readerViewport: PageViewport?
    private(set) var savingEraser = false
    private var editingPages = false
    private var unavailablePosition: UUID?
    private var waitingPositions = [UUID: ReadingPosition]()
    private var positionDelay: Task<Void, Never>?
    private var positionWrite: Task<Bool, Never>?
    @Published var message: String?
    private var refreshAfterClose = false
    @Published var working = false {
        didSet {
            if !working {
                scheduleFileRequests()
                refreshDirectoryIfIdle()
            }
        }
    }
    private func refreshDirectoryIfIdle() {
        guard refreshAfterClose, !working, !openingFile else { return }
        refreshAfterClose = false
        Task { await refreshFileLibrary() }
    }
    private final class FileSelection {
        let url: URL
        let scoped: Bool
        init(_ url: URL) {
            self.url = url
            scoped = url.startAccessingSecurityScopedResource()
        }
        deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
    }
    private enum FileIntent { case open, importCopy }
    private struct FileRequest {
        let files:[FileSelection]
        let intent:FileIntent
        let destination:FileSelection?
    }
    private var fileRequests = [FileRequest]()
    private var acceptsFileRequests = false
    @Published private(set) var openingFile = false
    func readyForFileRequests() {
        readyForBrowsing = true
        acceptsFileRequests = true
        scheduleFileRequests()
    }
    func openFiles(_ urls:[URL]) { enqueueFiles(urls,intent:.open) }

    func receiveImportedFiles(_ urls:[URL],destination:URL?) {
        enqueueFiles(urls,intent:.importCopy,destination:destination)
    }

    private func enqueueFiles(_ urls:[URL],intent:FileIntent,destination:URL? = nil) {
        let files = urls.filter(\.isFileURL).map(FileSelection.init)
        guard !files.isEmpty else { return }
        fileRequests.append(FileRequest(files:files,intent:intent,destination:destination.map(FileSelection.init)))
        scheduleFileRequests()
    }
    private func scheduleFileRequests() {
        guard acceptsFileRequests, !openingFile, !working, !fileRequests.isEmpty else { return }
        // A backup must remain openable even if the primary SQLite store
        // cannot start. Ordinary imports still require a loaded store below.
        let request = fileRequests.removeFirst()
        let files = request.files
        openingFile = true
        let task = Task {
            defer { fileImportTask = nil; openingFile = false; working = false }
            // Retain both picker grants through password prompts and publication.
            defer { withExtendedLifetime(request) {} }
            guard await readerViewport?.finishInlineText() != false else { return }
            working = true
            if files.count > 1 && files.contains(where:{ NotebookFileKind.resolve($0.url.pathExtension) == .backup }) {
                message = String(localized: "请单独选择要恢复的资料库备份")
                return
            }
            if active != nil {
                readerViewport?.finishInput()
                readerViewport?.checkpoint()
                await flush()
                guard queue.isEmpty, await savePositions() else { return }
            }
            var failures = [String]()
            for file in files {
                if Task.isCancelled { break }
                do { try await handleSelection(file.url,into:folderID,intent:request.intent,
                                               requestedDestination:request.destination?.url,openAfter:files.count == 1) }
                catch is CancellationError { continue }
                catch { failures.append(file.url.lastPathComponent+" · "+error.localizedDescription) }
            }
            if !failures.isEmpty { message = failures.joined(separator:"\n") }
        }
        fileImportTask = task
    }
    @Published private(set) var archiveProgress:Progress?
    @Published private(set) var importProgress:DocumentImportProgress?
    @Published private(set) var importNotice:String?
    private var inboxImportTask:Task<DocumentImportReport,Never>?
    private var importingDocuments:Bool { inboxImportTask != nil }
    private var fileImportTask:Task<Void,Never>?
    private var failedAutoImports = [String:Date]()
    private var importNoticeToken = UUID()
    private var importProgressToken = UUID()
    private var autoImportPausedUntil:Date?
    @Published var unsaved = 0
    @Published private(set) var inkSaveFailed = false
    @Published private(set) var pendingFiles = Set<UUID>()
    @Published private(set) var syncBlocked = Set<UUID>()
    @Published var share: ShareItem?
    private(set) var passageReader: SourceTextReader?
    private(set) var store: NotebookStore? {
        didSet {
            // Both library switching and backup restoration replace the store.
            // A canceled import can still return a partially committed report.
            guard let oldValue, oldValue !== store else { return }
            stopObservingInk()
            publishRetry?.cancel()
            publishRetry = nil
            pendingFiles.removeAll()
            syncBlocked.removeAll()
            resetPasswordSession()
            inboxImportTask?.cancel()
            inboxImportTask = nil
            endImportProgress(importProgressToken)
            dismissImportNotice()
            failedAutoImports.removeAll()
            autoImportPausedUntil = nil
        }
    }
    let audioCapture = AudioCapture()
    let audioPlayback = AudioPlayback()
    private var queue = [(page:NotePage, stroke:Stroke, document:UUID, stamp:AudioStamp?)]()
    private var writeTask: Task<Void, Never>?
    struct ShareItem: Identifiable {
        let id = UUID()
        let url: URL
        var additionalURLs: [URL] = []
        var temporaryDirectory: URL? = nil
        var urls: [URL] { [url] + additionalURLs }

        static func screenshot(_ bytes:Data) throws -> Self {
            let fm = FileManager.default
            let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
            try fm.createDirectory(at:directory,withIntermediateDirectories:false)
            do {
                let file = directory.appendingPathComponent("NoteGoose.png")
                try bytes.write(to:file,options:.atomic)
                return Self(url:file,temporaryDirectory:directory)
            } catch {
                try? fm.removeItem(at:directory)
                throw error
            }
        }
    }

    var pinnedPageRail: Bool {
        get { windowSession.map { preferences.bool(forKey:"workspace.pageRail."+$0) } ?? false }
        set {
            guard let windowSession else { return }
            preferences.set(newValue,forKey:"workspace.pageRail."+windowSession)
        }
    }

    var layoutPreferencePrefix:String { "workspace.layout."+(windowSession ?? "primary")+"." }

    func hasConsumedWindowRequest(_ id:UUID) -> Bool {
        guard let windowSession else { return false }
        return preferences.string(forKey:"workspace.request."+windowSession) == id.uuidString
    }

    func recordConsumedWindowRequest(_ id:UUID) {
        guard let windowSession else { return }
        preferences.set(id.uuidString,forKey:"workspace.request."+windowSession)
    }

    func start(session: String,primary:Bool) async {
        guard store == nil else { return }
        let firstScene = primary && !Self.startedScene
        if primary { Self.startedScene = true }
        do {
            let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
            let root = base.appendingPathComponent("NoteGoose", isDirectory: true)
            physicalSession = session
            primaryWindow = primary
            windowSession = preferences.string(forKey:"workspace.owner."+session) ?? session
            primaryRoot = root
            try listRestoredLibraries()
            func libraryID(_ owner:String) -> UUID? {
                preferences.string(forKey:"activeLibrary."+owner).flatMap(UUID.init(uuidString:))
            }
            let owner = windowSession ?? session
            var selected = libraryID(owner)
            let previous = preferences.string(forKey:"workspace.lastPrimary")
            let registered = Set(UIApplication.shared.openSessions.map(\.persistentIdentifier))
            var aliases = [String:String]()
            for id in registered.union(previous.map { [$0] } ?? []) {
                aliases[id] = preferences.string(forKey:"workspace.owner."+id)
            }
            if let prior = WorkspaceRestoration.previousOwner(for:session,currentOwner:owner,firstPrimary:firstScene,
                                                             previous:previous,owners:aliases,registered:registered) {
                let candidate = restoredLibraries.first { $0.id == selected }
                let currentRoot = candidate.map { root.appendingPathComponent("RestoredLibraries").appendingPathComponent($0.id.uuidString) } ?? root
                let current = try await Task.detached { try NotebookStore(root:currentRoot) }.value
                let priorLibrary = libraryID(prior)
                if try await current.storedWorkspace(owner) == nil,
                   priorLibrary == nil || restoredLibraries.contains(where:{ $0.id == priorLibrary }) {
                    selected = priorLibrary
                    windowSession = prior
                    preferences.set(prior,forKey:"workspace.owner."+session)
                }
            }
            let available = restoredLibraries.first { $0.id == selected }
            try await loadLibrary(available?.id)
            if selected != nil && available == nil { message = String(localized: "上次使用的恢复库已移除，已打开原资料库") }
        } catch { message = error.localizedDescription }
    }

    private func loadLibrary(_ id:UUID?) async throws {
        guard let primaryRoot, let session = windowSession else { throw NoteError.invalid(String(localized: "资料库尚未就绪")) }
        let root = id.map { primaryRoot.appendingPathComponent("RestoredLibraries").appendingPathComponent($0.uuidString) } ?? primaryRoot
        if id != nil && !FileManager.default.fileExists(atPath:root.appendingPathComponent("notes.sqlite").path) {
            throw NoteError.invalid(String(localized: "找不到所选资料库"))
        }
        let next = try await Task.detached { try NotebookStore(root:root) }.value
        let files = LocalDocuments.home(for:root)
        let preparation = Self.preparingFiles[root] ?? Task { try await next.prepareFileLibrary(in:files) }
        Self.preparingFiles[root] = preparation
        var contents = LibraryCatalog()
        do {
            try await preparation.value
            // The native browser already owns the scene. Publish its working
            // folder without presenting an editor before a document is ready.
            filesDirectory = files
            store = next
            selectedLibraryID = id
            catalog = LibraryCatalog()
            tabs = WorkspaceTabs()
            recentIDs = []
            folderID = nil
            // Reconcile file renames, moves and removals before restoring tabs.
            contents = try await scanHome(files,store:next)
        }
        catch { filesDirectory = nil; readyForBrowsing = false; message = String(localized: "文稿迁移未完成，原资料库已保留。\n")+error.localizedDescription }
        Self.preparingFiles[root] = nil
        let ink = try await next.inkClipboard(), objects = try await next.objectClipboard()
        var visits = [UUID](), workspace = WorkspaceTabs()
        do { visits = try await next.recentDocuments(); workspace = try await next.workspace(session) }
        catch { message = String(localized: "阅读状态加载失败。\n")+error.localizedDescription }
        workspace.reconcile(with:Set(contents.entries.filter { !$0.trashed }.map(\.id)))
        incomingVersions = []
        store = next
        Task.detached(priority:.utility) { next.purgeImportedOriginals() }
        passageReader = SourceTextReader(asset:{ next.asset($0) })
        catalog = contents; tabs = workspace; recentIDs = visits
        inkClipboard = ink; mixedClipboard = objects
        folderID = nil
        initialPosition = nil; unavailablePosition = nil
        selectedLibraryID = id
        folderBackup = nil
        Task { await updateFolderBackup(.automatic) }
        preferences.set(id?.uuidString,forKey:"activeLibrary."+session)
    }

    func switchLibrary(_ id:UUID?) async {
        guard selectedLibraryID != id, active == nil, !working, queue.isEmpty else { return }
        working = true
        defer { working = false }
        guard await savePositions() else { return }
        do { try await loadLibrary(id) } catch { message = error.localizedDescription }
    }

    // One damaged notebook must not disable the whole Files home. Keep the
    // password challenge retryable, and show the name of the unreadable item.
    private func scanHome(_ folder:URL,store:NotebookStore) async throws -> LibraryCatalog {
        try await withPDFPasswords {
            try await store.reconciledFileCatalog(in:folder,includingExternal:true,onUnreadable:{ [weak self] url,error in
                if error is PDFPasswordRequest { throw error }
                await self?.reportUnreadableFile(url,error:error)
            }) { try PDFSource.pages($0) }
        }
    }

    private func reportUnreadableFile(_ url:URL,error:Error) {
        if message == nil { message = url.lastPathComponent+" · "+error.localizedDescription }
    }

    func indexLocalFiles() async {
        guard let store, let filesDirectory, !working else { return }
        working = true; defer { working = false }
        do {
            catalog = try await scanHome(filesDirectory,store:store)
            tabs.reconcile(with:Set(catalog.entries.map(\.id)))
            await persistTabs()
        } catch { message = error.localizedDescription }
    }


    /// Re-read the real folder after Files or another window changed it. The
    /// browser itself is the file UI; this only refreshes search/tabs/recent.
    func refreshFileLibrary() async {
        guard acceptsFileRequests, let store,let filesDirectory,!working,active == nil else { return }
        working = true; defer { working = false }
        do {
            let next = try await scanHome(filesDirectory,store:store)
            if next.folders != catalog.folders || next.entries != catalog.entries { catalog = next }
            var reconciled = tabs
            reconciled.reconcile(with:Set(next.entries.map(\.id)))
            if reconciled != tabs { tabs = reconciled }
            let visits = try await store.recentDocuments()
            if recentIDs != visits { recentIDs = visits }
            await persistTabs(ifChanged:true)
        } catch { message = error.localizedDescription }
    }

    /// Finder / USB files are copied into the app's Documents directory while
    /// the app is open. A stable two-pass scan avoids reading a half-written
    /// file. Only loose files are candidates, including PDFs, images and
    /// ZIP archives.
    func watchDocumentInbox() async {
        if active != nil, externalObservation == nil { observeExternalInk() }
        while !Task.isCancelled {
            await importFromDocumentInbox()
            do { try await Task.sleep(for:.seconds(3)) } catch { return }
        }
    }

    weak var presentingScene: UIWindowScene?
    private var canPresentInbox: Bool { presentingScene?.activationState == .foregroundActive }

    func suspendInbox() {
        stopObservingInk()
        inboxImportTask?.cancel()
    }

    func disconnectWindow() {
        stopObservingInk()
        cancelDocumentImport()
        resetPasswordSession()
        presentingScene = nil
    }

    func cancelDocumentImport() {
        inboxImportTask?.cancel()
        fileImportTask?.cancel()
    }

    private func importFromDocumentInbox() async {
        guard acceptsFileRequests, canPresentInbox else { return }
        guard let store, let filesDirectory, !importingDocuments, !working,
              archiveProgress == nil, passwordRequest == nil else { return }
        if let autoImportPausedUntil, autoImportPausedUntil > Date() { return }
        let library = filesDirectory
        let first = await Task.detached { LibraryModel.scanInbox(library:library) }.value
        guard !first.isEmpty else { return }
        do { try await Task.sleep(for:.milliseconds(1200)) } catch { return }
        let second = await Task.detached { LibraryModel.scanInbox(library:library) }.value
        guard canPresentInbox, self.store === store, self.filesDirectory == library, !working, !importingDocuments,
              archiveProgress == nil, passwordRequest == nil, !Task.isCancelled else { return }
        var latest = [String:InboxCandidate]()
        for item in second { latest[item.key] = item }
        let stable = first.filter { latest[$0.key]?.fingerprint == $0.fingerprint && !recentImportFailure($0) }
        guard !stable.isEmpty else { return }

        let token = beginImportProgress(DocumentImportProgress(phase:.preparing,completed:0,total:stable.count,current:String(localized: "准备导入")))
        let requests = stable.map { DocumentImportRequest(url:$0.url,destination:$0.destination,policy:.quarantine,deduplicate:true) }
        let task = Task { [weak self] in
            await store.importDocuments(requests,inspectPDF:{ try PDFSource.pages($0) },
                allowsPDFVersion:{ try PDFProtection.permissions($0).copy },
                recover:{ [weak self] error in
                    guard let self else { throw CancellationError() }
                    return try await self.resolvePDFChallenge(error,automatic:true)
                },
                progress:{ [weak self] update in
                    Task { @MainActor [weak self] in self?.applyImportProgress(update,token:token) }
                })
        }
        inboxImportTask = task
        defer {
            if inboxImportTask == task { inboxImportTask = nil }
            endImportProgress(token)
        }
        func isCurrent() -> Bool {
            self.store === store && self.filesDirectory == library && inboxImportTask == task
        }
        let report = await task.value
        guard isCurrent() else { return }
        if report.didChangeLibrary {
            let contents = try? await store.fileCatalog(in:filesDirectory,includingExternal:true)
            guard isCurrent() else { return }
            let visits = try? await store.recentDocuments()
            guard isCurrent() else { return }
            if let contents {
                catalog = contents
                tabs.reconcile(with:Set(contents.entries.filter { !$0.trashed }.map(\.id)))
            }
            if let visits { recentIDs = visits }
        }
        if report.canceled {
            autoImportPausedUntil = Date().addingTimeInterval(60)
            showImportNotice(String(localized: "已取消导入"))
        } else if !report.failures.isEmpty {
            for item in stable { failedAutoImports[item.key+"|"+item.fingerprint] = Date().addingTimeInterval(10*60) }
            let first = report.failures[0]
            showImportNotice(String(localized: "导入未全部完成：")+first.name+" · "+first.message)
        } else if let warning = report.sourceWarnings.first {
            for item in stable { failedAutoImports[item.key+"|"+item.fingerprint] = Date().addingTimeInterval(24*60*60) }
            showImportNotice(report.summary+" · "+warning)
        } else if report.imported.isEmpty && !report.skipped.isEmpty {
            for item in stable { failedAutoImports[item.key+"|"+item.fingerprint] = Date().addingTimeInterval(24*60*60) }
            showImportNotice(report.summary)
        } else if !report.imported.isEmpty {
            showImportNotice(report.summary+String(localized: "；原件已移到 Files 的 ImportedOriginals"))
        }
        pruneImportFailures()
    }

    private func recentImportFailure(_ item:InboxCandidate) -> Bool {
        guard let expiry = failedAutoImports[item.key+"|"+item.fingerprint] else { return false }
        return expiry > Date()
    }

    private func pruneImportFailures() {
        failedAutoImports = failedAutoImports.filter { $0.value > Date() }
    }

    private func beginImportProgress(_ initial:DocumentImportProgress) -> UUID {
        let token = UUID(); importProgressToken = token; importProgress = initial
        return token
    }
    private func applyImportProgress(_ update:DocumentImportProgress,token:UUID) {
        guard importProgressToken == token else { return }
        importProgress = update
    }
    private func endImportProgress(_ token:UUID) {
        guard importProgressToken == token else { return }
        importProgressToken = UUID(); importProgress = nil
    }

    func dismissImportNotice() { importNotice = nil }

    private func showImportNotice(_ text:String) {
        importNotice = text
        let token = UUID(); importNoticeToken = token
        Task { @MainActor [weak self] in
            try? await Task.sleep(for:.seconds(6))
            guard let self,self.importNoticeToken == token else { return }
            self.importNotice = nil
        }
    }

    struct InboxCandidate:Sendable {
        let url:URL
        let destination:URL
        let key:String
        let fingerprint:String
    }

    nonisolated private static func scanInbox(library:URL) -> [InboxCandidate] {
        guard let files = try? LocalDocuments.importSources(in:library) else { return [] }
        return files.compactMap { file in
            guard let values = try? file.resourceValues(forKeys:[.fileSizeKey,.contentModificationDateKey]),
                  let size = values.fileSize, let date = values.contentModificationDate else { return nil }
            return InboxCandidate(url:file,destination:file.deletingLastPathComponent(),
                                  key:file.standardizedFileURL.path,fingerprint:"\(size):\(date.timeIntervalSince1970)")
        }
    }

    enum FolderBackupAction:Sendable {
        case automatic, choose(URL), writeNow, disable
    }
    @Published private(set) var folderBackup:FolderBackupStatus?
    @Published private var backupRoots = Set<URL>()
    var writingFolderBackup:Bool { store.map { backupRoots.contains($0.root) } ?? false }

    func updateFolderBackup(_ action:FolderBackupAction) async {
        guard let store,backupRoots.insert(store.root).inserted else { return }
        defer { backupRoots.remove(store.root) }
        let manager = FolderBackup(store:store)
        do {
            let result = try await Task.detached(priority:.utility) {
                switch action {
                case .choose(let folder):
                    try manager.configure(folder)
                    try await manager.runIfDue()
                case .automatic: try await manager.runIfDue()
                case .writeNow: try await manager.runIfDue(force:true)
                case .disable: try manager.disable()
                }
                return try manager.status()
            }.value
            if self.store?.root == store.root, folderBackup != result { folderBackup = result }
        } catch {
            guard self.store?.root == store.root else { return }
            folderBackup = try? manager.status()
            switch action {
            case .automatic where folderBackup?.failure != nil: break
            default: message = String(localized: "资料库备份未完成。")+error.localizedDescription
            }
        }
    }

    /// Export a complete independent archive. The system browser owns file
    /// management, so callers present this URL with the system share sheet
    /// instead of navigating a second library UI.
    func createLibraryBackup() async -> ShareItem? {
        guard let store, !working, active == nil else { return nil }
        working = true
        defer { working = false }
        guard queue.isEmpty, await savePositions() else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
            let output = dir.appendingPathComponent(String(localized: "NoteGoose 资料库") + NotebookFileKind.backup.suffix)
            let progress = Progress(totalUnitCount:-1)
            progress.localizedDescription = String(localized: "正在备份资料库")
            archiveProgress = progress
            defer { archiveProgress = nil }
            try await store.exportLibraryBackup(to:output,progress:progress)
            return ShareItem(url:output,temporaryDirectory:dir)
        } catch {
            try? FileManager.default.removeItem(at:dir)
            if !(error is CancellationError) { message = error.localizedDescription }
            return nil
        }
    }

    func copyInk(page: UUID, ids: [UUID]) async {
        guard let store, let note = active, !working, unsaved == 0, permissions.copy else { return }
        working = true
        defer { working = false }
        do { inkClipboard = try await store.copyInk(document:note.id,page:page,ids:ids); mixedClipboard = inkClipboard }
        catch { message = error.localizedDescription }
    }

    func copyObjects(page: UUID, refs: [LayerRef]) async -> Bool {
        guard let active, let store, !working, unsaved == 0, permissions.copy else { return false }
        working = true
        defer { working = false }
        do {
            mixedClipboard = try await store.copyObjects(document:active.id,page:page,refs:refs)
            inkClipboard = try await store.inkClipboard()
            return true
        } catch { message = error.localizedDescription; return false }
    }

    @Published private(set) var permissions = PDFPermissions.unrestricted
    @Published private(set) var passwordRequest: PDFPasswordRequest?
    private var passwordReply: CheckedContinuation<Bool,Never>?

    private(set) var passwordSession = PDFPasswordSession()

    private func resetPasswordSession() {
        passwordSession.close()
        passwordSession = PDFPasswordSession()
        finishPassword(accepted:false)
    }

    func finishPassword(accepted: Bool, id: UUID? = nil) {
        if let id, passwordRequest?.id != id { return }
        let reply = passwordReply
        passwordReply = nil
        passwordRequest = nil
        reply?.resume(returning:accepted)
    }

    private func resolvePDFChallenge(_ error: Error, automatic: Bool) async throws -> Bool {
        guard let request = error as? PDFPasswordRequest else { return false }
        try Task.checkCancellation()
        if automatic && !canPresentInbox { throw CancellationError() }
        guard passwordReply == nil else { throw NoteError.invalid(String(localized: "请先完成当前原件的密码验证")) }
        let accepted = await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                passwordReply = reply
                passwordRequest = request
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.finishPassword(accepted:false,id:request.id) }
        }
        guard accepted else { throw CancellationError() }
        return true
    }

    func withPDFPasswords<T>(_ perform: () async throws -> T) async throws -> T {
        while true {
            try Task.checkCancellation()
            do { return try await perform() }
            catch { guard try await resolvePDFChallenge(error,automatic:false) else { throw error } }
        }
    }

    private func sourcePermissions(_ note: Notebook,store: NotebookStore) async throws -> PDFPermissions {
        let session = passwordSession
        return try await withPDFPasswords {
            try await Task.detached {
                var rights = PDFPermissions.unrestricted
                for hash in Set(note.pages.compactMap(note.hash(for:))) {
                    rights = try rights.combined(with:PDFProtection.permissions(store.asset(hash),session:session))
                }
                return rights
            }.value
        }
    }

    @discardableResult func add(_ url: URL?) async -> Bool {
        guard await readerViewport?.finishInlineText() != false, !working else { return false }
        working = true; defer { working = false }
        message = nil
        do {
            try await handleSelection(url,into:folderID,intent:.open,openAfter:true)
            return true
        } catch is CancellationError { return false }
        catch { message = error.localizedDescription; return false }
    }

    private func handleSelection(_ url:URL?,into folder:UUID?,intent:FileIntent,requestedDestination:URL? = nil,openAfter:Bool) async throws {
        if let url, NotebookFileKind.resolve(url.pathExtension) == .backup {
            guard let restoredDirectory, queue.isEmpty, await savePositions() else {
                throw NoteError.invalid(String(localized: "请返回资料库后恢复备份"))
            }
            let id = UUID()
            let progress = Progress(totalUnitCount:-1)
            progress.localizedDescription = String(localized: "正在恢复资料库")
            archiveProgress = progress
            defer { archiveProgress = nil }
            try await NotebookStore.restoreLibraryBackup(url,to:restoredDirectory.appendingPathComponent(id.uuidString),progress:progress)
            try listRestoredLibraries()
            if active != nil {
                await leaveWorkspace()
                guard active == nil else { throw CancellationError() }
            }
            try await loadLibrary(id)
            return
        }
        guard let store, let filesDirectory else { throw NoteError.invalid(String(localized: "资料库尚未打开")) }
        if let url {
            let ext = url.pathExtension.lowercased()
            let workingPackage = NotebookFileKind.resolve(ext) == .working
            // A provider may not have materialized a package yet. Let the
            // coordinated read decide, never fall through to copy on error.
            if workingPackage, intent == .open {
                let doc = try await readDocument(url,store:store)
                if openAfter { await open(doc) }
                return
            }
            let local = LocalDocuments.contains(url,in:filesDirectory)
            let localFolder = local && !workingPackage && (try? url.resourceValues(forKeys:[.isDirectoryKey]).isDirectory) == true
            if localFolder, requestedDestination == nil {
                catalog = try await scanHome(filesDirectory,store:store)
                return
            }
            let destination = requestedDestination ?? (local ? url.deletingLastPathComponent() : filesDirectory)
            let external = try Self.isExternal(destination,home:filesDirectory)
            if ext == "json" {
                if external { try NotebookStore.validateImportDestination(destination) }
                let (mapping, strokes) = try await Task.detached { try HandwritingFile.load(url) }.value
                let doc = try await store.importRecording(title: url.deletingPathExtension().lastPathComponent,
                                                          pageMapping: mapping, strokes: strokes, folder: folder)
                _ = try await store.createWorkingFile(doc.id,in:destination,external:external)
                catalog = try await store.fileCatalog(in:filesDirectory,includingExternal:true)
                if openAfter { await open(doc) }
                return
            }
            let policy:DocumentImportRequest.SourcePolicy = local && !workingPackage && !localFolder ? .quarantine : .keep
            let token = beginImportProgress(DocumentImportProgress(phase:.preparing,completed:0,total:1,current:url.lastPathComponent))
            let report = await store.importDocuments(
                [DocumentImportRequest(url:url,destination:destination,policy:policy,externalDestination:external)],
                inspectPDF:{ try PDFSource.pages($0) },
                allowsPDFVersion:{ try PDFProtection.permissions($0).copy },
                recover:{ [weak self] error in
                    guard let self else { throw CancellationError() }
                    return try await self.resolvePDFChallenge(error,automatic:false)
                },
                progress:{ [weak self] update in Task { @MainActor [weak self] in self?.applyImportProgress(update,token:token) } })
            endImportProgress(token)
            for item in report.imported {
                if let version = item.version, let original = item.originalID {
                    incomingVersions.append(IncomingVersion(id:version,original:original,
                        label:item.title,title:item.title))
                }
            }
            if report.didChangeLibrary {
                catalog = try await store.fileCatalog(in:filesDirectory,includingExternal:true)
                tabs.reconcile(with:Set(catalog.entries.filter { !$0.trashed }.map(\.id)))
            }
            if report.canceled { throw CancellationError() }
            if !report.failures.isEmpty {
                throw NoteError.invalid(report.failures.map { $0.name+" · "+$0.message }.joined(separator:"\n"))
            }
            if let warning = report.sourceWarnings.first { showImportNotice(warning) }
            if report.imported.isEmpty {
                throw NoteError.invalid(report.skipped.first ?? String(localized: "没有可导入的内容"))
            }
            if openAfter, report.imported.count == 1, let first = report.imported.first,
               let doc = try? await store.notebook(first.id) { await open(doc) }
            return
        }
        let doc = try await store.createBlank(title: String(localized: "笔记 \(catalog.entries.count + 1)"), folder: folder, paper:ReaderPreferences.defaultPaper)
        _ = try await store.createWorkingFile(doc.id,in:filesDirectory)
        catalog = try await store.fileCatalog(in:filesDirectory,includingExternal:true)
        if openAfter { await open(doc) }
    }

    private static func isExternal(_ url:URL,home:URL) throws -> Bool {
        if LocalDocuments.contains(url,in:home) { return false }
        // Keep other restored libraries and the original-recovery area isolated.
        guard LocalDocuments.isOutsideDocuments(url) else {
            throw NoteError.invalid(String(localized:"请选择当前资料库或外部位置的文件或文件夹"))
        }
        return true
    }

    private func readDocument(_ url:URL,store:NotebookStore) async throws -> Notebook {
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

    private func reopen(_ id:UUID,store:NotebookStore) async throws -> Notebook {
        guard let url = try await store.workingFile(for:id) else {
            throw NoteError.invalid(String(localized:"笔记本当前不可用"))
        }
        return try await readDocument(url,store:store)
    }

    func readingAnchor(for id:UUID) async throws -> ReadingPosition? {
        if let active,active.id == id,let live = readerViewport?.position,
           active.pages.contains(where:{ $0.id == live.pageID }) { return live }
        return try await store?.readingPosition(for:id,session:windowSession)
    }

    func resumePreview(_ id:UUID) async throws -> (Notebook,Int)? {
        guard let store else { return nil }
        let book:Notebook
        if let active,active.id == id { book = active }
        else { book = try await store.notebook(id) }
        guard !book.pages.isEmpty else { return nil }
        let saved = try await readingAnchor(for:id)
        let index = saved.flatMap { anchor in book.pages.firstIndex { $0.id == anchor.pageID } } ?? 0
        return (book,index)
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

    func compose(_ request:NotebookComposition,folder:UUID?) async -> Bool {
        guard await readerViewport?.finishInlineText() != false else { return false }
        guard let store,!working else { return false }
        working = true
        defer { working = false }
        readerViewport?.finishInput()
        await flush()
        guard queue.isEmpty else { return false }
        do {
            var sources:[Notebook] = []
            for id in request.sources {
                let book = try await store.notebook(id)
                let rights = try await sourcePermissions(book,store:store)
                guard rights.copy, rights.assemble else { throw NoteError.invalid(String(localized: "原件权限禁止复制或重新组合页面")) }
                sources.append(book)
            }
            let results = try await store.compose(request,expected:sources,folder:folder)
            if let filesDirectory {
                for note in results { _ = try await store.createWorkingFile(note.id,in:filesDirectory) }
            }
            catalog = try await store.fileCatalog(in:filesDirectory,includingExternal:true)
            if let first = results.first { await open(first) }
            return true
        } catch is CancellationError { return false }
        catch { message = error.localizedDescription; return false }
    }

    func open(_ doc: Notebook,at pageID:UUID? = nil, search:SearchSelection? = nil,initialAnchor:ReadingPosition? = nil) async {
        guard let store, !doc.pages.isEmpty, await savePositions() else { return }
        do {
            guard try await checkOriginals(doc) else { return }
            let rights = try await sourcePermissions(doc,store:store)
            guard try await store.workingFile(for:doc.id) != nil else { throw NoteError.invalid(String(localized:"笔记本当前不可用")) }
            if let current = active, current.id != doc.id {
                guard await readerViewport?.finishInlineText() != false,
                      await finishCurrentInput() else { return }
            }
            let unpublished = try await store.hasUnpublishedEdits(doc.id)
            let blocked = try await store.syncBlockedReason(for:doc.id)
            guard self.store === store else { return }
            updateSyncStatus(doc.id,blocked:blocked,unpublished:unpublished,onOpen:true)
            permissions = rights
        } catch is CancellationError { return } catch { message = error.localizedDescription; return }
        unavailablePosition = nil
        do { initialPosition = try await store.readingPosition(for: doc,session:windowSession) }
        catch {
            initialPosition = nil; unavailablePosition = doc.id
            message = String(localized: "无法读取本机阅读位置，本次从首页打开。\n\(error.localizedDescription)")
        }
        if let anchor = initialPosition, !doc.pages.contains(where: { $0.id == anchor.pageID }) { initialPosition = nil }
        do {
            canUndoEdit = try await store.canUndo(doc.id)
            canRedoEdit = try await store.canRedo(doc.id)
            mixedClipboard = try await store.objectClipboard()
            inkClipboard = try await store.inkClipboard()
        }
        catch { canUndoEdit = false; canRedoEdit = false; message = error.localizedDescription }
        if unavailablePosition == nil {
            do {
                try await store.recordVisit(to:doc.id)
                recentIDs = try await store.recentDocuments()
            } catch { message = String(localized: "最近访问保存失败。\n")+error.localizedDescription }
        }
        if let initialAnchor,initialAnchor.isValid,doc.pages.contains(where:{ $0.id == initialAnchor.pageID }) { initialPosition = initialAnchor }
        if let pageID, let page = doc.pages.first(where:{ $0.id == pageID }) {
            initialPosition = ReadingPosition(pageID:pageID,point:Point(page.mapping.width/2,0),alignment:Point(0.5,0),zoom:initialPosition?.zoom ?? 1)
        }
        initialSearch = nil
        initialSearchOrigin = search?.origin
        pendingSearchReturn = nil
        if let search = search?.destination {
            if let bookmark = search.bookmark { initialPosition = bookmark }
            else if let box = search.boxes.first {
                initialPosition = ReadingPosition(pageID:search.page,point:box.center,alignment:Point(0.5,0.5),zoom:initialPosition?.zoom ?? 1)
                initialSearch = (search.page,search.boxes)
            }
        }
        index = doc.pages.firstIndex(where: { $0.id == initialPosition?.pageID }) ?? 0
        currentStrokeCount = 0
        if active?.id != doc.id { readingOrigins.removeAll(); audioPlayback.stop(); audioCapture.finish() }
        active = doc
        observeExternalInk()
        tabs.open(doc.id)
        await persistTabs()
    }

    /// Start from the window that owns unsaved input so its normal page command flushes the pen first.
    func receivePageDrag(_ drag:PageCardDrag,before anchor:UUID) -> Bool {
        guard !working,permissions.editable,let store,store.root == drag.library,
              let destination = active,destination.id != drag.document,destination.pages.contains(where:{ $0.id == anchor }),
              let source = Self.dragWindows.object(forKey:drag.window as NSUUID),source.store?.root == drag.library,
              source.active?.id == drag.document,source.permissions.editable,!source.working else { return false }
        working = true
        Task {
            defer { working = false }
            readerViewport?.finishInput()
            await flush()
            guard queue.isEmpty,await savePositions(),active?.id == destination.id,
                  source.active?.id == drag.document else {
                message = String(localized: "笔记当前无法移动页面，请在保存完成后重试。")
                return
            }
            if await source.editPages(.transferPages([drag.page],to:destination.id,before:anchor)) {
                // refreshPeerEdits will present the received sheet as soon as its new layout exists.
                incomingPage = (destination.id,drag.page)
            } else if source.message == nil { message = String(localized: "页面未移动，请检查两侧笔记的状态。") }
        }
        return true
    }

    private var incomingPage:(book:UUID,page:UUID)?

    private func publishWindowEdit(document:UUID,page:UUID,geometry:Bool) {
        guard let store else { return }
        Self.windowEdits.send(WindowEdit(source:ObjectIdentifier(self),library:store.root,document:document,page:page,geometry:geometry))
    }

    private func notifyIncomingInk(_ pages:Set<UUID>,document:UUID,in store:NotebookStore) {
        for page in pages {
            let event = WindowEdit(source:ObjectIdentifier(self),library:store.root,document:document,page:page,geometry:false)
            // Our own window filters out events it sent. Use the same idle
            // refresh path here so a Pencil gesture is never interrupted.
            if self.store === store, active?.id == document { enqueueRefresh(event) }
            Self.windowEdits.send(event)
        }
    }

    private func notifyIncomingStructure(document:UUID,in store:NotebookStore) {
        let event = WindowEdit(source:ObjectIdentifier(self),library:store.root,document:document,page:nil,geometry:true)
        if self.store === store, active?.id == document { enqueueRefresh(event) }
        Self.windowEdits.send(event)
    }

    private var cloudPoll:Task<Void,Never>?

    private func stopObservingInk() {
        externalToken = UUID()
        cloudPoll?.cancel(); cloudPoll = nil
        externalSetup?.cancel(); externalSetup = nil
        externalDelay?.cancel(); externalDelay = nil
        externalReadPending = false
        externalObservation = nil
    }

    private func observeExternalInk() {
        stopObservingInk()
        guard let id = active?.id, let store, presentingScene?.activationState == .foregroundActive else { return }
        let token = externalToken
        externalSetup = Task { [weak self] in
            guard let url = try? await store.externalWorkingFile(for:id),
                  let self, self.externalToken == token, self.store === store, self.active?.id == id,
                  self.presentingScene?.activationState == .foregroundActive else { return }
            let selection = FileSelection(url)
            let presenter = ExternalInkPresenter(url:url) { [weak self] moved in
                guard let self, self.externalToken == token else { return }
                if moved { self.observeExternalInk() }
                else { self.requestExternalInk() }
            }
            NSFileCoordinator.addFilePresenter(presenter)
            self.externalObservation = AnyCancellable {
                NSFileCoordinator.removeFilePresenter(presenter)
                withExtendedLifetime(selection) {}
            }
            // Cover the interval between the initial read and registration.
            self.requestExternalInk()
            if url.pathComponents.contains("com~apple~CloudDocs") {
                // The initial notification may precede the referenced objects.
                // Check again even if the provider does not send a second event.
                self.cloudPoll = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for:.seconds(3)) } catch { return }
                        guard let self,self.externalToken == token else { return }
                        // A provider event or an explicit retry can still resolve a blocked file.
                        if self.syncBlocked.contains(id) { continue }
                        self.requestExternalInk()
                    }
                }
            }
        }
    }

    private func requestExternalInk() {
        guard externalDelay == nil, !externalReadPending else { return }
        externalDelay = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(180)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.externalDelay = nil
            guard self.presentingScene?.activationState == .foregroundActive else { return }
            self.externalReadPending = true
            self.schedulePeerRefresh()
        }
    }

    func reconcileForeground() {
        guard let store,let note = active else { return }
        observeExternalInk()
        enqueueRefresh(WindowEdit(source:ObjectIdentifier(self),library:store.root,document:note.id,page:nil,geometry:true))
    }

    private func receiveWindowEdit(_ event:WindowEdit) {
        guard event.source != ObjectIdentifier(self),event.library == store?.root,event.document == active?.id else { return }
        enqueueRefresh(event)
    }

    private func enqueueRefresh(_ event:WindowEdit) {
        // Keep only the strongest pending invalidation for each page.
        if let i = peerEvents.firstIndex(where:{ $0.page == event.page && $0.library == event.library && $0.document == event.document }) {
            if event.geometry { peerEvents[i] = event }
        } else { peerEvents.append(event) }
        schedulePeerRefresh()
    }

    private func schedulePeerRefresh() {
        guard peerRefresh == nil, externalReadPending || !peerEvents.isEmpty else { return }
        peerRefresh = Task { await refreshPeerEdits() }
    }

    private var canRefreshPeer: Bool {
        !working && queue.isEmpty && readerViewport?.hasActivePageInteraction != true
    }

    private func refreshPeerEdits() async {
        defer { peerRefresh = nil }
        while externalReadPending || !peerEvents.isEmpty {
            guard let store,let before = active else { peerEvents.removeAll(); return }
            peerEvents.removeAll { $0.library != store.root || $0.document != before.id }
            guard externalReadPending || !peerEvents.isEmpty else { return }
            guard canRefreshPeer else {
                if inkSaveFailed { return }
                try? await Task.sleep(for:.milliseconds(100))
                continue
            }
            if externalReadPending {
                externalReadPending = false
                // A provider can temporarily expose an incomplete package.
                // Only an explicit save can acknowledge pending local edits.
                guard presentingScene?.activationState == .foregroundActive else { continue }
                do {
                    let changed = try await store.refreshExternalInk(before.id)
                    guard self.store === store else { continue }
                    notifyIncomingInk(changed,document:before.id,in:store)
                    if let updated = try? await store.notebook(before.id), self.store === store, updated.pages != before.pages {
                        notifyIncomingStructure(document:before.id,in:store)
                    }
                    // An empty refresh can mean there are unpublished local edits.
                    // Only a cleared FileLink reason confirms that the block ended.
                    if syncBlocked.contains(before.id) {
                        let unpublished = try await store.hasUnpublishedEdits(before.id)
                        let blocked = try await store.syncBlockedReason(for:before.id)
                        guard self.store === store,active?.id == before.id else { continue }
                        updateSyncStatus(before.id,blocked:blocked,unpublished:unpublished)
                    }
                } catch let blocked as SyncBlockedError {
                    await recordSyncBlock(blocked,for:before.id,in:store)
                } catch {
                    // An incomplete transfer can be retried by the next provider event or poll.
                }
                continue
            }
            let events = peerEvents
            peerEvents.removeAll()
            do {
                // Only a pure resume may reuse a completed full check. Explicit
                // peer edits still carry page-specific work. Sample before the
                // reads so a commit racing them invalidates the next resume.
                let resume = events.count == 1 && events[0].page == nil && events[0].source == ObjectIdentifier(self)
                let version = resume ? (try? await store.contentVersion()) : nil
                if let version, verifiedContent == version, self.store === store, active == before { continue }
                let geometry = events.contains { $0.geometry }
                let updated = try await geometry ? store.notebook(before.id) : before
                let undo = try await store.canUndo(before.id), redo = try await store.canRedo(before.id)
                let unpublished = try await store.hasUnpublishedEdits(before.id)
                let blocked = try await store.syncBlockedReason(for:before.id)
                let sourcesChanged = geometry && Set(updated.pages.compactMap(updated.hash(for:))) != Set(before.pages.compactMap(before.hash(for:)))
                let rights = try await sourcesChanged ? sourcePermissions(updated,store:store) : permissions
                guard self.store === store,active?.id == before.id else { continue }
                guard canRefreshPeer, active == before else { peerEvents.append(contentsOf:events); continue }
                updateSyncStatus(before.id,blocked:blocked,unpublished:unpublished)
                if canUndoEdit != undo { canUndoEdit = undo }
                if canRedoEdit != redo { canRedoEdit = redo }
                if geometry && before.pages != updated.pages {
                    let previous = readerViewport?.position ?? initialPosition
                    let received = incomingPage.flatMap { $0.book == updated.id ? $0.page : nil }
                    incomingPage = nil
                    let preferred = received ?? previous?.pageID
                    let newIndex = updated.pages.firstIndex { $0.id == preferred } ?? min(index,updated.pages.count-1)
                    let page = updated.pages[newIndex]
                    let anchor = previous.flatMap { a in before.pages.first(where:{ $0.id == a.pageID && a.pageID == page.id }).map {
                        a.mapped(from:$0.mapping,to:page.mapping)
                    } } ?? ReadingPosition(pageID:page.id,point:Point(page.mapping.width/2,0),alignment:Point(0.5,0),zoom:previous?.zoom ?? 1)
                    permissions = rights
                    initialPosition = anchor; index = newIndex; currentStrokeCount = 0
                    pageGeneration += 1; active = updated
                    remember(anchor,document:updated.id,immediate:true)
                } else {
                    if geometry && updated != before { active = updated }
                    if events.contains(where:{ $0.page == nil }) { readerViewport?.reloadVisibleInk() }
                    else { for id in Set(events.compactMap(\.page)) { readerViewport?.reloadInk(on:id) } }
                }
                verifiedContent = version
            } catch {
                guard self.store === store, active?.id == before.id else { continue }
                message = String(localized: "读取另一窗口的编辑失败。")+error.localizedDescription
                if events.contains(where:{ $0.geometry }) {
                    await leaveWorkspace()
                }
            }
        }
    }

    func focus(_ index: Int, count: Int, document: UUID) {
        guard let active, active.id == document, active.pages.indices.contains(index), !working else { return }
        if self.index != index { self.index = index }
        if currentStrokeCount != count { currentStrokeCount = count }
    }

    func remember(_ anchor: ReadingPosition, document: UUID, immediate: Bool) {
        guard !editingPages, active?.id == document, unavailablePosition != document else { return }
        waitingPositions[document] = anchor
        if immediate { positionDelay?.cancel(); positionDelay = nil }
        guard positionDelay == nil else { return }
        positionDelay = Task {
            if !immediate { try? await Task.sleep(nanoseconds: 300_000_000) }
            guard !Task.isCancelled else { return }
            positionDelay = nil
            _ = await savePositions()
        }
    }

    @discardableResult
    func savePositions() async -> Bool {
        if let positionWrite { return await positionWrite.value }
        guard !waitingPositions.isEmpty, let store else { return true }
        let work = Task { () -> Bool in
            defer { positionWrite = nil }
            do {
                while let (id, anchor) = waitingPositions.first {
                    let page = active.flatMap { $0.id == id ? $0.pages.first { $0.id == anchor.pageID } : nil }
                    try await store.saveReadingPosition(anchor, for:id,session:windowSession,displayedPage:page)
                    if waitingPositions[id] == anchor { waitingPositions.removeValue(forKey: id) }
                }
                return true
            } catch { message = String(localized: "阅读位置保存失败：\(error.localizedDescription)"); return false }
        }
        positionWrite = work
        return await work.value
    }

    private var finishingInput = false

    private func finishCurrentInput() async -> Bool {
        guard !finishingInput else { return false }
        finishingInput = true
        defer { finishingInput = false }
        readerViewport?.finishInput()
        readerViewport?.checkpoint()
        await flush()
        guard queue.isEmpty,await savePositions() else { return false }
        if let id = active?.id, let store {
            await publishFile(id,in:store)
        }
        audioCapture.finish()
        audioPlayback.stop()
        return true
    }

    func closeReader(returningTo origin:SearchOrigin? = nil) async {
        guard await readerViewport?.finishInlineText() != false else { return }
        guard !working else { return }
        working = true
        defer { working = false }
        await leaveWorkspace(returningTo:origin)
    }

    func leaveWorkspace(returningTo origin:SearchOrigin? = nil) async {
        guard await finishCurrentInput() else { return }
        pendingSearchReturn = origin
        initialSearchOrigin = nil
        readingOrigins.removeAll()
        active = nil
        if !importingDocuments { resetPasswordSession() }
        tabs.library()
        await persistTabs()
        // Closing/importing may still own the model. Refresh on its idle
        // transition, without putting a timer on the return to Files.
        refreshAfterClose = true
        refreshDirectoryIfIdle()
    }

    private func persistTabs(ifChanged:Bool = false) async {
        guard let store, let windowSession else { return }
        do {
            // Compare against the saved session so a failed earlier write is retried.
            let saved = ifChanged ? (try? await store.storedWorkspace(windowSession)) : nil
            guard self.store === store, self.windowSession == windowSession else { return }
            if saved != tabs {
                try await store.saveWorkspace(tabs,session:windowSession)
            }
            if primaryWindow,let physicalSession {
                preferences.set(physicalSession,forKey:"workspace.lastPrimary")
            }
        }
        catch { message = String(localized: "无法保存窗口标签。\n")+error.localizedDescription }
    }

    func closeTab(_ id: UUID) async {
        guard await readerViewport?.finishInlineText() != false else { return }
        guard !working, let store else { return }
        working = true
        defer { working = false }
        var next = tabs
        next.close(id)
        if active?.id == id {
            await leaveWorkspace()
            guard active == nil else { return }
            tabs = next
            if let other = next.selected {
                do { await open(try await reopen(other,store:store)) }
                catch { tabs.library(); message = error.localizedDescription }
            }
        } else { tabs = next }
        await persistTabs()
    }
    func queuedInk(on page: UUID) -> [Stroke] { queue.compactMap { $0.page.id == page ? $0.stroke : nil } }
    func addStroke(_ page: NotePage, _ stroke: Stroke, in document: UUID) {
        guard permissions.editable else { message = String(localized: "原件权限限制此笔记本为只读"); return }
        queue.append((page,stroke,document,audioCapture.stamp ?? audioPlayback.stamp))
        readerViewport?.presentPending(stroke,on:page.id)
        unsaved = queue.count
        Task { await flush() }
    }
    func saveOnBackground() {
        stopObservingInk()
        guard let store, active != nil || !pendingFiles.isEmpty || !queue.isEmpty || !waitingPositions.isEmpty || positionWrite != nil else { return }
        let current = active?.id
        var identifier = UIBackgroundTaskIdentifier.invalid
        @MainActor func finishBackgroundTask() {
            guard identifier != .invalid else { return }
            UIApplication.shared.endBackgroundTask(identifier)
            identifier = .invalid
        }
        identifier = UIApplication.shared.beginBackgroundTask(withName:"Save notebook edits") {
            finishBackgroundTask()
        }
        Task {
            defer { finishBackgroundTask() }
            await flush()
            _ = await savePositions()
            guard self.store === store else { return }
            var retry = pendingFiles
            if let current { retry.insert(current) }
            for id in retry {
                guard self.store === store, identifier != .invalid else { break }
                await publishFile(id,in:store)
            }
        }
    }

    func flush() async {
        if let writeTask {
            await writeTask.value
            if !queue.isEmpty { await flush() }
            return
        }
        guard let store, !queue.isEmpty else { return }
        let task = Task { await drainQueue(to: store) }
        writeTask = task
        await task.value
    }

    private func drainQueue(to store: NotebookStore) async {
        defer { writeTask = nil; if !inkSaveFailed { schedulePeerRefresh() } }
        while !queue.isEmpty {
            let batch = queue
            do {
                let report = try await store.append(batch.map {
                    PendingInk(page:$0.page,stroke:$0.stroke,document:$0.document,stamp:$0.stamp)
                })
                if report.audioDropped {
                    message = String(localized: "笔迹已保存。原音频或时间位置已改变，这一笔未关联音频。")
                    audioPlayback.stop()
                }
                // The database now holds the whole batch. Remove the same prefix
                // before any provider I/O so a crash cannot replay or lose it.
                let saved = Array(batch.prefix(report.saved))
                queue.removeFirst(report.saved)
                unsaved = queue.count
                var documents = [UUID:UUID]()
                for item in saved { documents[item.page.id] = item.document }
                if let note = active, saved.contains(where:{ item in note.pages.contains(where:{ $0.id == item.page.id }) }) {
                    canUndoEdit = true
                    canRedoEdit = (try? await store.canRedo(note.id)) ?? canRedoEdit
                }
                for page in documents.keys { readerViewport?.reloadInk(on: page) }
                for document in Set(documents.values) { await publishFile(document,in:store) }
                for (page,document) in documents {
                    publishWindowEdit(document:document,page:page,geometry:false)
                }
                if inkSaveFailed { inkSaveFailed = false }
            } catch {
                inkSaveFailed = true
                schedulePublishRetry()
                return
            }
        }
    }
    private var publishRetry:Task<Void,Never>?

    private func updateSyncStatus(_ id:UUID,blocked:String?,unpublished:Bool,onOpen:Bool = false) {
        let wasBlocked = syncBlocked.contains(id)
        if let blocked {
            if !wasBlocked { syncBlocked.insert(id) }
            if onOpen || (!wasBlocked && active?.id == id) { message = blocked }
        } else if wasBlocked { syncBlocked.remove(id) }
        let pending = unpublished && blocked == nil
        if pending != pendingFiles.contains(id) {
            if pending { pendingFiles.insert(id) } else { pendingFiles.remove(id) }
        }
        if pendingFiles.isEmpty { publishRetry?.cancel(); publishRetry = nil }
    }

    private func recordSyncBlock(_ error:SyncBlockedError,for id:UUID,in store:NotebookStore) async {
        guard self.store === store else { return }
        updateSyncStatus(id,blocked:error.reason,unpublished:true)
        try? await store.markSyncBlocked(id,reason:error.reason)
    }

    /// The SQLite commit is the save. File publication is a background sync:
    /// a slow or unavailable provider only keeps the document in this queue.
    private func publishFile(_ id: UUID, in store: NotebookStore) async {
        guard self.store === store else { return }
        do {
            let beforePages = (try? await store.notebook(id))?.pages
            let changed = try await store.saveWorkingFileReceivingInk(id)
            guard self.store === store else { return }
            notifyIncomingInk(changed,document:id,in:store)
            if let beforePages, let afterPages = (try? await store.notebook(id))?.pages, self.store === store, beforePages != afterPages {
                notifyIncomingStructure(document:id,in:store)
            }
            guard self.store === store else { return }
            updateSyncStatus(id,blocked:nil,unpublished:false)
        } catch let blocked as SyncBlockedError {
            await recordSyncBlock(blocked,for:id,in:store)
        } catch {
            guard self.store === store, !syncBlocked.contains(id) else { return }
            pendingFiles.insert(id)
            schedulePublishRetry()
        }
    }

    private func schedulePublishRetry() {
        guard publishRetry == nil, !pendingFiles.isEmpty else { return }
        publishRetry = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(15)) } catch { return }
                guard let self, let store = self.store else { return }
                // An earlier attempt can suspend while another window resolves or blocks a file.
                let retry = self.pendingFiles
                for id in retry where self.pendingFiles.contains(id) {
                    guard self.store === store, !Task.isCancelled else { return }
                    await self.publishFile(id,in:store)
                }
                guard self.store === store, !Task.isCancelled else { return }
                if self.pendingFiles.isEmpty { self.publishRetry = nil; return }
            }
        }
    }
    func retryWorkingFile(_ id: UUID) async {
        if let store { await publishFile(id,in:store) }
    }
    func legacyHighlightGlyphs(_ stroke:Stroke,on page:NotePage,in note:Notebook,text:String) async throws -> [HighlightGlyph]? {
        let boxes = ([stroke.outline] + (stroke.additionalContours ?? [])).compactMap { ring -> PageBox? in
            guard ring.count == 4 else { return nil }
            return PageBox(x:ring[0].x,y:ring[0].y,width:ring[2].x-ring[0].x,height:ring[2].y-ring[0].y)
        }
        guard let hash = note.hash(for:page), let index = page.sourceIndex else { return nil }
        return try await passageReader?.highlightGlyphs(hash:hash,index:index,mapping:page.mapping,text:text,boxes:boxes)
    }

    private var eraserWrite: Task<Bool,Never>?
    private var eraserWriteID: UUID?
    func erase(on id:UUID,trail:[Point],wholeIDs:[UUID]?,radius:Double) async -> Bool {
        let previous = eraserWrite, token = UUID(), document = active?.id
        let write = Task { @MainActor in
            _ = await previous?.value
            guard active?.id == document else { return false }
            return await commitErase(on:id,trail:trail,wholeIDs:wholeIDs,radius:radius)
        }
        eraserWrite = write; eraserWriteID = token
        let result = await write.value
        if eraserWriteID == token { eraserWrite = nil; eraserWriteID = nil }
        return result
    }

    private func commitErase(on id:UUID,trail:[Point],wholeIDs:[UUID]?,radius:Double) async -> Bool {
        guard let note = active, let page = note.pages.first(where:{ $0.id == id }), let store, !trail.isEmpty else { return false }
        do {
            let strokes = try await store.strokes(on:id)
            var wholeIDs = wholeIDs
            if let ids = wholeIDs, !Set(ids).isSubset(of:Set(strokes.map(\.id))) {
                // A previous queued cut may already have replaced the preview's parent with fragments.
                let represented = Set(ids)
                wholeIDs = strokes.compactMap { stroke in
                    if represented.contains(stroke.id) { return stroke.id }
                    guard stroke.fragmentOf != nil else { return nil }
                    let target = StrokeHitTarget(stroke)
                    var previous = trail[0]
                    return trail.contains { point in
                        defer { previous = point }
                        return target.hits(from:previous,to:point,radius:radius)
                    } ? stroke.id : nil
                }
                if wholeIDs?.isEmpty == true { return true }
            }
            let selected = wholeIDs.map(Set.init)
            let marks = strokes.filter { $0.highlightedText != nil && selected?.contains($0.id) != false }
            var legacy = [UUID:[HighlightGlyph]]()
            for stroke in marks where stroke.highlightGlyphs == nil {
                let target = StrokeHitTarget(stroke)
                var previous = trail[0]
                guard trail.contains(where:{ point in
                    defer { previous = point }
                    return target.hits(from:previous,to:point,radius:0)
                }), let text = stroke.highlightedText else { continue }
                guard let glyphs = try await legacyHighlightGlyphs(stroke,on:page,in:note,text:text)
                else { throw NoteError.invalid(String(localized: "无法从原 PDF 核对这处旧高亮的字框，高亮已保留")) }
                legacy[stroke.id] = glyphs
            }
            guard active?.id == note.id, active?.pages.contains(page) == true else { return false }
            if marks.isEmpty, let ids = wholeIDs { return await editPages(.eraseStrokes(page:id,ids:ids)) }
            return await editPages(.partialErase(page:id,trail:trail,wholeIDs:wholeIDs,legacyGlyphs:legacy.isEmpty ? nil : legacy,radius:radius))
        } catch { message = error.localizedDescription; return false }
    }

    @discardableResult
    func editPages(_ command: PageCommand, external: PreparedPDF? = nil, image: ImageSource? = nil, audio:PreparedAudio? = nil, fromInlineText:Bool = false) async -> Bool {
        if !fromInlineText, await readerViewport?.finishInlineText() == false { return false }
        guard let note = active, let store, !working, permissions.editable else { return false }
        switch command {
        case .eraseStrokes, .partialErase: savingEraser = true
        default: savingEraser = false
        }
        working = true
        let stamp: AudioStamp?
        switch command {
        case .undo, .redo, .transferPages, .attachAudio, .removeAudio: stamp = nil
        default: stamp = audioCapture.stamp ?? audioPlayback.stamp
        }
        editingPages = true
        defer { savingEraser = false; working = false; editingPages = false }
        let oldAnchor = readerViewport?.position
        if !savingEraser { readerViewport?.finishInput() }
        if !queue.isEmpty { await flush() }
        let positioned = savingEraser ? true : await savePositions()
        guard queue.isEmpty, positioned else { readerViewport?.view.setNeedsLayout(); return false }
        do {
            let peer = try await store.transferPartner(of:note.id,for:command)
            if let peer {
                let rights = try await sourcePermissions(peer,store:store)
                guard rights.editable, permissions.editable else { throw NoteError.invalid(String(localized: "其中一本笔记的 PDF 权限禁止调整页面")) }
            }
            let result = try await store.edit(note,command,external:external,image:image,audio:audio,time:stamp,
                validatedPeers:peer.map { [$0] } ?? [])
            await publishFile(note.id,in:store)
            if let peer { await publishFile(peer.id,in:store) }
            if peer != nil { catalog = try await store.fileCatalog(in:filesDirectory,includingExternal:true) }
            if let playing = audioPlayback.clip, stamp == nil,
               !(try await store.audioClips(in:note.id)).contains(where:{ $0.id == playing.id }) { audioPlayback.stop() }
            let updated = result.notebook
            publishWindowEdit(document:updated.id,page:result.focus,geometry:updated.pages != note.pages || updated.contents != note.contents)
            if let peer { publishWindowEdit(document:peer.id,page:result.focus,geometry:true) }
            guard let i = updated.pages.firstIndex(where:{ $0.id == result.focus }) else {
                throw NoteError.invalid(String(localized: "编辑结果缺少目标页"))
            }
            let samePageContent: Bool
            switch command {
            case .highlightPassage, .editContents, .updateBookmark, .attachAudio, .removeAudio, .setObjectLink, .setLocked, .rotateObjects, .recolorObjects, .scaleObjects, .moveObjects, .deleteObjects, .pasteObjects, .insertElement, .recognizeShape, .reorderLayer, .placeLayer, .createShape, .moveShape, .scaleShape, .insertImage, .moveImage, .scaleImage, .createTextBox, .updateTextBox, .scaleInk, .recolorInk, .pasteInk, .deleteInk, .partialErase, .eraseStrokes, .translateStrokes: samePageContent = true
            case .undo, .redo: samePageContent = updated.pages == note.pages
            default: samePageContent = false
            }
            canRedoEdit = result.canRedo
            if samePageContent {
                active = updated
                canUndoEdit = result.canUndo
                if (command == .undo || command == .redo), readerViewport?.position?.pageID != result.focus { readerViewport?.jump(to: i) }
                readerViewport?.reloadInk(on:result.focus,select:result.selectedRefs)
                readerViewport?.view.setNeedsLayout()
                return true
            }
            if Set(updated.pages.compactMap(updated.hash(for:))) != Set(note.pages.compactMap(note.hash(for:))) {
                do { permissions = try await sourcePermissions(updated,store:store) }
                catch {
                    active = nil; tabs.library(); await persistTabs()
                    message = String(localized: "页序已保存，重新打开时需要验证原件。")
                    return true
                }
            }
            let page = updated.pages[i]
            let preserved = oldAnchor.flatMap { old -> ReadingPosition? in
                if old.pageID == page.id, let previous = note.pages.first(where:{ $0.id == page.id }) {
                    return old.mapped(from:previous.mapping,to:page.mapping)
                }
                if case .duplicate(let original) = command, original == old.pageID { return old }
                return nil
            }
            let anchor = ReadingPosition(pageID:page.id,
                point:preserved?.point ?? Point(page.mapping.width/2,page.mapping.height/2),
                alignment:preserved?.alignment ?? Point(0.5,0.5), zoom:oldAnchor?.zoom ?? 1)
            initialPosition = anchor
            index = i
            currentStrokeCount = 0
            canUndoEdit = result.canUndo
            pageGeneration += 1
            active = updated
            waitingPositions[note.id] = nil
            editingPages = false
            remember(anchor,document:note.id,immediate:true)
            return true
        } catch is UndoSourceUnavailable {
            do { _ = try await checkOriginals(note, includeHistory: true) }
            catch { message = error.localizedDescription }
            return false
        } catch {
            message = error.localizedDescription
            readerViewport?.view.setNeedsLayout()
            return false
        }
    }

    func saveVersion(document:UUID,name:String) async throws {
        guard let store,!working else { throw NoteError.invalid(String(localized: "请等当前操作完成")) }
        working = true
        defer { working = false }
        if active?.id == document {
            readerViewport?.finishInput()
            await flush()
            guard queue.isEmpty else { throw NoteError.invalid(String(localized: "当前笔迹尚未保存")) }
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
        _ = try await store.createWorkingFile(copy.id,in:filesDirectory)
        catalog = try await store.fileCatalog(in:filesDirectory,includingExternal:true)
        return copy.id
    }

    func exportNative() async {
        guard await readerViewport?.finishInlineText() != false else { return }
        guard let active, let store, !working else { return }
        working = true
        defer { working = false }
        readerViewport?.finishInput()
        if !queue.isEmpty { await flush() }
        guard queue.isEmpty else { return }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
            let url = dir.appendingPathComponent(exportTitle(active) + NotebookFileKind.exchange.suffix)
            try await store.exportNative(active.id,to:url)
            share = ShareItem(url:url,temporaryDirectory:dir)
        } catch { message = error.localizedDescription }
    }

    private func exportTitle(_ note:Notebook) -> String {
        let title = catalog.entries.first { $0.id == note.id }?.title ?? note.title
        return NotebookBatchExport.filenameStem(title)
    }

    enum OutputFormat {
        case ink, pdf, png
        var filename: String {
            switch self { case .ink: return "Handwriting.json"; case .pdf: return "Notes.pdf"; case .png: return "Page.png" }
        }
    }
    func export(_ format: OutputFormat, pages: [UUID]? = nil,editableAnnotations:Bool = false) async {
        guard await readerViewport?.finishInlineText() != false else { return }
        guard let active, let store, !working else { return }
        working = true; defer { working = false }
        readerViewport?.finishInput()
        if !queue.isEmpty { await flush() }
        guard queue.isEmpty else { return }
        do {
            let selected = readerViewport?.position?.pageID ?? active.pages[index].id
            let snapshot = try await store.snapshot(active.id,pages:format == .pdf ? pages : (format == .png ? pages ?? [selected] : [selected]))
            if format != .ink {
                guard try await checkOriginals(active) else { return }
            }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(format == .pdf ? exportTitle(active)+".pdf" : format.filename)
            let source = active.sourceHash.map(store.asset)
            var handedOff = false
            defer { if !handedOff { try? FileManager.default.removeItem(at:folder) } }
            let files = try await Task.detached { () throws -> [URL] in
                if format == .ink {
                    guard let page = snapshot.pages.first(where: { $0.page.id == selected }) else {
                        throw NoteError.invalid(String(localized: "导出选页已不存在"))
                    }
                    let recording = InkRecording(page: page.page, strokes: page.strokes)
                    try JSONEncoder().encode(recording).write(to: url, options: .atomic)
                } else {
                    var assets = [String:URL]()
                    for hash in Set(snapshot.document.pages.compactMap(snapshot.document.hash(for:))) {
                        assets[hash] = store.asset(hash)
                    }
                    let imageURLs = store.imageURLs(snapshot.pages.flatMap(\.images))
                    if format == .png {
                        if pages != nil {
                            return try PagePNG.writeSelection(snapshot,original:source,in:folder,numbering:active.pages.map(\.id),assets:assets,imageURLs:imageURLs)
                        }
                        try PagePNG.write(snapshot,original:source,to:url,assets:assets,imageURLs:imageURLs)
                    } else {
                        try VectorPDF.write(snapshot,original:source,to:url,assets:assets,imageURLs:imageURLs,editable:editableAnnotations ? .objects : .none)
                        if let pages,try PDFSource.open(url).numberOfPages != pages.count {
                            throw NoteError.invalid(String(localized: "生成的 PDF 页数与所选范围不符，已停止分享"))
                        }
                    }
                }
                return [url]
            }.value
            guard let first = files.first else { throw NoteError.invalid(String(localized: "请选择导出页面")) }
            share = ShareItem(url:first,additionalURLs:Array(files.dropFirst()),temporaryDirectory:folder)
            handedOff = true
        } catch { message = error.localizedDescription }
    }
}

extension LibraryModel {
    func beginRecording(in document:UUID,on page:UUID) async throws {
        guard permissions.editable, active?.id == document, let store else { throw NoteError.invalid(String(localized: "笔记本不可编辑")) }
        guard !AudioCapture.microphoneInUse else { throw NoteError.invalid(String(localized: "已有窗口正在录音")) }
        guard await AVAudioApplication.requestRecordPermission() else { throw NoteError.invalid(String(localized: "麦克风权限已关闭，可在系统设置中允许本应用使用麦克风")) }
        guard active?.id == document, UIApplication.shared.applicationState == .active else { throw NoteError.invalid(String(localized: "请回到这本笔记后开始录音")) }
        let draft = try await store.startRecordingDraft(document:document,page:page)
        do {
            guard active?.id == document, UIApplication.shared.applicationState == .active else { throw CancellationError() }
            audioPlayback.stop()
            try audioCapture.start(draft,file:store.recordingURL(draft.id))
        } catch {
            try await store.discardDraft(draft)
            throw error
        }
    }

    func saveRecording(_ draft:RecordingDraft,on page:UUID) async throws {
        guard let store,active?.id == draft.document else { throw NoteError.invalid(String(localized: "请打开录音所在的笔记")) }
        if audioCapture.draft?.id == draft.id { readerViewport?.finishInput(); audioCapture.finish() }
        guard !AudioCapture.inUse(draft.id) else { throw NoteError.invalid(String(localized: "该录音正在另一个窗口采集中")) }
        let file = store.recordingURL(draft.id)
        let prepared = try await Task.detached { try PreparedAudio(recovering:draft,from:file) }.value
        guard active?.id == draft.document, await editPages(.attachAudio(page:page,clip:prepared.clip),audio:prepared) else {
            throw NoteError.invalid(message ?? String(localized: "录音仍在草稿中，可稍后保存"))
        }
        try await store.removeDraftFile(draft.id)
    }
}
