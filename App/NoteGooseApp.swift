import SwiftUI
import UniformTypeIdentifiers
import DocumentCore
import EditorKit
import ImageEngine
import PDFEngine

struct NotebookWindowRequest: Codable, Hashable {
    // A separate user invocation may open another view of the same page.
    let requestID: UUID
    let library: UUID?
    let document, page: UUID
    let point, alignment: Point
    let zoom: Double
}

@main
struct NoteGooseApp: App {
    var body: some Scene {
        WindowGroup {
            NotebookSceneWorkspace()
                .tint(.primary)
                .defaultAppStorage(ReaderPreferences.store)
        }
        .commands { ReaderViewCommands() }
        WindowGroup("笔记窗口",id:"notebook-view",for:NotebookWindowRequest.self) { $request in
            NotebookSceneWorkspace(windowRequest:request)
                .tint(.primary)
                .defaultAppStorage(ReaderPreferences.store)
        }
        .commands { ReaderViewCommands() }
    }
}

private struct WindowSessionReader: UIViewControllerRepresentable {
    let title:String
    let start: (String) -> Void
    let appeared: (UIWindow) -> Void
    final class WindowObserver: UIViewController {
        var documentTitle:String?
        var start: ((String)->Void)?
        var appeared: ((UIWindow)->Void)?
        func updateTitle() {
            if let documentTitle,let scene = viewIfLoaded?.window?.windowScene,scene.title != documentTitle {
                scene.title = documentTitle
            }
        }
        // Reading the saved scene does not require a presented file browser.
        override func viewIsAppearing(_ animated:Bool) {
            super.viewIsAppearing(animated)
            updateTitle()
            if let key = view.window?.windowScene?.session.persistentIdentifier { start?(key) }
        }
        // The initial SwiftUI host must finish appearing before Files takes
        // ownership of the window. didMoveToWindow fires mid-transition.
        override func viewDidAppear(_ animated:Bool) {
            super.viewDidAppear(animated)
            if let window = view.window { appeared?(window) }
        }
    }
    func makeUIViewController(context: Context) -> WindowObserver {
        let observer = WindowObserver()
        observer.view.isUserInteractionEnabled = false
        return observer
    }
    func updateUIViewController(_ observer: WindowObserver, context: Context) {
        observer.documentTitle = title
        observer.start = start
        observer.appeared = appeared
        observer.updateTitle()
    }
}

struct NotebookHome: View {
    let windowRequest: NotebookWindowRequest?
    @SceneStorage("workspace.consumedWindowRequest") private var consumedRequest = ""
    @StateObject private var library = LibraryModel()
    @State private var startedSession: String?
    @State private var compareIncoming:LibraryModel.IncomingVersion?
    @StateObject private var browserHost = NotebookBrowserHost()

    var body: some View {
        ZStack {
            if let note = library.active {
                NotebookEditor(note:note,generation:library.pageGeneration,secondaryWindow:windowRequest != nil,
                               preferencePrefix:library.layoutPreferencePrefix)
                    .id(note.id)
                    .allowsHitTesting(!library.openingFile && library.recovery == nil)
                    .accessibilityHidden(library.recovery != nil)
            }
            if let recovery = library.recovery {
                NavigationStack { OriginalRecoveryView(session:recovery).modifier(WorkspaceStatusBar()) }
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .overlay {
            if let progress = library.archiveProgress {
                VStack(spacing:14) {
                    Text(progress.localizedDescription ?? String(localized: "资料库备份")).font(.headline)
                    ProgressView(progress).labelsHidden()
                    Button("取消") { progress.cancel() }
                }.padding(22).frame(width:260).floatingNavigationChrome(in:RoundedRectangle(cornerRadius:22))
            }
        }
        .overlay(alignment:.top) {
            VStack(spacing:8) {
                if let progress = library.importProgress {
                    HStack(spacing:10) {
                        Image(systemName:progress.phase == .extracting ? "archivebox" : "tray.and.arrow.down")
                            .foregroundStyle(.primary)
                        VStack(alignment:.leading,spacing:3) {
                            Text(progress.phase == .extracting ? String(localized: "正在解压") : String(localized: "正在导入"))
                                .font(.callout.weight(.medium))
                            HStack(spacing:8) {
                                ProgressView(value:progress.fraction).frame(width:130)
                                Text("\(min(progress.completed, progress.total)) / \(max(progress.total, 1))")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Text(progress.current).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength:8)
                        Button("取消") { library.cancelDocumentImport() }
                            .buttonStyle(.plain).frame(minWidth:44,minHeight:44)
                    }
                    .padding(.horizontal,14).padding(.vertical,8)
                    .floatingNavigationChrome(in:RoundedRectangle(cornerRadius:22))
                    .padding(.horizontal,12)
                }
                if let notice = library.importNotice {
                    HStack(spacing:10) {
                        Image(systemName:"tray.and.arrow.down.fill").foregroundStyle(.primary)
                        Text(notice).font(.callout).lineLimit(3)
                        Spacer(minLength:8)
                        Button { library.dismissImportNotice() } label: { Image(systemName:"xmark").frame(width:32,height:32) }
                            .accessibilityLabel("收起导入结果")
                    }.padding(.leading,14).padding(.vertical,6).padding(.trailing,4)
                     .floatingNavigationChrome(in:RoundedRectangle(cornerRadius:22)).padding(.horizontal,12)
                }
            }.notebookGlassCluster().padding(.top,8)
        }
        .overlay(alignment:.bottom) {
            if let incoming = library.incomingVersions.first {
                HStack(spacing:8) {
                    Button {
                        compareIncoming = incoming
                        library.incomingVersions.removeFirst()
                    } label: {
                        Label(String(localized: "已保留“")+incoming.title+String(localized: "” · 对照原本"),systemImage:"rectangle.split.2x1")
                            .lineLimit(2).padding(.leading,12).frame(minHeight:44).contentShape(Rectangle())
                    }.accessibilityLabel("对照导入内容与原本")
                    Button { library.incomingVersions.removeFirst() } label: {
                        Image(systemName:"xmark").frame(width:44,height:44)
                    }.accessibilityLabel("收起导入提示")
                }.buttonStyle(.plain).floatingNavigationChrome(in:RoundedRectangle(cornerRadius:22)).padding(8)
            }
        }
        .sheet(item:$compareIncoming) { incoming in
            if let store = library.store {
                VersionComparisonView(versionID:incoming.id,label:incoming.label,document:incoming.original,store:store)
            }
        }
        .environmentObject(library)
        .background(WindowSessionReader(title:library.active?.title ?? String(localized: "资料库")) { id in
            Task { @MainActor in
                guard startedSession != id else { return }
                startedSession = id
                await startScene(id)
            }
        } appeared: { window in
            browserHost.connect(to:window,library:library)
        }
            .allowsHitTesting(false).accessibilityHidden(true))
        .onOpenURL { url in library.openFiles([url]) }
        .alert("NoteGoose", isPresented: Binding(get: { library.message != nil }, set: { if !$0 { library.message = nil } })) {
            Button("好") { library.message = nil }
        } message: { Text(library.message ?? "") }
        .alert("文稿文件尚未更新",isPresented:Binding(get:{ library.fileExitError != nil },set:{ _ in })) {
            Button("重试写入") { library.resolveFileExit(.retry) }
            Button("保留本机编辑并离开") { library.resolveFileExit(.keepLocal) }
            Button("留在此处",role:.cancel) { library.resolveFileExit(.stay) }
        } message: {
            Text(String(localized: "批注已保存在本机。从系统「文件」分享时，收到的可能是较早版本。\n")+(library.fileExitError ?? ""))
        }
        .sheet(item:Binding(get:{ library.passwordRequest },set:{ if $0 == nil { library.finishPassword(accepted:false) } })) { request in
            PDFPasswordPanel(request:request, session:library.passwordSession) { library.finishPassword(accepted:$0,id:request.id) }.interactiveDismissDisabled()
        }
        .sheet(item: $library.share) { item in Activity(urls:item.urls,temporaryDirectory:item.temporaryDirectory) }
    }

    @MainActor private func startScene(_ session:String) async {
        await library.start(session:session,primary:windowRequest == nil)
        if let request = windowRequest {
            if consumedRequest != request.requestID.uuidString && !library.hasConsumedWindowRequest(request.requestID) {
                if library.selectedLibraryID != request.library { await library.switchLibrary(request.library) }
                if library.selectedLibraryID == request.library {
                    let anchor = ReadingPosition(pageID:request.page,point:request.point,alignment:request.alignment,zoom:request.zoom)
                    await library.openEntry(request.document,initialAnchor:anchor)
                    if library.active?.id == request.document {
                        consumedRequest = request.requestID.uuidString
                        library.recordConsumedWindowRequest(request.requestID)
                    }
                }
            } else if let id = library.tabs.selected { await library.openEntry(id) }
        } else if let id = library.tabs.selected { await library.openEntry(id) }
        library.readyForFileRequests()
    }
}

private struct PDFPasswordPanel: View {
    let request: PDFPasswordRequest
    let session: PDFPasswordSession
    let finish: (Bool)->Void
    @State private var password = ""
    @State private var wrong = false
    @State private var checking = false
    var body: some View {
        NavigationStack {
            Form {
                Section(String(localized: "原件 SHA-256 · ")+String(request.digest.prefix(12))) {
                    SecureField("PDF 密码",text:$password).textContentType(.password).onSubmit(submit)
                    if wrong { Text("密码不正确，请重试").foregroundStyle(.red) }
                    Button("打开加密原件",action:submit).disabled(checking || password.isEmpty)
                }
            }
            .navigationTitle("加密 PDF")
            .toolbar { Button("取消") { finish(false) }.disabled(checking) }
        }
    }
    private func submit() {
        guard !checking, !password.isEmpty else { return }
        checking = true
        let candidate = password
        Task {
            let accepted = await Task.detached { request.submit(candidate,in:session) }.value
            password = ""
            checking = false
            if accepted { finish(true) } else { wrong = true }
        }
    }
}

struct Activity: UIViewControllerRepresentable {
    let urls: [URL]
    init(urls:[URL],temporaryDirectory:URL? = nil) { self.urls = urls; self.temporaryDirectory = temporaryDirectory }
    init(url:URL,temporaryDirectory:URL? = nil) { self.init(urls:[url],temporaryDirectory:temporaryDirectory) }
    var temporaryDirectory: URL?
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems:urls,applicationActivities:nil)
        if let temporaryDirectory {
            controller.completionWithItemsHandler = { _,_,_,_ in try? FileManager.default.removeItem(at:temporaryDirectory) }
        }
        return controller
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

@MainActor
final class ViewportHandle: ObservableObject {
    var appliedInitialSearch = false
    @Published var inlineText: InlineTextState?
    @Published private(set) var selection = [LayerRef]()
    @Published private(set) var selectionBounds: CGRect?
    @Published private(set) var selectionColors = Set<InkColor>()
    weak var view: PageViewport?

    func refreshSelection() {
        let selected = view?.objectSelection
        let refs = selected?.refs ?? []
        let colors = selected.flatMap { view?.selectionColors(on:$0.page,refs:$0.refs) } ?? []
        if colors != selectionColors { selectionColors = colors }
        let bounds = refs.isEmpty ? nil : view?.selectedViewportBounds
        if bounds != selectionBounds { selectionBounds = bounds }
        if refs != selection { selection = refs }
    }

    func capture(inverted:Bool = false) throws -> LibraryModel.ShareItem {
        guard let view, let window = view.view.window else { throw NoteError.invalid(String(localized: "页面还未显示")) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = window.screen.scale
        let bounds = CGRect(origin: .zero, size: view.view.bounds.size)
        let png = UIGraphicsImageRenderer(bounds: bounds, format: format).pngData { context in
            view.view.drawHierarchy(in: bounds, afterScreenUpdates: true)
            if inverted {
                context.cgContext.setBlendMode(.difference)
                context.cgContext.setFillColor(UIColor.white.cgColor)
                context.cgContext.fill(bounds)
            }
        }
        return try LibraryModel.ShareItem.screenshot(png)
    }
}

struct CanvasHost: UIViewControllerRepresentable {
    @Environment(\.workspaceStatusBarVisible) private var systemBarVisible
    @Environment(\.setSystemBarVisible) private var setSystemBarVisible
    var openNotebook:(() -> Void)?
    var inspectedPage:UUID?
    var inspectedRef:LayerRef?
    var pageDockAtRight = false
    var writingLens = false
    var closeWritingLens: () -> Void = {}
    let note: Notebook
    let generation: Int
    @EnvironmentObject var library: LibraryModel
    let brush: Brush
    let writingColor: InkColor
    let eraserRadius: Double
    let erases, selecting, partial, textMode: Bool
    let textDefaults: InlineTextDefaults
    let imageMode: Bool
    let shapeKind: ShapeKind?
    let rulerDegrees: Double?
    let layersMode: Bool
    let axis: ReaderScrollAxis
    let horizontal, vertical: PageAxisAlignment
    let singlePage: Bool
    let spread:PageSpread
    let readOnly: Bool
    let cursorMode: Bool
    let regionSelection:Bool
    let passageColor:InkColor?
    let pdfSelection: Bool
    let selectPDF: (UUID,Point,Point?,SourceTextReader.Passage?) -> Void
    let fingerWriting: Bool
    let pencilAction: (UIPencilPreferredAction) -> Void
    let pickLayer: (UUID,[PageObject],LayerRef?) -> Void
    let tapShape: (UUID,PageShape) -> Void
    let tapImage: (UUID,PageImage?,Point) -> Void
    let dropImage: (UUID,ImageSource,Point) -> Void
    let url: URL?
    let handle: ViewportHandle
    let failure: (String) -> Void
    let commit: (NotePage, Stroke) -> Void
    func makeUIViewController(context: Context) -> PageViewport {
        PageViewport(renderer:library.tileRenderer)
    }
    func updateUIViewController(_ view: PageViewport, context: Context) {
        handle.view = view
        view.inlineTextDefaults = textDefaults
        view.textCopyAllowed = library.permissions.copy
        view.onInlineTextEditing = { [weak handle] state in
            DispatchQueue.main.async { if handle?.inlineText != state { handle?.inlineText = state } }
        }
        view.paperHidesStatusBar = !systemBarVisible
        view.onBeginInk = { [setSystemBarVisible] in setSystemBarVisible?(false) }
        view.setNotebookShortcut(openNotebook)
        view.showLayerSelection(on:inspectedPage,ref:inspectedRef)
        view.pageDockAtRight = pageDockAtRight
        library.readerViewport = view
        let id = note.id, library = library, generation = generation
        view.onSelectionChange = { [weak handle] in
            DispatchQueue.main.async { handle?.refreshSelection() }
        }
        view.imageURL = { [store = library.store] in store?.imageURL($0) }
        view.passageColor = passageColor
        view.markerSelection = { [reader = library.passageReader] page,start in
            guard let reader,let hash = note.hash(for:page),let index = page.sourceIndex else { return nil }
            return try? await reader.markerSelection(hash:hash,index:index,mapping:page.mapping,from:start)
        }
        if library.permissions.copy {
            view.selectablePageText = { [reader = library.passageReader] page in
                guard let reader,let hash = note.hash(for:page),let index = page.sourceIndex else { return nil }
                return try? await reader.selectableText(hash:hash,index:index,mapping:page.mapping)
            }
        } else { view.selectablePageText = nil }
        view.onPDFSelection = selectPDF
        view.onLayerPick = pickLayer
        view.onPencilAction = pencilAction
        view.onShapeTap = tapShape
        view.onShapeEdit = { command in Task { await library.editPages(command) } }
        view.onImageTap = tapImage
        view.onImageDrop = dropImage
        view.onImageMove = { page,object,origin in
            Task { await library.editPages(.moveImage(page:page,before:object,origin:origin)) }
        }
        view.onTextCommit = { command in
            guard library.active?.id == id else { return false }
            return await library.editPages(command,fromInlineText:true)
        }
        view.onTextMove = { page,box,origin in
            Task { await library.editPages(.updateTextBox(page:page,before:box,after:box.moved(to:origin))) }
        }
        view.legacyEraserGlyphs = { page,stroke in
            guard let text = stroke.highlightedText else { return nil }
            return try? await library.legacyHighlightGlyphs(stroke,on:page,in:note,text:text)
        }
        view.eraserRadius = eraserRadius
        view.onPartialErase = { page,trail,radius in
            await library.erase(on:page,trail:trail,wholeIDs:nil,radius:radius)
        }
        view.onMoveSelection = { page, refs, delta in
            let command: PageCommand = refs.allSatisfy { $0.kind == .ink }
                ? .translateStrokes(page:page,ids:refs.map(\.id),delta:delta)
                : .moveObjects(page:page,refs:refs,delta:delta)
            Task { await library.editPages(command) }
        }
        view.onErase = { page, ids, trail, radius in
            await library.erase(on:page,trail:trail,wholeIDs:ids,radius:radius)
        }
        view.queuedInk = { [weak library] page in library?.queuedInk(on:page) ?? [] }
        view.onError = failure; view.onStroke = commit
        view.onPage = { index, count in
            DispatchQueue.main.async { if library.pageGeneration == generation { library.focus(index, count: count, document: id) } }
        }
        view.onPosition = { anchor, immediate in
            if library.pageGeneration == generation { library.remember(anchor, document:id, immediate:immediate) }
        }
        view.show(note, url: url, restoring: library.initialPosition, brush: brush, erases: erases, selecting: selecting, partial:partial, textMode:textMode,imageMode:imageMode, writingColor:writingColor, fingerWriting:fingerWriting, shapeKind:shapeKind, rulerDegrees:rulerDegrees, layersMode:layersMode, pdfSelection:pdfSelection, regionSelection:regionSelection, readOnly:readOnly, cursorMode:cursorMode, singlePage:singlePage, spread:spread, axis:axis, horizontal:horizontal, vertical:vertical, generation:generation, assetURL:{ [store = library.store] in store?.asset($0) }, loadContent: { [store = library.store] page in
            guard let store else { throw NoteError.invalid(String(localized: "文档库尚未打开")) }
            return try await store.pageContent(on:page)
        })
        view.onCloseWritingLens = closeWritingLens
        view.showWritingLens(writingLens)
        if !handle.appliedInitialSearch, let (id,boxes) = library.initialSearch {
            view.highlightOnOpen(page:id,boxes:boxes)
            handle.appliedInitialSearch = true
        }
    }
    static func dismantleUIViewController(_ view: PageViewport, coordinator: ()) { view.finishInput() }
}
