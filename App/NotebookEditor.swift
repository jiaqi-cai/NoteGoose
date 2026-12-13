import SwiftUI
import Combine
import UniformTypeIdentifiers
import DocumentCore
import EditorKit
import PDFEngine
import Persistence
import ImageEngine
import InkGeometry

struct NotebookEditor: View {
    let note: Notebook
    let generation: Int
    var secondaryWindow = false
    @Environment(\.workspaceStatusBarVisible) private var systemBarVisible
    @Environment(\.setSystemBarVisible) private var setSystemBarVisible
    init(note:Notebook,generation:Int,secondaryWindow:Bool = false,preferencePrefix:String) {
        self.note = note; self.generation = generation
        self.secondaryWindow = secondaryWindow
        let prefix = "workspace."
        let defaults = ReaderPreferences.store
        let dockKey = preferencePrefix+"primaryDockRight"
        _pageDockRight = AppStorage(wrappedValue:defaults.bool(forKey:"workspace.pageDock.right"),dockKey,store:defaults)
        let readingKey = ReaderPreferences.readingKey(preferencePrefix)
        _playerX = AppStorage(wrappedValue:0.5,readingKey+"audioPlayerX",store:defaults)
        _playerY = AppStorage(wrappedValue:1,readingKey+"audioPlayerY",store:defaults)
        _scrollAxis = ReaderPreferences.scrollAxis(readingKey)
        _singlePage = ReaderPreferences.singlePage(readingKey)
        let previousSpread = defaults.string(forKey:"reader.spread").flatMap(PageSpread.init(rawValue:)) ?? .individual
        let previousHorizontal = defaults.string(forKey:"reader.align.horizontal").flatMap(PageAxisAlignment.init(rawValue:)) ?? .center
        let previousVertical = defaults.string(forKey:"reader.align.vertical").flatMap(PageAxisAlignment.init(rawValue:)) ?? .center
        _spread = AppStorage(wrappedValue:previousSpread,readingKey+"spread",store:defaults)
        _horizontal = AppStorage(wrappedValue:previousHorizontal,readingKey+"align.horizontal",store:defaults)
        _vertical = AppStorage(wrappedValue:previousVertical,readingKey+"align.vertical",store:defaults)
        _nightReading = AppStorage(wrappedValue:false,ReaderPreferences.nightPaper,store:defaults)
        _textToolFont = AppStorage(wrappedValue:TextStyle().fontName,"text.tool.font.v1",store:defaults)
        _textToolSize = AppStorage(wrappedValue:TextStyle().pointSize,"text.tool.size.v1",store:defaults)
        _textToolRGBA = AppStorage(wrappedValue:Int(packedRGBA(InkColor.graphite.fillColor)),"text.tool.rgba.v1",store:defaults)
        _writingLens = SceneStorage(wrappedValue:false,prefix+"writingLens")
        _focusedCanvas = SceneStorage(wrappedValue:false,prefix+"focusedCanvas")
        _prefersReadOnly = SceneStorage(wrappedValue:false,prefix+"readOnly")
    }

    @EnvironmentObject private var library: LibraryModel
    @AppStorage("ink.brush.v1") private var preset = Data()
    @AppStorage("ink.writingColor.v1") private var writingColor = InkColor.graphite
    @AppStorage("ink.marker.active.v1") private var markerActive = false
    @AppStorage("ink.marker.width.v1") private var markerWidth = 12.0
    @AppStorage("ink.marker.color.v1") private var markerColor = InkColor.yellow
    @AppStorage("ink.opaque.kind.v1") private var opaqueKind: BrushKind?
    @AppStorage("text.tool.font.v1") private var textToolFont = TextStyle().fontName
    @AppStorage("text.tool.size.v1") private var textToolSize = TextStyle().pointSize
    @AppStorage("text.tool.rgba.v1") private var textToolRGBA = Int(packedRGBA(InkColor.graphite.fillColor))
    @AppStorage("ink.ballpoint.width.v1") private var ballpointWidth = 2.0
    @AppStorage("ink.fountain.width.v1") private var fountainWidth = 2.0
    @AppStorage(ReaderPreferences.fingerWriting) private var fingerWriting = false
    @AppStorage("ink.favorites.v1") private var favoriteData = Data()
    @AppStorage("ink.namedBases.v1") private var namedData = Data()
    @AppStorage("ink.toolbar.pens.v1") private var trayData = Data()
    @State private var tray = PenTray(pens:[],selectedID:nil)
    @State private var elementShelf: PageObjectTarget?
    @State private var favoriteSheet = false
    @AppStorage(ReaderPreferences.partialEraser) private var prefersPartialEraser = false
    @AppStorage("ink.eraser.radius.v1") private var eraserRadius = StrokeHitTarget.eraserRadius
    @State private var eraserOptionsOpen = false
    @State private var stylesOpen = false
    @State private var colorTarget:ToolbarPen?
    @SceneStorage("workspace.writingLens") private var writingLens = false
    @State private var tabsOpen = false
    @State private var versionHistory = false

    @SceneStorage("workspace.focusedCanvas") private var focusedCanvas = false
    @State private var brush = Brush()
    private var selectedKind: BrushKind? { tray.selected?.brush.kind }
    private var writingBrush: Brush { settings ? brush : tray.selected?.brush ?? Brush() }
    private var currentColor: InkColor { tray.selected?.color ?? .graphite }
    private var isMarker: Bool { selectedKind == .highlighter }

    private func migratePens() throws -> PenTray {
        let hard = preset.isEmpty ? Brush.toolbarDefault(nil) : try JSONDecoder().decode(Brush.self,from:preset)
        let bases = namedData.isEmpty ? [:] : try JSONDecoder().decode([BrushKind:Brush].self,from:namedData)
        guard hard.isValid, bases.allSatisfy({ $0.key == $0.value.kind && $0.value.isValid }) else {
            throw NoteError.invalid(String(localized: "旧笔刷设置无效"))
        }
        let legacyKinds: [BrushKind?] = [nil,.ballpoint,.fountain,.highlighter]
        let pens = legacyKinds.map { kind -> ToolbarPen in
            var style = kind.map { bases[$0] ?? Brush(kind:$0) } ?? hard
            switch kind {
            case .ballpoint: style.width = ballpointWidth
            case .fountain: style.width = fountainWidth
            case .highlighter: style.width = markerWidth
            case .pencil, .brushPen, nil: break
            }
            return ToolbarPen(brush:style.forNewWriting,color:kind == .highlighter ? markerColor : writingColor)
        }
        let preferred = markerActive ? BrushKind.highlighter : opaqueKind
        return PenTray(pens:pens,selectedID:pens.first { $0.brush.kind == preferred }?.id ?? pens[0].id)
    }

    private func saveTray(_ change: (inout PenTray) throws -> Void) throws {
        var next = trayData.isEmpty ? try migratePens() : try PenTray.load(trayData)
        try change(&next)
        let data = try JSONEncoder().encode(next)
        tray = next
        trayData = data
    }

    private func editTray(_ change: (inout PenTray) throws -> Void) {
        do {
            try saveTray(change)
            activatePen()
        } catch { library.message = error.localizedDescription }
    }

    @StateObject private var viewport = ViewportHandle()
    @State private var tools = EditorTools(.writing(nil))
    @State private var restoredTools = false
    @State private var pencilPalette: PencilPalette?
    private enum PencilPalette: String, Identifiable {
        case colors, attributes, tools
        var id: String { rawValue }
    }
    private var isWritingTool: Bool { if case .writing = tools.current { return true }; return false }
    private var layersMode: Bool { tools.current == .layers }
    @State private var layerSelection: LayerSelection?
    @AppStorage("shape.ruler.degrees") private var rulerDegrees = 0.0
    private var shapeKind: ShapeKind? {
        if tools.current == .ruler { return .line }
        if case .shape(let kind) = tools.current { return kind }
        return nil
    }
    @State private var selectedShape: ShapeSelection?
    @State private var scalingShape = false
    private var imageMode: Bool { tools.current == .image }
    @State private var imageImport: ImagePlacement?
    @State private var imageSelection: ImageSelection?
    @State private var savingImageScale = false
    private var textMode: Bool { tools.current == .text }
    private var cursorMode: Bool { tools.current == .cursor }
    private var partial: Bool { tools.current == .partialEraser }
    private var selecting: Bool { tools.current == .lasso }
    private var erases: Bool { tools.current == .eraser }
    @State private var showSaving = false
    @State private var settings = false
    @State private var pinnedPages = false
    private func setPageRail(_ pinned: Bool) {
        pinnedPages = pinned
        library.pinnedPageRail = pinned
    }
    @State private var editorWidth: CGFloat = 0
    private var canPinPages: Bool { editorWidth >= 600 }
    private var railVisible: Bool { pinnedPages && canPinPages && !focusedCanvas }
    @State private var navigationStart: NotebookNavigationRequest?
    @State private var requestedBookmark:ReadingPosition?
    @State private var audioPanel = false
    @State private var editingToolsBeforeReading:EditorTools?
    @State private var sharing = false
    @State private var shareSelection:[UUID]?
    @State private var pdfSearch = ReadingSearchIndex()
    private struct SearchPreparation:Equatable {
        let document:UUID
        let generation,attempt:Int
        let allowed,encrypted:Bool
        let root:URL?
    }
    @State private var searchQuery = ""
    @State private var searchReturn = SearchReturnState()
    @State private var libraryResult:LibraryModel.SearchOrigin?
    @State private var returningToResults = false
    @State private var searchMatch: (UUID,[PageBox])?
    @State private var requestedSearch: (UUID,[PageBox])?
    @State private var addOptions = false
    @State private var chooseExternalOnDismiss = false
    @State private var chooseTemplatesOnDismiss = false
    @State private var templateShelf = false
    @State private var pageGrid = false
    @State private var pendingInsertion:UUID?
    @State private var actionPage: UUID?
    @State private var customRotation = ""
    @State private var editingLink: PageObjectTarget?
    @State private var rotationTarget: PageObjectTarget?
    @State private var importingPages = false
    @State private var insertionSide = InsertionSide.after
    @State private var preparingPDF = false
    private struct InsertPreview:Identifiable {
        let file:PreparedPDF
        let document:UUID
        let page:UUID
        let side:InsertionSide
        var id:UUID { file.id }
    }
    @State private var preview: InsertPreview?
    private func prepareExternalPDF(_ url:URL,at anchor:UUID,side:InsertionSide,retaining file:DroppedLibraryFile? = nil) {
        guard !preparingPDF,preview == nil,!readOnly,!library.working else { return }
        let document = note.id
        preparingPDF = true
        Task {
            defer { preparingPDF = false; withExtendedLifetime(file) {} }
            do {
                let source = try await library.withPDFPasswords { try await ExternalSelection.prepare(url) }
                guard library.active?.id == document,library.active?.pages.contains(where:{ $0.id == anchor }) == true else {
                    throw NoteError.invalid(String(localized: "插页位置已改变，请重新选择目标页"))
                }
                let target = InsertPreview(file:source,document:document,page:anchor,side:side)
                if file != nil,source.pages.count == 1 {
                    try await insertExternalPages([0],at:target)
                } else { preview = target }
            } catch is CancellationError { return } catch { library.message = error.localizedDescription }
        }
    }
    private func insertExternalPages(_ indices:[Int],at target:InsertPreview) async throws {
        guard library.active?.id == target.document, !readOnly else { throw NoteError.invalid(String(localized: "当前笔记本已改变或只读")) }
        let command = PageCommand.insertPDF(relativeTo:target.page,side:target.side,hash:target.file.hash,indices:indices)
        guard await library.editPages(command,external:target.file) else {
            let reason = library.message ?? String(localized: "编辑器忙，请稍后重试")
            library.message = nil
            throw NoteError.invalid(reason)
        }
    }
    @AppStorage private var playerX:Double
    @AppStorage private var playerY:Double
    @GestureState private var pageDockTranslation:CGFloat = 0
    @AppStorage private var pageDockRight:Bool
    @AppStorage(ReaderPreferences.leftHanded) private var leftHanded = false
    @AppStorage private var horizontal:PageAxisAlignment
    @AppStorage private var vertical:PageAxisAlignment
    @AppStorage private var scrollAxis:ReaderScrollAxis
    @AppStorage private var spread:PageSpread
    @AppStorage private var singlePage:Bool
    @SceneStorage("workspace.readOnly") private var prefersReadOnly = false
    @AppStorage(ReaderPreferences.nightPaper) private var nightReading = false
    private var activeSpread:PageSpread { singlePage ? spread : .individual }
    private var darkPaper: Bool { readOnly && nightReading }
    private var readOnly: Bool { prefersReadOnly || !library.permissions.editable }
    @Environment(\.openURL) private var openURL
    @State private var externalLink: URL?
    @State private var linkRequest: UUID?
    @State private var passage: SourceTextReader.Passage?
    @State private var passagePage:NotePage?
    private var markerCanSelectText:Bool { isMarker && isWritingTool && !readOnly && library.permissions.copy && library.permissions.editable }
    @State private var highlightTask:Task<Void,Never>?
    @State private var passageRequest: UUID?
    @State private var passageStatus = ""
    @State private var markerNotice: String?
    @State private var requestedOutline: NotebookHeading?
    @State private var jumpSheet = false
    @State private var requestedPage: UUID?
    @State private var selectingReadingRegion = false
    @State private var pageNumber = ""
    @State private var shareRequest: NotebookShareRequest?
    @Environment(\.scenePhase) private var phase

    private var page: NotePage { note.pages[min(library.index,note.pages.count-1)] }

    private func activatePen() {
        choose(tray.selectedID.map { .writing($0) } ?? .lasso)
    }

    private func choose(_ next: EditorTool) {
        if next != .layers { layerSelection = nil }
        if next != .pdfSelection, tools.current == .pdfSelection {
            passageRequest = nil; passage = nil; passagePage = nil; passageStatus = ""; markerNotice = nil
            viewport.view?.clearSearch()
        }
        if case .writing(let id) = next {
            guard let available = tray.pens.first(where:{ $0.id == id }) ?? tray.selected else {
                tools.choose(.lasso)
                pencilPalette = nil
                return
            }
            if available.id != tray.selectedID {
                do { try saveTray { try $0.select(available.id) } }
                catch { library.message = error.localizedDescription; return }
            }
            tools.choose(.writing(available.id))
        } else { tools.choose(next) }
        if next == .eraser || next == .partialEraser { prefersPartialEraser = next == .partialEraser }
        pencilPalette = nil
    }

    private func toggle(_ next: EditorTool) {
        if tools.current == next { activatePen() } else { choose(next) }
    }

    private func addPen(_ kind: BrushKind?) {
        editTray { try $0.append(brush:Brush.toolbarDefault(kind),color:kind == .highlighter ? .yellow : .graphite) }
    }

    private func changeNib(_ kind: BrushKind?) {
        guard let pen = tray.selected, pen.brush.kind != kind else { return }
        let brush = Brush.toolbarDefault(kind)
        editTray { try $0.edit(pen.id,brush:brush,color:pen.color) }
    }


    private func pencilAction(_ action: UIPencilPreferredAction) {
        guard !readOnly, !library.working, library.unsaved == 0, viewport.view?.hasInlineTextDraft != true, imageImport == nil, preview == nil,
              navigationStart == nil, !sharing, !tabsOpen, !audioPanel, !settings, !favoriteSheet, colorTarget == nil, rotationTarget == nil, editingLink == nil, elementShelf == nil, layerSelection == nil, imageSelection == nil, selectedShape == nil,
              !jumpSheet, !addOptions, !templateShelf, !pageGrid, !importingPages else { return }
        switch action {
        case .switchEraser: choose(erases || partial ? tools.beforeErasing : preferredEraser)
        case .switchPrevious: choose(tools.previous)
        case .showColorPalette: pencilPalette = pencilPalette == .colors ? nil : .colors
        case .showInkAttributes: pencilPalette = pencilPalette == .attributes ? nil : .attributes
        case .showContextualPalette: pencilPalette = pencilPalette == .tools ? nil : .tools
        default: break
        }
    }

    private func setWritingWidth(_ width: Double) {
        guard let pen = tray.selected else { return }
        var updated = pen.brush
        updated.width = width
        do { try saveTray { try $0.edit(pen.id,brush:updated,color:pen.color) } }
        catch { library.message = error.localizedDescription }
    }

    @ViewBuilder private var penChoices: some View {
        ForEach(tray.pens) { pen in
            Button(nibTitle(pen.brush.kind)+" · "+pen.color.title+" · "+pen.brush.width.formatted()+" pt") {
                choose(.writing(pen.id))
            }
        }
    }
    private func applyWritingColor(_ color:InkColor,to target:ToolbarPen) {
        editTray { tray in
            guard let pen = tray.selected, pen.id == target.id, pen.color == target.color else {
                throw NoteError.invalid(String(localized:"当前笔已改变，请重新选色"))
            }
            try tray.edit(pen.id,brush:pen.brush,color:color)
        }
    }

    private func editPenColor(_ pen:ToolbarPen) -> some View {
        SystemColorPicker(title:String(localized:"笔颜色"),initial:UIColor(cgColor:pen.color.fillColor),
                          finish:{ picked in
            colorTarget = nil
            guard let picked else { return }
            let rgba = packedRGBA(picked)
            guard rgba != packedRGBA(pen.color.fillColor) else { return }
            let color = InkColor.presets.first(where:{ packedRGBA($0.fillColor) == rgba })
                ?? .rgb(UInt8(rgba >> 24),UInt8((rgba >> 16) & 255),UInt8((rgba >> 8) & 255))
            applyWritingColor(color,to:pen)
        })
    }

    private var widthChoices: some View {
        PenWidthPicker(width:writingBrush.width,marker:isMarker,commit:setWritingWidth) {
            stylesOpen = false
            pencilPalette = nil
        }
    }

    private func useFavorite(_ favorite: BrushFavorite) throws {
        try saveTray { tray in
            if let pen = tray.selected { try tray.edit(pen.id,brush:favorite.brush.forNewWriting,color:favorite.color) }
            else { try tray.append(brush:favorite.brush.forNewWriting,color:favorite.color) }
        }
        activatePen()
        favoriteSheet = false
    }

    private func selectionBar() -> some View {
        let inkOnly = viewport.selection.allSatisfy { $0.kind == .ink }
        let selectedPage = viewport.view?.objectSelection?.page ?? page.id
        let locked = viewport.view?.lockedObjects(on:selectedPage) ?? []
        let hasLocked = !locked.isDisjoint(with:viewport.selection)
        let allLocked = !viewport.selection.isEmpty && Set(viewport.selection).isSubset(of:locked)
        return HStack(spacing:0) {
            Button(inkOnly ? String(localized: "复制笔迹") : String(localized: "复制对象"),systemImage:"document.on.document") {
                guard let selection = viewport.view?.objectSelection else { return }
                Task { _ = await library.copyObjects(page:selection.page,refs:selection.refs) }
            }.frame(minWidth:44,minHeight:44).disabled(viewport.selection.isEmpty || !library.permissions.copy)
            if inkOnly && !hasLocked && viewport.selection.count == 1 {
                Button("识别为形状",systemImage:"wand.and.stars") {
                    guard let selection = viewport.view?.objectSelection, let stroke = selection.refs.first else { return }
                    Task { await library.editPages(.recognizeShape(page:selection.page,stroke:stroke.id)) }
                }.frame(minWidth:44,minHeight:44)
            }
            Menu("选区属性",systemImage:"slider.horizontal.3") {
                Button("本页图层",systemImage:"square.3.layers.3d",action:toggleLayerPanel)
                if viewport.selection.count == 1 {
                    Button("编辑对象链接",systemImage:"link") {
                        guard let selection = viewport.view?.objectSelection else { return }
                        editingLink = PageObjectTarget(page:selection.page,refs:selection.refs)
                    }.disabled(hasLocked)
                }
                Button(allLocked ? String(localized: "解锁选区") : String(localized: "锁定选区"),systemImage:allLocked ? "lock.open" : "lock") {
                    guard let selection = viewport.view?.objectSelection else { return }
                    Task { await library.editPages(.setLocked(page:selection.page,refs:selection.refs,locked:!allLocked)) }
                }
                Button("收藏选区",systemImage:"star.square.on.square") {
                    guard let selection = viewport.view?.objectSelection else { return }
                    elementShelf = PageObjectTarget(page:selection.page,refs:selection.refs)
                }.disabled(!library.permissions.copy)
            }
            if library.mixedClipboard != nil {
                Button("粘贴到本页",systemImage:"document.on.clipboard") {
                    let destination = page.id
                    guard let clip = library.mixedClipboard else { return }
                    let command: PageCommand = clip == library.inkClipboard
                        ? .pasteInk(page:destination,token:clip.token)
                        : .pasteObjects(page:destination,token:clip.token)
                    Task { await library.editPages(command) }
                }.frame(minWidth:44,minHeight:44)
            }
            Menu("旋转选区",systemImage:"rotate.right") {
                ForEach([-90,-45,-15,15,45,90,180],id:\.self) { degrees in
                    Button("\(degrees)°") {
                        guard let selection = viewport.view?.objectSelection else { return }
                        Task { await library.editPages(.rotateObjects(page:selection.page,refs:selection.refs,degrees:Double(degrees))) }
                    }
                }
                Button("自定角度…") {
                    guard let selection = viewport.view?.objectSelection else { return }
                    customRotation = ""
                    rotationTarget = PageObjectTarget(page:selection.page,refs:selection.refs)
                }
            }.frame(minWidth:44,minHeight:44).disabled(viewport.selection.isEmpty || hasLocked)
            if viewport.selection.contains(where:{ $0.kind != .image }) {
                Button(inkOnly ? String(localized: "笔迹改色") : String(localized: "对象改色"),systemImage:"paintpalette") { selectionColorsOpen.toggle() }
                    .frame(minWidth:44,minHeight:44).disabled(hasLocked)
                    .popover(isPresented:$selectionColorsOpen) {
                        selectionColorStrip.padding(4).presentationCompactAdaptation(.popover)
                    }
            }
            Button(inkOnly ? String(localized: "删除笔迹") : String(localized: "删除对象"),systemImage:"trash",role:.destructive) {
                guard let selection = viewport.view?.objectSelection else { return }
                let command: PageCommand = selection.refs.allSatisfy { $0.kind == .ink }
                    ? .deleteInk(page:selection.page,ids:selection.refs.map(\.id))
                    : .deleteObjects(page:selection.page,refs:selection.refs)
                Task { await library.editPages(command) }
            }.frame(minWidth:44,minHeight:44).disabled(viewport.selection.isEmpty || hasLocked)
        }
        .labelStyle(SelectionActionLabel())
        .disabled(library.working)
    }

    private var canvas: some View {
        CanvasHost(openNotebook:openNotebookPicker,inspectedPage:layerSelection?.page,inspectedRef:layerSelection?.hit,pageDockAtRight:pageDockRight,writingLens:writingLens && !readOnly && isWritingTool,closeWritingLens:{ writingLens = false },note: note, generation:generation, brush: writingBrush, writingColor:currentColor, eraserRadius:eraserRadius, erases: erases, selecting:selecting, partial:partial, textMode:textMode,textDefaults:textToolDefaults,imageMode:imageMode,shapeKind:shapeKind,rulerDegrees:tools.current == .ruler ? rulerDegrees : nil,layersMode:layersMode,axis:scrollAxis,horizontal:singlePage ? horizontal : .center,vertical:singlePage ? vertical : .center,singlePage:singlePage,spread:activeSpread,readOnly:readOnly,cursorMode:cursorMode,regionSelection:selectingReadingRegion,passageColor:markerCanSelectText && !selectingReadingRegion ? currentColor : nil,pdfSelection:selectingReadingRegion || tools.current == .pdfSelection,selectPDF:{ id,start,end,preview in
                       if selectingReadingRegion {
                           guard let end,let view = viewport.view,let before = view.position,view.fitRegion(on:id,from:start,to:end) else { return }
                           if library.readingOrigins.last?.action != .region {
                               library.recordOrigin(.init(document:note.id,anchor:before,action:.region),after:library.readingOrigins)
                           }
                           selectingReadingRegion = false
                       } else if tools.current == .pdfSelection || markerCanSelectText { selectPassage(on:id,from:start,to:end,displayed:preview,automatic:markerCanSelectText) }
                       else if readOnly { followLink(on:id,at:start) }
                   },
                   fingerWriting:!readOnly && fingerWriting && (tools.current == .writing(tray.selectedID) || erases), pencilAction:pencilAction, pickLayer:{ layerSelection = LayerSelection(page:$0,objects:$1,hit:$2,locks:viewport.view?.lockedObjects(on:$0) ?? []) },tapShape:{ selectedShape = ShapeSelection(page:$0,shape:$1) },
                   tapImage:{ page,object,point in
                       if let object { imageSelection = ImageSelection(page:page,object:object) }
                       else { imageImport = ImagePlacement(page:page,point:point) }
                   },dropImage:{ page,source,point in
                       Task { await insertImage(source,on:page,at:point) }
                   },
                   url: note.sourceHash.flatMap { library.store?.asset($0) }, handle: viewport,
                   failure: { library.message = $0 }, commit: { page,stroke in library.addStroke(page,stroke,in:note.id) })
            .allowsHitTesting(!library.working || (library.savingEraser && (erases || partial)))
    }

    private var viewControls: ReaderViewControls {
        ReaderViewControls(axis:$scrollAxis,singlePage:$singlePage,spread:$spread,nightPaper:readOnly ? $nightReading : nil,horizontal:$horizontal,vertical:$vertical,
            search:{ openNavigator(.search) },openTab:openNotebookPicker,closeTab:{ Task { await library.closeTab(note.id) } },
            undo:{ Task { await library.editPages(.undo) } },redo:{ Task { await library.editPages(.redo) } },
            pageLayers:readOnly ? nil : toggleLayerPanel,
            selectRegion:readOnly ? { selectingReadingRegion = true } : nil,
            fitWidth:{ viewport.view?.fitCurrentPage(entire:false) },fitHeight:{ viewport.view?.fitCurrentPageToHeight() },fitPage:{ viewport.view?.fitCurrentPage(entire:true) },
            focus:$focusedCanvas,reading:library.permissions.editable ? Binding(get:{ readOnly },set:{ if $0 != readOnly { switchReadingMode() } }) : nil,pageDockRight:$pageDockRight,leftHanded:$leftHanded,canSearch:library.permissions.copy,canUndo:!readOnly && library.canUndoEdit,canRedo:!readOnly && library.canRedoEdit)
    }

    private func openNotebookPicker() {
        focusedCanvas = false
        tabsOpen = true
    }

    private func openNavigator(_ tab: NavigatorTab, returning:Bool = false) {
        returningToResults = returning || (tab == .search && searchMatch != nil && searchReturn.matchID != nil)
        let anchor = viewport.view?.position ?? ReadingPosition(pageID:page.id,
            point:Point(page.mapping.width/2,0),alignment:Point(0.5,0),zoom:1)
        navigationStart = NotebookNavigationRequest(tab:tab,anchor:anchor)
    }

    private func layerPanel(_ selection:LayerSelection) -> some View {
        LayerPanel(selection:selection,select:{ layerSelection?.hit = $0 },close:{ layerSelection = nil })
    }

    private func toggleLayerPanel() {
        if layerSelection != nil { activatePen(); return }
        choose(.layers)
        listPageObjects()
    }

    private func listPageObjects() {
        let destination = page.id
        Task {
            guard let store = library.store else { return }
            do {
                let content = try await store.pageContent(on:destination)
                guard library.active?.id == note.id, page.id == destination, layersMode else { return }
                layerSelection = LayerSelection(page:destination,objects:content.objects,hit:nil,locks:content.lockedRefs)
            } catch { library.message = error.localizedDescription }
        }
    }

    private func finishNavigation() {
        defer { requestedBookmark = nil; requestedOutline = nil; requestedSearch = nil }
        if let position = requestedBookmark, let view = viewport.view,
           note.pages.contains(where:{ $0.id == position.pageID }), let before = view.position, before != position {
            view.navigate(to:position)
            if view.position != before { library.recordOrigin(.init(document:note.id,anchor:before,action:.bookmark),after:library.readingOrigins) }
        }
        if let item = requestedOutline, let id = item.pageID, let view = viewport.view,
           note.pages.contains(where:{ $0.id == id }), let before = view.position {
            if let target = note.pages.first(where:{ $0.id == id }), let point = item.position(on:target), let current = view.position {
                view.navigate(to:ReadingPosition(pageID:id,point:point,alignment:Point(0.5,0.5),zoom:current.zoom))
            } else { view.selectThumbnail(id) }
            if view.position != before { library.recordOrigin(.init(document:note.id,anchor:before,action:.outline),after:library.readingOrigins) }
        }
        if let hit = requestedSearch {
            if tools.current == .pdfSelection { activatePen() }
            libraryResult = nil
            searchMatch = hit
            viewport.view?.revealSearch(on:hit.0,boxes:hit.1)
        }
    }

    @ViewBuilder private func navigationContent(_ navigatorTab:NavigatorTab,anchor:ReadingPosition) -> some View {
        switch navigatorTab {
        case .bookmarks:
            ReadingBookmarksPanel(library:library,anchor:anchor) { requestedBookmark = $0; navigationStart = nil }
        case .outline:
            if let store = library.store {
                OutlinePanel(note:note,index:library.index,anchor:anchor,editable:!readOnly,library:library,asset:{ store.asset($0) }) { requestedOutline = $0; navigationStart = nil }
            }
        case .search:
            if let store = library.store {
                PDFSearchPanel(document:note,store:store,pdf:pdfSearch,query:$searchQuery,resume:$searchReturn,returning:returningToResults,root:library.permissions.encrypted ? nil : store.root,close:{ navigationStart = nil }) { hit,boxes in
                    requestedSearch = (hit.pageID,boxes); navigationStart = nil
                }
            }
        }
    }

    private var historyButtons: some View {
        HStack(spacing:0) {
            EditorIcon(title:String(localized: "撤销"),symbol:"arrow.uturn.backward") { Task { await library.editPages(.undo) } }
                .disabled(!library.canUndoEdit)
            EditorIcon(title:String(localized: "重做"),symbol:"arrow.uturn.forward") { Task { await library.editPages(.redo) } }
                .disabled(!library.canRedoEdit)
        }.disabled(library.working)
    }

    private var colorStrip:some View {
        HStack(spacing:6) {
            VStack(spacing:0) {
                ForEach([InkColor.presets,InkColor.extraSwatches],id:\.self) { colors in
                    colorSwatches(palette:colors,colors:[currentColor],label:{ String(localized:"切换为")+$0.title }) { color in
                        guard let pen = tray.selected else { return }
                        stylesOpen = false
                        pencilPalette = nil
                        applyWritingColor(color,to:pen)
                    }
                }
            }
            Divider().frame(height:64)
            Button {
                guard let pen = tray.selected else { return }
                stylesOpen = false
                pencilPalette = nil
                DispatchQueue.main.async { colorTarget = pen }
            } label: {
                VStack(spacing:6) {
                    Circle().fill(Color(cgColor:currentColor.fillColor))
                        .frame(width:26,height:26)
                        .overlay { Circle().strokeBorder(.background,lineWidth:2) }
                        .padding(2)
                        .overlay { Circle().stroke(AngularGradient(colors:[.red,.orange,.yellow,.green,.cyan,.blue,.purple,.red],
                                                                  center:.center),lineWidth:3) }
                    Text(currentColor.isCustom ? currentColor.rawValue : String(localized:"自定"))
                        .font(.caption.monospaced()).lineLimit(1).minimumScaleFactor(0.8)
                }.frame(width:62,height:78).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("custom-pen-color")
            .accessibilityLabel("自定义颜色…")
            .accessibilityValue(currentColor.title)
        }.disabled(tray.selected == nil)
    }

    @State private var selectionColorsOpen = false
    private var selectionColorStrip:some View {
        colorSwatches(colors:viewport.selectionColors,label:{ String(localized: "将选区改为")+$0.title },apply:{ color in
            guard let view = viewport.view,let selection = view.objectSelection,
                  view.lockedObjects(on:selection.page).isDisjoint(with:selection.refs) else { return }
            selectionColorsOpen = false
            let command:PageCommand = selection.refs.allSatisfy { $0.kind == .ink }
                ? .recolorInk(page:selection.page,ids:selection.refs.map(\.id),color:color)
                : .recolorObjects(page:selection.page,refs:selection.refs,color:color)
            Task { await library.editPages(command) }
        })
    }

    private func colorSwatches(palette:[InkColor] = InkColor.presets,colors:Set<InkColor>,label:@escaping (InkColor)->String,apply:@escaping (InkColor)->Void) -> some View {
        HStack(spacing:0) {
            ForEach(palette,id:\.self) { color in
                Button { apply(color) } label: {
                    InkColorSwatch(color:color,selected:colors.contains(color),mixed:colors.count>1)
                }.accessibilityLabel(label(color))
                    .accessibilityIdentifier("ink-swatch-"+color.rawValue)
                    .accessibilityAddTraits(colors == [color] ? .isSelected : [])
                    .accessibilityValue(colors.contains(color) ? (colors.count>1 ? String(localized: "部分选中") : String(localized: "已选")) : String(localized: "未选"))
            }
        }.buttonStyle(.plain)
    }

    private var brushSettingsPanel:some View {
        VStack(alignment: .leading) {
            Text("笔刷设置").font(.title2.bold())
            ForEach(Self.controls, id: \.name) { control in
                HStack {
                    Text(control.name).frame(width: 65, alignment: .leading)
                    Slider(value: Binding(get: { brush[keyPath: control.key] },
                                          set: { brush[keyPath: control.key] = $0 }), in: control.range)
                    Text(brush[keyPath: control.key], format: .number.precision(.fractionLength(2)))
                        .font(.caption.monospacedDigit()).frame(width: 38)
                }
            }
            Button("保存笔刷预设") {
                do {
                    guard let pen = tray.selected else { throw NoteError.invalid(String(localized: "请先添加一支笔")) }
                    try saveTray { try $0.edit(pen.id,brush:brush,color:pen.color) }
                    settings = false; stylesOpen = false
                }
                catch { library.message = error.localizedDescription }
            }
        }.padding().frame(minWidth: 310)
    }

    private var nibPanel: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:4) {
                ForEach(penKinds, id: \.self) { kind in
                    let name = nibTitle(kind)
                    Button {
                        changeNib(kind)
                        stylesOpen = false
                    } label: {
                        VStack(spacing:3) {
                            nibGlyph(kind, selected: selectedKind == kind)
                            Text(name).font(.caption2)
                        }.frame(minWidth:44,minHeight:48).contentShape(Rectangle())
                    }.accessibilityLabel(kind == nil ? String(localized: "使用当前硬笔") : String(localized: "使用")+name)
                     .accessibilityAddTraits(selectedKind == kind ? .isSelected : [])
                }
            }
            Divider()
            colorStrip
            widthChoices
            if let pen = tray.selected, pen.brush.kind == .fountain || pen.brush.kind == .highlighter {
                HStack {
                    Text("稳定度")
                    Slider(value:Binding(get:{ tray.selected?.brush.smoothing ?? pen.brush.smoothing },set:{ strength in
                        var updated = pen.brush
                        updated.smoothing = strength
                        do { try saveTray { try $0.edit(pen.id,brush:updated,color:pen.color) } }
                        catch { library.message = error.localizedDescription }
                    }),in:0...1,step:0.01)
                    .accessibilityLabel(isMarker ? String(localized: "荧光笔稳定度") : String(localized: "钢笔稳定度"))
                    Text(pen.brush.smoothing,format:.percent.precision(.fractionLength(0)))
                        .monospacedDigit().frame(minWidth:42,alignment:.trailing)
                }
            }
            if let pen = tray.selected, isMarker {
                Toggle("自动拉直",isOn:Binding(get:{ pen.brush.markerAutoStraight == true },set:{ enabled in
                    let updated = pen.brush.settingMarkerStraight(enabled)
                    do { try saveTray { try $0.edit(pen.id,brush:updated,color:pen.color) } }
                    catch { library.message = error.localizedDescription }
                })).frame(minHeight:44)

            }
            Divider()
            Button {
                fingerWriting.toggle()
                stylesOpen = false
            } label: {
                HStack {
                    Label("单指书写",systemImage:"hand.draw")
                    Spacer()
                    Image(systemName:fingerWriting ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(fingerWriting ? Color.primary : .secondary)
                }.frame(minHeight:44).contentShape(Rectangle())
            }.accessibilityValue(fingerWriting ? "1" : "0")
            if let pen = tray.selected {
                HStack {
                    Button {
                        stylesOpen = false
                        editTray { try $0.duplicate(pen.id) }
                    } label: { Label("复制这支笔",systemImage:"plus.square.on.square").frame(minHeight:44).contentShape(Rectangle()) }
                    Spacer()
                    Button(role:.destructive) {
                        stylesOpen = false
                        editTray { $0.remove(pen.id) }
                    } label: { Label("移除这支笔",systemImage:"minus.circle").frame(minHeight:44).contentShape(Rectangle()) }
                }.frame(minHeight:44)
            }
            Button { stylesOpen = false; writingLens.toggle() } label: {
                Label(writingLens ? String(localized: "关闭书写放大窗") : String(localized: "书写放大窗"),systemImage:"plus.magnifyingglass")
                    .frame(maxWidth:.infinity,minHeight:44,alignment:.leading).contentShape(Rectangle())
            }
            Button { stylesOpen = false; favoriteSheet = true } label: { Label("常用笔刷…",systemImage:"star").frame(maxWidth:.infinity,minHeight:44,alignment:.leading).contentShape(Rectangle()) }
            Button {
                brush = writingBrush
                settings = true
            } label: {
                Label("笔刷设置",systemImage:"slider.horizontal.3").font(.subheadline)
                    .frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
            }
        }.buttonStyle(.plain).padding(16).presentationCompactAdaptation(.popover)
    }

    private let penKinds: [BrushKind?] = [nil, .ballpoint, .fountain, .highlighter, .pencil, .brushPen]

    private func nibTitle(_ kind: BrushKind?) -> String {
        switch kind {
        case nil: String(localized: "硬笔")
        case .ballpoint: String(localized: "圆珠笔")
        case .fountain: String(localized: "钢笔")
        case .brushPen: String(localized: "毛笔")
        case .pencil: String(localized: "铅笔")
        case .highlighter: String(localized: "荧光笔")
        }
    }

    private func nibGlyph(_ kind: BrushKind?, selected: Bool, color: InkColor? = nil, width: Double? = nil) -> some View {
        let tint = color ?? currentColor
        return WritingNibGlyph(kind:kind,selected:selected,ink:tint == .graphite ? Color(uiColor:.label) : Color(cgColor:tint.fillColor),width:width)
    }

    private func penButton(_ pen: ToolbarPen) -> some View {
        let active = tools.current == .writing(pen.id)
        return Button {
            if active { settings = false; stylesOpen = true }
            else { choose(.writing(pen.id)) }
        } label: { nibGlyph(pen.brush.kind,selected:active,color:pen.color,width:pen.brush.width) }
        .accessibilityIdentifier("pen-slot-"+pen.id.uuidString)
        .accessibilityLabel(nibTitle(pen.brush.kind))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityHint("再点可调整、复制或移除这支笔")
        .accessibilityValue("\(pen.color.title) · \(pen.brush.width.formatted()) pt")
        .help(nibTitle(pen.brush.kind))
        .popover(isPresented:Binding(get:{ stylesOpen && tray.selectedID == pen.id },set:{ if !$0 && tray.selectedID == pen.id { stylesOpen = false; settings = false } })) {
            if settings { brushSettingsPanel } else { nibPanel }
        }
    }

    private func penRow(capacity:Int,side:Bool) -> some View {
        let stack = side ? AnyLayout(VStackLayout(spacing:0)) : AnyLayout(HStackLayout(spacing:0))
        return stack {
            if tray.pens.count <= capacity {
                ForEach(tray.pens) { pen in penButton(pen) }
            } else {
                ScrollViewReader { proxy in
                    ScrollView(side ? .vertical : .horizontal) {
                        stack { ForEach(tray.pens) { pen in penButton(pen).id(pen.id) } }
                    }.scrollIndicators(.hidden)
                     .frame(width:side ? 44 : CGFloat(capacity)*44,height:side ? CGFloat(capacity)*44 : 44)
                     .onChange(of:tray.selectedID,initial:true) { _, id in
                         if let id { proxy.scrollTo(id) }
                     }
                }
            }
            Menu {
                ForEach(penKinds,id:\.self) { kind in
                    Button(String(localized: "添加")+nibTitle(kind)) { addPen(kind) }
                }
                Button("常用笔刷…",systemImage:"star") { favoriteSheet = true }
            } label: { EditorGlyph(symbol:"plus") }
              .accessibilityLabel("添加笔")
        }
    }

    private var preferredEraser: EditorTool { prefersPartialEraser ? .partialEraser : .eraser }

    private var eraserModes: some View {
        HStack(spacing:2) {
            ForEach([false, true], id: \.self) { segment in
                Button {
                    choose(segment ? .partialEraser : .eraser)
                    eraserOptionsOpen = false
                } label: {
                    Label(segment ? String(localized: "局部") : String(localized: "整笔"), systemImage:segment ? "eraser.line.dashed" : "eraser")
                        .font(.subheadline).padding(.horizontal,8).frame(minHeight:44)
                        .fontWeight(segment == partial ? .semibold : .regular)
                        .toolSelection(segment == partial)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(segment ? String(localized: "切换为局部擦除") : String(localized: "切换为整笔擦除"))
                .accessibilityAddTraits(segment == partial ? .isSelected : [])
            }
        }.buttonStyle(.plain)
    }

    private var eraserButton:some View {
        EditorIcon(title:prefersPartialEraser ? String(localized: "局部橡皮") : String(localized: "整笔橡皮"),
                   symbol:prefersPartialEraser ? "eraser.line.dashed" : "eraser",selected:erases || partial) {
            if erases || partial { eraserOptionsOpen = true }
            else { choose(preferredEraser) }
        }
        .accessibilityIdentifier("workspace-eraser")
        .popover(isPresented:$eraserOptionsOpen) {
            VStack(spacing:6) {
                eraserModes
                HStack(spacing:2) {
                    ForEach([3.0,6.0,12.0],id:\.self) { radius in
                        Button {
                            eraserRadius = radius
                            eraserOptionsOpen = false
                        } label: {
                            Circle().fill(Color(uiColor:.label).opacity(eraserRadius == radius ? 1 : 0.55))
                                .frame(width:2*radius,height:2*radius)
                                .frame(width:44,height:44)
                                .toolSelection(eraserRadius == radius)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(String(localized: "擦除直径 ")+String(Int(2*radius))+String(localized: " 点"))
                        .accessibilityAddTraits(eraserRadius == radius ? .isSelected : [])
                    }
                }
            }.buttonStyle(.plain).padding(8).presentationCompactAdaptation(.popover)
        }
    }

    private var shapeTools: some View {
        Menu {
            Button("尺规",systemImage:"ruler") { choose(.ruler) }
            ForEach(ShapeKind.allCases,id:\.self) { kind in
                Button(kind.title,systemImage:kind == .line ? "line.diagonal" : kind == .rectangle ? "rectangle" : "circle") { choose(.shape(kind)) }
            }
        } label: { EditorGlyph(symbol:tools.current == .ruler ? "ruler" : "square.on.circle",selected:shapeKind != nil) }
        .accessibilityLabel("形状工具").accessibilityValue(tools.current == .ruler ? String(localized: "尺规") : shapeKind?.title ?? String(localized: "未选"))
    }

    private func toolDock(length:CGFloat,side:Bool) -> some View {
        let expanded = length >= (side ? 420 : 550)
        let stack = side ? AnyLayout(VStackLayout(spacing:0)) : AnyLayout(HStackLayout(spacing:0))
        let capacity = side ? max(1,min(5,Int((length-20)/44)-(expanded ? 6 : 4))) :
            (length >= 1300 ? 5 : length >= 740 ? 4 : length >= 550 ? 3 : 2)
        return EditorGlassGroup {
            stack {
                penRow(capacity:capacity,side:side)
                eraserButton
                EditorIcon(title:String(localized: "光标选字"),symbol:"cursorarrow",selected:cursorMode) { toggle(.cursor) }
                EditorIcon(title:String(localized: "套索"),symbol:"lasso",selected:selecting) { toggle(.lasso) }
                if expanded {
                    if side { Divider().frame(width:21).padding(.vertical,4) }
                    else { Divider().frame(height:21).padding(.horizontal,4) }
                    Button { toggle(.text) } label: {
                        // SF Symbols localizes textformat as “格式” in Chinese.
                        Text(verbatim:"Aa").font(.system(size:19,weight:textMode ? .semibold : .regular))
                            .frame(width:44,height:44).contentShape(Rectangle()).toolSelection(textMode)
                    }
                    .accessibilityLabel("文字框").accessibilityIdentifier("文字框")
                    .accessibilityAddTraits(textMode ? .isSelected : [])
                    .help("文字框")
                    shapeTools
                    EditorIcon(title:String(localized: "图片工具"),symbol:"photo",selected:imageMode) { toggle(.image) }
                } else {
                    Menu {
                        Button { toggle(.text) } label: {
                            Label { Text("文字框") } icon: {
                                Image(systemName:"textformat").environment(\.locale,Locale(identifier:"en"))
                            }
                        }
                        Menu("形状工具",systemImage:"square.on.circle") {
                            Button("尺规",systemImage:"ruler") { choose(.ruler) }
                            ForEach(ShapeKind.allCases,id:\.self) { kind in Button(kind.title) { choose(.shape(kind)) } }
                        }
                        Button("图片工具",systemImage:"photo") { toggle(.image) }
                    } label: { EditorGlyph(symbol:"ellipsis",selected:textMode || imageMode || shapeKind != nil) }
                    .accessibilityLabel("更多编辑工具")
                }
            }
        }.disabled(library.working)
    }
    private var navigationDock: some View {
        EditorGlassGroup {
            HStack(spacing:0) {
                EditorIcon(title:String(localized: "资料库"),symbol:"chevron.backward") { Task { await library.closeReader() } }
                    .accessibilityIdentifier(secondaryWindow ? "secondary-library-back" : "primary-library-back")
                EditorIcon(title:String(localized: "文档侧栏"),symbol:"sidebar.left",selected:navigationStart != nil && navigationStart?.tab != .search) {
                    if navigationStart != nil && navigationStart?.tab != .search { navigationStart = nil }
                    else { openNavigator(.outline) }
                }
                EditorIcon(title:systemBarVisible ? String(localized: "收起系统状态栏") : String(localized: "显示系统状态栏"),
                           symbol:"rectangle.topthird.inset.filled",selected:systemBarVisible) {
                    setSystemBarVisible?(!systemBarVisible)
                }.accessibilityIdentifier("system-status-control")
                Button { tabsOpen = true } label: {
                    EditorGlyph(symbol:"rectangle.on.rectangle")
                }.accessibilityLabel(note.title).accessibilityIdentifier("workspace-title")
                    .accessibilityValue(documentSaveStatus)
                    .popover(isPresented:$tabsOpen) {
                        WorkspaceNotebookPicker(close:{ tabsOpen = false },history:library.permissions.copy ? {
                            versionHistory = true
                        } : nil).presentationCompactAdaptation(.popover)
                            .sheet(isPresented:$versionHistory,onDismiss:{ tabsOpen = false }) {
                                NotebookVersionHistory(library:library,document:note.id,title:note.title) { id in
                                    versionHistory = false
                                    Task { await library.openEntry(id) }
                                }
                            }

                    }
            }
        }
    }

    private var commandDock: some View {
        EditorGlassGroup {
            HStack(spacing:0) {
                if library.permissions.editable {
                    let modeAction = readOnly ? String(localized: "切换到批注") : String(localized: "切换到阅读")
                    Button(action:switchReadingMode) {
                        EditorGlyph(symbol:readOnly ? "pencil.line" : "book")
                    }.accessibilityLabel(modeAction)
                     .accessibilityValue(readOnly ? String(localized: "阅读") : String(localized: "批注"))
                     .help(modeAction)
                     .disabled(library.working)
                }
                if !readOnly { historyButtons }
                EditorIcon(title:String(localized: "在当前文档中查找"),symbol:"magnifyingglass",selected:navigationStart?.tab == .search) {
                    if navigationStart?.tab == .search { navigationStart = nil } else { openNavigator(.search) }
                }.disabled(!library.permissions.copy)
                AudioQuickMenu(library:library,capture:library.audioCapture,document:note.id,page:page.id,editable:!readOnly,openList:{ audioPanel = true })
                if readOnly {
                    EditorIcon(title:nightReading ? String(localized: "切换到日间纸色") : String(localized: "切换到夜间纸色"),
                               symbol:nightReading ? "sun.max" : "moon") { nightReading.toggle() }
                }
                if readOnly && page.sourceIndex != nil && library.permissions.copy {
                    EditorIcon(title:String(localized: "选择 PDF 原文"),symbol:"text.cursor",selected:tools.current == .pdfSelection) { toggle(.pdfSelection) }
                }
                EditorIcon(title:String(localized: "导出与分享"),symbol:"square.and.arrow.up") { sharing = true }
                    .disabled(library.working || preparingPDF)
                if #unavailable(iOS 26.0) {
                    Menu { ReaderViewOptions(controls:viewControls) } label: { EditorGlyph(symbol:"rectangle.3.group") }.accessibilityLabel("视图")
                }
            }
        }
    }

    @ViewBuilder private var addPageButton: some View {
        if !readOnly {
            EditorIcon(title:String(localized:"添加页面"),symbol:"doc.badge.plus") {
                let command = PageCommand.insert(relativeTo:page.id,side:.after,template:ReaderPreferences.defaultPaper)
                Task { await library.editPages(command) }
            }
            .accessibilityIdentifier("add-page")
            .disabled(library.working || preparingPDF)
        }
    }

    private func pageControls(width:CGFloat) -> some View {
        let drag = DragGesture(minimumDistance:6,coordinateSpace:.named("page-dock-editor"))
            .updating($pageDockTranslation) { value,state,_ in state = value.translation.width }
            .onEnded { value in pageDockRight = value.location.x > width/2 }
        let jump = { pageNumber = String(library.index+1); jumpSheet = true }
        let vertical = scrollAxis == .vertical
        let layout = vertical ? AnyLayout(VStackLayout(spacing:0)) : AnyLayout(HStackLayout(spacing:0))
        return layout {
            EditorIcon(title:String(localized: "上一页"),symbol:vertical ? "chevron.up" : "chevron.left") { turn(-1) }.disabled(activeSpread.range(containing:library.index,count:note.pages.count).lowerBound == 0)
            Group {
                if vertical {
                    VStack(spacing:2) {
                        Text(String(library.index+1)).font(.subheadline.weight(.semibold))
                        Rectangle().fill(.secondary.opacity(0.4)).frame(width:18,height:1)
                        Text(String(note.pages.count)).font(.body).foregroundStyle(.secondary)
                    }
                } else {
                    HStack(alignment:.firstTextBaseline,spacing:3) {
                        Text(String(library.index+1)).fontWeight(.semibold)
                        Text("/").foregroundStyle(.secondary)
                        Text(String(note.pages.count)).foregroundStyle(.secondary)
                    }.font(.subheadline).padding(.horizontal,4)
                }
            }.monospacedDigit().fixedSize()
             .frame(minWidth:44,minHeight:44).contentShape(Rectangle())
                .gesture(drag.exclusively(before:TapGesture().onEnded { jump() }))
                .accessibilityElement(children:.ignore).accessibilityAddTraits(.isButton)
                .accessibilityAction { jump() }
                .accessibilityAction(named:String(localized: "切换停靠侧")) { pageDockRight.toggle() }
                .accessibilityHint("轻点跳页，拖动页码可将翻页栏停靠在另一侧")
                .accessibilityIdentifier("primary-page-position").accessibilityLabel("跳转到页").accessibilityValue("\(library.index+1) / \(note.pages.count)")
            EditorIcon(title:String(localized: "下一页"),symbol:vertical ? "chevron.down" : "chevron.right") { turn(1) }.disabled(activeSpread.range(containing:library.index,count:note.pages.count).upperBound == note.pages.count)
            addPageButton
            EditorIcon(title:String(localized: "页面管理"),symbol:"square.grid.3x3") { pageGrid = true }
        }
    }

    @ViewBuilder private var saveStatus: some View {
        if library.inkSaveFailed {
            Button(String(localized: "待保存 \(library.unsaved) · 重试"),systemImage:"exclamationmark.arrow.triangle.2.circlepath") { Task { await library.flush() } }
                .padding(8).floatingNavigationChrome(in:Capsule())
        } else if library.pendingFiles.contains(note.id) {
            Button("文稿文件待写入 · 重试",systemImage:"arrow.clockwise") { Task { await library.retryWorkingFile(note.id) } }
                .notebookAction(prominent:true)
        } else if showSaving && library.unsaved > 0 {
            Text(String(localized: "正在保存 \(library.unsaved) 笔")).font(.caption).padding(8).floatingNavigationChrome(in:Capsule())
        }
    }
    private var documentSaveStatus: String {
        if library.inkSaveFailed { return String(localized: "保存失败，待重试 \(library.unsaved) 笔") }
        if library.pendingFiles.contains(note.id) { return String(localized: "本机已保存，文稿文件待写入") }
        if library.unsaved > 0 { return String(localized: "正在保存 \(library.unsaved) 笔") }
        return String(localized: "已保存 \(library.currentStrokeCount) 笔")
    }

    @ViewBuilder private var contextualDock: some View {
        if selecting && viewport.selection.isEmpty {
            EditorGlassGroup {
                HStack(spacing:0) {
                    EditorIcon(title:String(localized: "元素收藏"),symbol:"star.square.on.square") { elementShelf = PageObjectTarget(page:page.id,refs:[]) }
                    if let clip = library.mixedClipboard {
                        EditorIcon(title:String(localized: "粘贴对象到本页"),symbol:"document.on.clipboard") {
                            let destination = page.id
                            Task { await library.editPages(.pasteObjects(page:destination,token:clip.token)) }
                        }
                    }
                }
            }
        }
        if layersMode && layerSelection == nil {
            EditorGlassGroup { Button("本页图层",systemImage:"square.3.layers.3d",action:listPageObjects).padding(.horizontal,12).frame(minHeight:44) }
        }
        if (searchMatch != nil || libraryResult != nil) && navigationStart?.tab != .search {
            EditorGlassGroup {
                HStack(spacing:0) {
                    if let libraryResult {
                        EditorIcon(title:String(localized: "返回资料库搜索结果"),symbol:"arrow.uturn.backward") {
                            Task { await library.closeReader(returningTo:libraryResult) }
                        }
                    } else {
                        EditorIcon(title:String(localized: "返回搜索结果"),symbol:"magnifyingglass") { openNavigator(.search,returning:true) }
                    }
                    EditorIcon(title:searchMatch == nil ? String(localized: "结束搜索") : String(localized: "清除搜索高亮"),symbol:"xmark") {
                        clearSearchResult()
                    }
                }
            }
        }
        if tools.current == .ruler {
            EditorGlassGroup {
                HStack(spacing:6) {
                    Image(systemName:"ruler")
                    Slider(value:$rulerDegrees,in:-90...90,step:1).frame(width:108).accessibilityLabel("尺规角度")
                    Menu {
                        ForEach([-90,-60,-45,-30,0,30,45,60,90],id:\.self) { angle in
                            Button("\(angle)°") { rulerDegrees = Double(angle) }
                        }
                    } label: { Text("\(Int(rulerDegrees))°").monospacedDigit().frame(minWidth:44,minHeight:44).contentShape(Rectangle()) }
                    .accessibilityLabel("常用角度")
                    EditorIcon(title:String(localized: "收起尺规"),symbol:"xmark") { activatePen() }
                }.padding(.leading,10)
            }
        }
        if tools.current == .pdfSelection {
            EditorGlassGroup {
                HStack(spacing:0) {
                    Text(passage?.text ?? (passageStatus.isEmpty ? String(localized: "点选或拖选原文") : passageStatus)).lineLimit(1)
                        .font(.caption).padding(.leading,10).frame(maxWidth:160)
                    if library.permissions.editable,let passage,let selected = passagePage {
                        EditorIcon(title:String(localized: "高亮所选文字"),symbol:"highlighter") {
                            let color = tray.pens.first(where:{ $0.brush.kind == .highlighter })?.color ?? .yellow
                            let request = passageRequest
                            Task {
                                guard await saveHighlight(passage,on:selected,color:color), passageRequest == request else { return }
                                viewport.view?.clearSearch(); self.passage = nil; passageStatus = String(localized: "已高亮")
                            }
                        }.disabled(library.working)
                    }
                    EditorIcon(title:String(localized: "复制选中文字"),symbol:"document.on.document") { if let passage { UIPasteboard.general.string = passage.text } }
                        .disabled(passage == nil)
                    EditorIcon(title:String(localized: "结束选择"),symbol:"xmark") { activatePen() }
                }
            }
        }
    }

    private func editText(_ action:InlineTextAction) { viewport.view?.editInlineText(action,allowCopy:library.permissions.copy) }
    private var textToolDefaults: InlineTextDefaults {
        let value = UInt32(truncatingIfNeeded:textToolRGBA)
        return InlineTextDefaults(fontName:textToolFont,pointSize:textToolSize,
                                  rgba:value == packedRGBA(InkColor.graphite.fillColor) ? nil : value)
    }
    private func changeTextDefaults(_ value:InlineTextDefaults) {
        if textToolFont != value.fontName { textToolFont = value.fontName }
        if textToolSize != value.pointSize { textToolSize = value.pointSize }
        let rgba = value.rgba ?? packedRGBA(InkColor.graphite.fillColor)
        if textToolRGBA != Int(rgba) { textToolRGBA = Int(rgba) }
    }

    private var editorSurface: some View {
        GeometryReader { geometry in
            canvas
                .overlay { if darkPaper { Color.white.blendMode(.difference).allowsHitTesting(false).accessibilityHidden(true) } }
                .ignoresSafeArea(.container)
                .frame(width:geometry.size.width,height:geometry.size.height)
                .overlay {
                    if selecting, !focusedCanvas, !viewport.selection.isEmpty, let bounds = viewport.selectionBounds {
                        let available = geometry.size
                        let recognize = viewport.selection.count == 1 && viewport.selection[0].kind == .ink &&
                            viewport.view?.lockedObjects(on:viewport.view?.objectSelection?.page ?? page.id).contains(viewport.selection[0]) != true
                        let count = 4 + (viewport.selection.contains(where:{ $0.kind != .image }) ? 1 : 0) + (recognize ? 1 : 0) + (library.mixedClipboard == nil ? 0 : 1)
                        let barWidth = min(max(44,available.width-20),CGFloat(count*44+8))
                        let above = bounds.minY-34
                        let y = above > 120 ? above : min(available.height-55,bounds.maxY+34)
                        EditorGlassGroup {
                            ScrollView(.horizontal) { selectionBar() }.scrollIndicators(.hidden)
                        }.frame(width:barWidth).fixedSize(horizontal:false,vertical:true)
                            .position(x:min(available.width-barWidth/2-8,max(barWidth/2+8,bounds.midX)),y:y)
                    }
                }
                .overlay {
                    if selecting,!focusedCanvas,!library.working,let view = viewport.view,
                       let selection = view.objectSelection,let bounds = view.selectionTransformBounds,
                       !bounds.intersection(CGRect(origin:.zero,size:geometry.size)).isEmpty,
                       view.lockedObjects(on:selection.page).isDisjoint(with:selection.refs) {
                        LassoResizeGrip(box:bounds,available:geometry.size,
                            preview:{ view.previewSelectionResize(page:selection.page,refs:selection.refs,factor:$0) },
                            finishPreview:{ view.endSelectionResize(page:selection.page) },
                            commit:{ factor in
                                guard view.objectSelection?.page == selection.page,view.objectSelection?.refs == selection.refs else { return }
                                let command:PageCommand = selection.refs.allSatisfy { $0.kind == .ink }
                                    ? .scaleInk(page:selection.page,ids:selection.refs.map(\.id),factor:factor)
                                    : .scaleObjects(page:selection.page,refs:selection.refs,factor:factor)
                                Task { await library.editPages(command) }
                            })
                            .id(selection.refs)
                    }
                }
                .overlay(alignment:.top) {
                    if !focusedCanvas {
                        VStack(spacing:5) {
                            EditorIslands(width:geometry.size.width,leftHanded:leftHanded,editing:scrollAxis == .vertical && !readOnly) {
                                navigationDock
                            } tools: { toolDock(length:geometry.size.width,side:false) } commands: {
                                commandDock.opacity(navigationStart?.tab == .search ? 0 : 1)
                                    .allowsHitTesting(navigationStart?.tab != .search)
                                    .accessibilityHidden(navigationStart?.tab == .search)
                            }
                            .fixedSize(horizontal:false,vertical:true).buttonStyle(.plain).padding(.horizontal,10).padding(.top,8)
                            if textMode, !readOnly {
                                EditorGlassGroup {
                                    TextToolBar(state:viewport.inlineText,defaults:textToolDefaults,
                                                allowCopy:library.permissions.copy,apply:editText,
                                                changeDefaults:changeTextDefaults,
                                                chromePresented:{ viewport.view?.setInlineTextChromePresented($0) },
                                                resumeEditing:{ viewport.view?.resumeInlineTextEditing() },
                                                done:{ Task { _ = await viewport.view?.finishInlineText() } })
                                }
                                .fixedSize(horizontal:true,vertical:true)
                                .frame(maxWidth:.infinity,alignment:.trailing)
                                .padding(.horizontal,10)
                            }
                        }
                    } else {
                        EditorGlassGroup {
                            EditorIcon(title:String(localized: "显示工具栏"),symbol:"arrow.down.right.and.arrow.up.left") { focusedCanvas = false }
                        }.buttonStyle(.plain).frame(maxWidth:.infinity,alignment:.trailing).padding(10)
                    }
                }
                .overlay(alignment:leftHanded ? .trailing : .leading) {
                    if scrollAxis == .horizontal,!focusedCanvas,!readOnly {
                        let length = max(44,geometry.size.height-128)
                        ViewThatFits(in:.vertical) {
                            toolDock(length:length,side:true).fixedSize()
                            ScrollView(.vertical) { toolDock(length:length,side:true) }.frame(width:52)
                        }
                        .frame(maxHeight:length)
                        .buttonStyle(.plain).padding(.horizontal,8)
                    }
                }
                .overlay(alignment:.bottom) {
                    if !focusedCanvas {
                        VStack(alignment:.leading,spacing:6) {
                            if markerCanSelectText,let markerNotice {
                                Text(markerNotice).font(.caption).padding(8).floatingNavigationChrome(in:Capsule())
                                    .allowsHitTesting(false)
                                    .task(id:passageRequest) {
                                        try? await Task.sleep(for:.seconds(2))
                                        if !Task.isCancelled { self.markerNotice = nil }
                                    }
                            }
                            contextualDock
                            HStack(spacing:8) {
                                if !library.permissions.editable { Label("原件权限限制为只读",systemImage:"lock").font(.caption) }
                                Spacer(minLength:0)
                                saveStatus
                            }
                        }.fixedSize(horizontal:false,vertical:true).buttonStyle(.plain)
                         .padding(.horizontal,12).padding(pageDockRight ? .trailing : .leading,scrollAxis == .vertical ? 56 : 0)
                         .padding(.bottom,scrollAxis == .horizontal ? 60 : 12)
                    }
                }
                .overlay(alignment:.bottom) {
                    if selectingReadingRegion || library.readingOrigins.last != nil {
                        Button {
                            if selectingReadingRegion { selectingReadingRegion = false }
                            else { Task { await library.returnToReadingOrigin() } }
                        } label: {
                            Label(selectingReadingRegion ? String(localized: "拖框选择范围 · 取消") :
                                    (library.readingOrigins.last?.action.returnTitle ?? String(localized: "返回阅读位置")),
                                  systemImage:selectingReadingRegion ? "xmark" : "arrow.uturn.backward")
                                .padding(.horizontal,12).frame(minHeight:44)
                        }.buttonStyle(.plain).floatingNavigationChrome(in:Capsule(),interactive:true)
                         .padding(.bottom,scrollAxis == .horizontal && !railVisible ? 64 : 12)
                    }
                }
                .overlay {
                    if !focusedCanvas && !railVisible {
                        EdgePageDock(onRight:pageDockRight,availableWidth:geometry.size.width,translation:pageDockTranslation,
                                     availableHeight:max(100,geometry.size.height-(geometry.size.width < 1000 ? 128 : 72)),axis:scrollAxis) {
                            pageControls(width:geometry.size.width).disabled(library.working || preparingPDF)
                        }.buttonStyle(.plain)
                    }
                }
                .coordinateSpace(name:"page-dock-editor")
                .overlay {
                    if !focusedCanvas {
                        PaperAudioPlayer(playback:library.audioPlayback,x:$playerX,y:$playerY,
                                         open:{ audioPanel = true },failed:{ library.message = $0 })
                            .padding(.horizontal,8).padding(.top,geometry.size.width < 1000 ? 124 : 66)
                            .padding(.bottom,scrollAxis == .horizontal ? 62 : 10)
                    }
                }
                .overlay(alignment:.trailing) {
                    if geometry.size.width >= 760,let selection = layerSelection,!focusedCanvas {
                        layerPanel(selection)
                            .frame(width:min(400,geometry.size.width*0.40),height:min(580,max(220,geometry.size.height-158)))
                            .navigationPanelSurface(radius:18)
                            .shadow(color:.black.opacity(0.14),radius:9,y:3)
                            .padding(.trailing,(scrollAxis == .horizontal ? leftHanded : pageDockRight) ? 64 : 10)
                    }
                }
                .sheet(item:Binding(get:{ geometry.size.width < 760 ? layerSelection : nil },
                                    set:{ if geometry.size.width < 760 { layerSelection = $0 } })) { selection in
                    layerPanel(selection).presentationDetents([.medium,.large])
                }
        }
        .ignoresSafeArea(.container,edges:.bottom)
        .onChange(of:page.id) { _,_ in
            passage = nil; passagePage = nil; passageRequest = nil
            passageStatus = ""
            if layerSelection != nil {
                layerSelection = nil
                if layersMode { listPageObjects() }
            }
        }
        .onReceive(LibraryModel.windowEdits) { event in
            guard let selection = layerSelection,event.library == library.store?.root,event.document == note.id,
                  event.page == nil || event.page == selection.page || event.geometry else { return }
            Task {
                do {
                    guard let updated = try await library.store?.pageContent(on:selection.page),
                          let live = layerSelection,live.page == selection.page else { return }
                    layerSelection = LayerSelection(page:live.page,objects:updated.objects,hit:live.hit,locks:updated.lockedRefs)
                } catch { library.message = error.localizedDescription }
            }
        }
        .task(id:library.unsaved > 0) {
            guard library.unsaved > 0 else { showSaving = false; return }
            do { try await Task.sleep(for:.milliseconds(400)); showSaving = true } catch { }
        }
    }

    @ViewBuilder private var pageRail: some View {
        if let store = library.store {
            NotebookPageRail(note:note,current:page.id,store:store,select:{ viewport.view?.selectThumbnail($0) },
                index:library.index,positionIdentifier:"primary-page-position",
                organize:{ pageGrid = true },jump:{ pageNumber = String(library.index+1); jumpSheet = true },
                dragWindow:library.dragWindow,movePage:readOnly || library.working ? nil : { drag,target in
                    if drag.document != note.id { return library.receivePageDrag(drag,before:target) }
                    let source = drag.page
                    guard !library.working,library.permissions.editable,let live = library.active,live.id == note.id,
                          live.pages.contains(where:{ $0.id == source }),
                          let slot = live.pages.firstIndex(where:{ $0.id == target }) else { return false }
                    Task { await library.editPages(.move(source,to:slot)) }
                    return true
                },insertPDF:readOnly || library.working || preparingPDF ? nil : { anchor,side,result in
                    switch result {
                    case .success(let file): prepareExternalPDF(file.file,at:anchor,side:side,retaining:file)
                    case .failure(let error): library.message = error.localizedDescription
                    }
                },axis:scrollAxis) { addPageButton }
                .environment(\.nightReadingPaper,darkPaper)
        }
    }

    var body: some View {
        let layout = scrollAxis == .vertical ? AnyLayout(HStackLayout(spacing:0)) : AnyLayout(VStackLayout(spacing:0))
        layout {
            if railVisible && scrollAxis == .vertical { pageRail.frame(width:editorWidth < 850 ? 120 : 168); Divider() }
            editorSurface
                .background {
                    if let store = library.store {
                        PaperAudioFollow(playback:library.audioPlayback,library:library,store:store,document:note.id,viewport:viewport)
                    }
                }
            if railVisible && scrollAxis == .horizontal { Divider(); pageRail.frame(height:124) }
        }.onGeometryChange(for:CGFloat.self) { $0.size.width } action: { editorWidth = $0 }
        .task(id:SearchPreparation(document:note.id,generation:generation,attempt:pdfSearch.attempt,
                                   allowed:library.permissions.copy && phase != .background,
                                   encrypted:library.permissions.encrypted,root:library.store?.root),priority:.utility) {
            await pdfSearch.prepare(document:note,store:library.store,allowed:library.permissions.copy && phase != .background,
                                    encrypted:library.permissions.encrypted)
        }
        .focusedSceneValue(\.readerViewControls,viewControls)
        .onAppear {
            pinnedPages = library.pinnedPageRail
            if !restoredTools {
                searchMatch = library.initialSearch
                libraryResult = library.initialSearchOrigin
            }
            do {
                if trayData.isEmpty { try saveTray { _ in } }
                else { tray = try PenTray.load(trayData) }
                if tray.pens.contains(where:{ $0.brush != $0.brush.forNewWriting }) {
                    try saveTray { value in
                        for pen in value.pens where pen.brush != pen.brush.forNewWriting {
                            try value.edit(pen.id,brush:pen.brush.forNewWriting,color:pen.color)
                        }
                    }
                }
                if !restoredTools {
                    tools = EditorTools(tray.selectedID.map { .writing($0) } ?? .lasso)
                    restoredTools = true
                }
                brush = writingBrush
            } catch { library.message = error.localizedDescription; tools = EditorTools(.lasso) }
        }
        .onChange(of:trayData) { _, data in
            do {
                let updated = try PenTray.load(data)
                guard updated != tray else { return }
                tray = updated
                if case .writing = tools.current { activatePen() }
            } catch { library.message = error.localizedDescription }
        }
        .modifier(ReaderSceneCallbacks(viewport:viewport,library:library))
        .sheet(item:$elementShelf) { target in
            if let store = library.store {
                ElementShelf(store:store,document:note.id,target:target)
                    .presentationDetents([.medium,.large])
            }
        }
        .sheet(isPresented:$favoriteSheet) {
            FavoritePenSheet(data:$favoriteData,brush:writingBrush,color:currentColor,use:useFavorite)
        }
        .sheet(item:$colorTarget) { pen in editPenColor(pen) }
        .popover(item:$pencilPalette) { palette in
            VStack(alignment:.leading,spacing:12) {
                switch palette {
                case .colors: colorStrip
                case .attributes: widthChoices
                case .tools:
                    penChoices
                    Button("整笔橡皮") { choose(.eraser) }
                    Button("局部橡皮") { choose(.partialEraser) }
                    Button("套索") { choose(.lasso) }
                }
            }.padding()
        }
        .popover(item:$selectedShape) { selection in
            VStack(alignment:.leading,spacing:12) {
                Text(selection.shape.kind.title+String(localized: "等比缩放")).font(.headline)
                HStack {
                    ForEach([50,75,125,150,200],id:\.self) { percent in
                        Button {
                            scalingShape = true
                            Task {
                                defer { scalingShape = false }
                                if await library.editPages(.scaleShape(page:selection.page,before:selection.shape,factor:Double(percent)/100)) {
                                    selectedShape = nil
                                }
                            }
                        } label: { ScalePresetLabel(percent:percent) }
                    }
                }.buttonStyle(.plain).disabled(scalingShape)
            }.padding().interactiveDismissDisabled(scalingShape)
        }
        .popover(item:$imageSelection) { selection in
            VStack(alignment:.leading,spacing:12) {
                Text("图片等比缩放").font(.headline)
                Text(String(format:"%.1f × %.1f pt",selection.object.frame.width,selection.object.frame.height))
                HStack {
                    ForEach([50,75,125,150,200],id:\.self) { percent in
                        Button {
                            savingImageScale = true
                            Task {
                                defer { savingImageScale = false }
                                let saved = await library.editPages(.scaleImage(page:selection.page,before:selection.object,factor:Double(percent)/100))
                                if saved { imageSelection = nil }
                                else if library.message == nil { library.message = String(localized: "缩放未提交，请重试") }
                            }
                        } label: { ScalePresetLabel(percent:percent) }
                    }
                }.buttonStyle(.plain).disabled(savingImageScale)
            }.padding().interactiveDismissDisabled(savingImageScale)
        }
        .sheet(item:$imageImport) { placement in
            ImageFilePicker { url in
                imageImport = nil
                guard let url else { return }
                Task {
                    do {
                        let source = try await Task.detached { try ImageSource.fromProvider(url) }.value
                        await insertImage(source,on:placement.page,at:placement.point)
                    } catch { library.message = error.localizedDescription }
                }
            }
        }
        .fileImporter(isPresented:$importingPages,allowedContentTypes:[.pdf]) { result in
            guard case .success(let url) = result else {
                if case .failure(let error) = result, (error as NSError).code != NSUserCancelledError { library.message = error.localizedDescription }
                return
            }
            guard let anchor = actionPage else { library.message = String(localized: "插页位置已失效"); return }
            prepareExternalPDF(url,at:anchor,side:insertionSide)
        }
        .sheet(item:$preview) { target in
            ExternalSelection(file:target.file,destination:note.pages.firstIndex(where:{ $0.id == target.page }).map {
                target.side == .before
                ? String(localized: "插入《\(note.title)》第 \($0+1) 页前")
                : String(localized: "插入《\(note.title)》第 \($0+1) 页后")
            } ?? String(localized: "目标页已移除")) { indices in
                try await insertExternalPages(indices,at:target)
            }
        }
        .sheet(isPresented:$jumpSheet,onDismiss:{
            if let id = requestedPage { viewport.view?.selectThumbnail(id) }
            requestedPage = nil
        }) {
            NavigationStack {
                Form {
                    TextField(String(localized: "页码（1–\(note.pages.count)）"),text:$pageNumber)
                        .keyboardType(.numbersAndPunctuation).submitLabel(.go).onSubmit { jumpToEnteredPage() }
                    Button("跳转",action:jumpToEnteredPage)
                        .disabled(!(1...note.pages.count).contains(Int(pageNumber) ?? 0))
                }
                .navigationTitle("跳转到页")
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) { Button("取消") { jumpSheet = false } }

                }
            }.presentationDetents([.medium])
        }
        .sheet(isPresented:$audioPanel) {
            if let store = library.store {
                DocumentAudioPanel(library:library,playback:library.audioPlayback,capture:library.audioCapture,store:store,note:note,page:page.id,editable:!readOnly) { id,stroke in
                    audioPanel = false
                    viewport.view?.revealAudioCue(on:id,stroke:stroke)
                }
            }
        }
        .sheet(isPresented:$addOptions,onDismiss:{
            if chooseExternalOnDismiss { chooseExternalOnDismiss = false; importingPages = true }
            else if chooseTemplatesOnDismiss { chooseTemplatesOnDismiss = false; templateShelf = true }
        }) {
            PageInsertionPanel(side:$insertionSide,add:{ template in
                guard let anchor = actionPage else { return }
                let side = insertionSide
                addOptions = false
                Task { await library.editPages(.insert(relativeTo:anchor,side:side,template:template)) }
            },external:{ chooseExternalOnDismiss = true; addOptions = false },
              templates:{ chooseTemplatesOnDismiss = true; addOptions = false })
                .presentationDetents([.large]).presentationDragIndicator(.visible)
        }
        .sheet(isPresented:$templateShelf) {
            if let store = library.store, let anchorPage = note.pages.first(where:{ $0.id == actionPage }) {
                PDFTemplateShelf(library:library,store:store,sourceURL:note.hash(for:anchorPage).map(store.asset),
                                 initialPage:anchorPage.sourceIndex ?? 0,sourceTitle:note.title) { template in
                    guard let anchor = actionPage else { throw NoteError.invalid(String(localized: "插入位置已失效")) }
                    try await library.withPDFPasswords {
                        let rights = try await Task.detached { try PDFProtection.permissions(store.asset(template.hash)) }.value
                        guard rights.assemble && rights.copy && rights.editable else { throw NoteError.invalid(String(localized: "模板原件不允许插入页面")) }
                    }
                    guard await library.editPages(.insertTemplate(relativeTo:anchor,side:insertionSide,template:template.id)) else {
                        let message = library.message ?? String(localized: "未能插入模板页")
                        library.message = nil
                        throw NoteError.invalid(message)
                    }
                }
            }
        }
        .overlay(alignment:navigationStart?.tab == .search ? .topTrailing : .leading) {
            if let request = navigationStart {
                if request.tab == .search {
                    navigationContent(.search,anchor:request.anchor)
                        .id(request.id)
                        .frame(width:min(390,max(1,editorWidth-16)))
                        .shadow(color:.black.opacity(0.12),radius:6,y:2)
                        .padding(8)
                } else {
                    NotebookNavigator(close:{ navigationStart = nil }) { tab in
                        navigationContent(tab,anchor:viewport.view?.position ?? request.anchor)
                    }
                    .id(request.id)
                    .frame(width:min(360,max(1,editorWidth-16)))
                    .padding(8)
                }
            }
        }
        .onChange(of:navigationStart?.id) { _,id in if id == nil { finishNavigation() } }
        .onChange(of:searchQuery.trimmingCharacters(in:.whitespacesAndNewlines)) { _,_ in
            if searchMatch != nil || libraryResult != nil { clearSearchResult() }
        }
        .fullScreenCover(isPresented:$pageGrid,onDismiss:{
            if let id = pendingInsertion {
                pendingInsertion = nil; actionPage = id; insertionSide = .after; addOptions = true
            } else { completeShareRequest() }
        }) {
            ThumbnailBrowser(library:library,initial:page.id,editable:!readOnly,insert:{ id in
                pendingInsertion = id; pageGrid = false
            },pin:canPinPages ? {
                setPageRail(!railVisible); pageGrid = false
            } : nil,pinned:railVisible,shareSelection:library.permissions.exportVisual ? { ids in
                shareSelection = ids
            } : nil) { id in
                pageGrid = false; viewport.view?.selectThumbnail(id)
            }.environment(\.nightReadingPaper,darkPaper)
             .modifier(WorkspaceStatusBar())
             .sheet(isPresented:Binding(get:{ shareSelection != nil },set:{ if !$0 { shareSelection = nil } }),onDismiss:{
                 if shareRequest != nil { pageGrid = false }
             }) {
                 NotebookShareForm(note:note,index:library.index,allowVisual:library.permissions.exportVisual,
                    allowCopy:library.permissions.copy,store:library.store,selectedPages:shareSelection) { request in
                     shareRequest = request
                     shareSelection = nil
                 }
             }
        }
        .sheet(isPresented:$sharing,onDismiss:completeShareRequest) {
            NotebookShareForm(note:note,index:library.index,allowVisual:library.permissions.exportVisual,
                allowCopy:library.permissions.copy,store:library.store) { request in
                shareRequest = request; sharing = false
            }
        }
        .alert("打开网页链接？",isPresented:Binding(get:{ externalLink != nil },set:{ if !$0 { externalLink = nil } }),presenting:externalLink) { url in
            Button("取消",role:.cancel) {}
            Button("打开网页") { openURL(url) { accepted in if !accepted { library.message = String(localized: "系统无法打开此网址") } } }
        } message: { url in Text(verbatim:url.absoluteString) }
        .sheet(item:$editingLink) { target in
            if let store = library.store, let ref = target.refs.first {
                ObjectLinkPanel(store:store,note:note,page:target.page,ref:ref)
            }
        }
        .alert("旋转选区",isPresented:Binding(get:{ rotationTarget != nil },set:{ if !$0 { rotationTarget = nil } }),presenting:rotationTarget) { target in
            TextField("顺时针角度",text:$customRotation).keyboardType(.numbersAndPunctuation)
            Button("取消",role:.cancel) {}
            Button("旋转") {
                if let angle = Double(customRotation) {
                    Task { await library.editPages(.rotateObjects(page:target.page,refs:target.refs,degrees:angle)) }
                }
            }.disabled(Double(customRotation).map { !$0.isFinite || $0.truncatingRemainder(dividingBy:360) == 0 } ?? true)
        }
    }

    private func completeShareRequest() {
        guard let request = shareRequest else { return }
        shareRequest = nil
        switch request {
        case .pdf(let ids,let shapes): Task { await library.export(.pdf,pages:ids,editableAnnotations:shapes) }
        case .native: Task { await library.exportNative() }
        case .png(let ids): Task { await library.export(.png,pages:ids) }
        case .ink: Task { await library.export(.ink) }
        case .screenshot:
            do { library.share = try viewport.capture(inverted:darkPaper) }
            catch { library.message = error.localizedDescription }
        }
    }

    private func insertImage(_ source: ImageSource,on id: UUID,at point: Point) async {
        guard let page = note.pages.first(where:{ $0.id==id }) else { return }
        do {
            let object = try PageImage.placed(source.resource,at:point,on:page.mapping)
            if !(await library.editPages(.insertImage(page:id,object:object),image:source)), library.message==nil {
                library.message = String(localized: "导入未提交，请重试")
            }
        } catch { library.message = error.localizedDescription }
    }
    private func switchReadingMode() {
        guard library.permissions.editable, !library.working else { return }
        let wasReading = readOnly
        Task { @MainActor in
            guard await viewport.view?.finishInlineText() != false,
                  library.active?.id == note.id, wasReading == readOnly else { return }
            selectingReadingRegion = false
            library.endRegionNavigation()
            linkRequest = nil
            if wasReading {
                activatePen()
                if let saved = editingToolsBeforeReading {
                    tools = saved
                    if case .writing(let id) = saved.current, !tray.pens.contains(where:{ $0.id == id }) { activatePen() }
                }
                editingToolsBeforeReading = nil
            } else {
                editingToolsBeforeReading = tools
                activatePen()
            }
            prefersReadOnly.toggle()
        }
    }

    private func followLink(on page: UUID, at point: Point) {
        let request = UUID()
        linkRequest = request
        guard let store = library.store,let anchor = viewport.view?.position else { return }
        let origin = LibraryModel.ReadingOrigin(document:note.id,anchor:anchor,action:.link), previous = library.readingOrigins
        Task {
            do {
                if let link = viewport.view?.objectLink(on:page,at:point) {
                    try link.validate()
                    switch link {
                    case .web(let url): externalLink = url
                    case .page(let target):
                        if note.pages.contains(where:{ $0.id == target }) { library.recordOrigin(origin,after:previous); viewport.view?.selectThumbnail(target) }
                        else {
                            let document = try await store.documentContaining(page:target)
                            guard linkRequest == request, readOnly, tools.current != .pdfSelection else { return }
                            await library.openEntry(document,at:target)
                            if library.active?.id == document { library.recordOrigin(origin,after:previous) }
                        }
                    }
                    return
                }
                let target = try await Task.detached { [note] in
                    try NotebookLink.at(point,on:page,in:note,asset:{ store.asset($0) })
                }.value
                guard linkRequest == request, readOnly, tools.current != .pdfSelection else { return }
                switch target {
                case .page(let id,let point):
                    guard let view = viewport.view else { return }
                    library.recordOrigin(origin,after:previous)
                    if let point, let position = view.position {
                        view.navigate(to:ReadingPosition(pageID:id,point:point,alignment:Point(0.5,0.5),zoom:position.zoom))
                    } else { view.selectThumbnail(id) }
                case .web(let url): externalLink = url
                case nil: break
                }
            } catch { if linkRequest == request { library.message = error.localizedDescription } }
        }
    }

    private func clearSearchResult() {
        libraryResult = nil
        searchMatch = nil
        viewport.view?.clearSearch()
    }

    private func selectPassage(on id: UUID, from start: Point, to end: Point?, displayed:SourceTextReader.Passage?,automatic:Bool) {
        let request = UUID()
        markerNotice = nil
        passageRequest = request
        passagePage = nil
        passage = nil
        clearSearchResult()
        guard let page = note.pages.first(where:{ $0.id == id }), let index = page.sourceIndex,
              let hash = note.hash(for:page), let reader = library.passageReader else {
            passageStatus = String(localized: "此页没有 PDF 原文"); return
        }
        passageStatus = String(localized: "读取原文")
        let color = currentColor
        let previous = automatic ? highlightTask : nil
        let task = Task { @MainActor in
            await previous?.value
            do {
                let result = automatic ? displayed : try await reader.passage(hash:hash,index:index,mapping:page.mapping,from:start,to:end)
                if automatic, let result {
                    let saved = await saveHighlight(result,on:page,color:color)
                    if !saved && passageRequest == request { viewport.view?.clearPassagePreview(on:id) }
                    if passageRequest == request { passageStatus = saved ? String(localized: "已高亮") : String(localized: "未保存高亮") }
                    return
                }
                guard passageRequest == request,library.active?.pages.contains(page) == true else { return }
                passage = result; passagePage = page
                passageStatus = result == nil ? String(localized: "此处没有可选文字") : ""
                if automatic && result == nil { markerNotice = String(localized: "此处没有可选文字"); UIAccessibility.post(notification:.announcement,argument:markerNotice) }
                if let result { viewport.view?.highlight(on:id,boxes:result.boxes) }
            } catch {
                if passageRequest == request {
                    passageStatus = error.localizedDescription
                    if automatic { markerNotice = passageStatus; viewport.view?.clearPassagePreview(on:id) }
                }
            }
        }
        if automatic { highlightTask = task }
    }

    private func saveHighlight(_ selection:SourceTextReader.Passage,on target:NotePage,color:InkColor) async -> Bool {
        guard library.active?.id == note.id,library.active?.pages.contains(target) == true else { return false }
        var glyphs: [HighlightGlyph]?
        if let hash = note.hash(for:target), let index = target.sourceIndex {
            glyphs = try? await library.passageReader?.highlightGlyphs(hash:hash,index:index,mapping:target.mapping,text:selection.text,boxes:selection.boxes)
        }
        guard library.active?.id == note.id, library.active?.pages.contains(target) == true else { return false }
        return await library.editPages(.highlightPassage(page:target.id,text:selection.text,boxes:selection.boxes,color:color,glyphs:glyphs))
    }

    private func jumpToEnteredPage() {
        guard let target = Int(pageNumber), (1...note.pages.count).contains(target) else { return }
        requestedPage = note.pages[target-1].id
        jumpSheet = false
    }

    private func turn(_ delta: Int) { viewport.view?.turn(by:delta) }
    private struct Control {
        let name: String
        let key: WritableKeyPath<Brush, Double>
        let range: ClosedRange<Double>
        init(_ name: String, _ key: WritableKeyPath<Brush, Double>, _ range: ClosedRange<Double>) {
            self.name = name; self.key = key; self.range = range
        }
    }
    private static let controls = [
        Control(String(localized: "宽度"), \.width, 0.3...14), Control(String(localized: "平滑"), \.smoothing, 0...1),
        Control(String(localized: "速度"), \.velocity, 0...1), Control(String(localized: "保角"), \.corner, 0...1),
        Control(String(localized: "压力曲线"), \.pressureCurve, 0.1...3), Control(String(localized: "收锋"), \.taper, 0...1),
        Control(String(localized: "笔尖比例"), \.aspect, 0.1...1), Control(String(localized: "笔尖角度"), \.angle, -.pi ... .pi)
    ]
}

extension EnvironmentValues {
    @Entry var nightReadingPaper = false
}

struct ThumbnailCell: View {
    @Environment(\.nightReadingPaper) private var nightPaper
    let page: NotePage
    let url: URL?
    let store: NotebookStore?
    let renderer: ThumbnailRenderer
    var live = false
    @State private var revision = 0
    private struct RenderKey: Equatable {
        let page: NotePage
        let revision: Int
    }
    @State private var image: CGImage?
    @State private var renderedPage: NotePage?
    @State private var error: String?
    var body: some View {
        Group {
            if let image {
                let preview = Image(decorative:image,scale:1).resizable().scaledToFit()
                if nightPaper { preview.colorInvert() } else { preview }
            }
            else if let error { Text(error).font(.caption) }
            else { ProgressView() }
        }.task(id:RenderKey(page:page,revision:revision)) {
            do {
                error = nil
                if renderedPage != page { image = nil }
                if revision > 0 { try await Task.sleep(for:.milliseconds(160)) }
                let content = try await store?.pageContent(on:page.id)
                try Task.checkCancellation()
                let result = try await renderer.image(page:page,url:url,strokes:content?.strokes ?? [],textBoxes:content?.textBoxes ?? [],images:content?.images ?? [],imageURLs:store?.imageURLs(content?.images ?? []) ?? [:],shapes:content?.shapes ?? [],layerOrder:content?.layerOrder ?? [])
                try Task.checkCancellation()
                renderedPage = page
                image = result
            } catch { if !Task.isCancelled { image = nil; self.error = error.localizedDescription } }
        }.onReceive(LibraryModel.windowEdits) { event in
            if live,event.page == page.id,event.library == store?.root { revision += 1 }
        }.onDisappear { image = nil; error = nil }
    }
}

private struct FavoritePenSheet: View {
    @Binding var data: Data
    let brush: Brush
    let color: InkColor
    let use: (BrushFavorite) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var error: String?

    private func change(_ edit: (inout [BrushFavorite]) throws -> Void) {
        do {
            var items = try BrushFavorite.load(data)
            try edit(&items)
            data = try JSONEncoder().encode(items)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("将当前书写设置存为常用笔刷") {
                    TextField("笔刷名称",text:$name)
                    Button("保存当前笔刷") {
                        change { items in
                            try items.append(BrushFavorite(name:name,brush:brush,color:color))
                            name = ""
                        }
                    }.disabled(name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }
                switch Result(catching:{ try BrushFavorite.load(data) }) {
                case .success(let items):
                    ForEach(items) { item in
                        Button {
                            do { try use(item) } catch { self.error = error.localizedDescription }
                        } label: {
                            HStack {
                                Circle().fill(Color(cgColor:item.color.fillColor)).frame(width:12,height:12)
                                Text(item.name)
                                Spacer()
                                Text("\(item.brush.width.formatted()) pt").foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel(item.name)
                        .accessibilityValue("\(item.color.title) · \(item.brush.width.formatted()) pt")
                        .accessibilityIdentifier("favorite-"+item.name)
                    }.onDelete { offsets in
                        let ids = Set(offsets.map { items[$0].id })
                        change { $0.removeAll { ids.contains($0.id) } }
                    }
                case .failure(let issue): Text(issue.localizedDescription).foregroundStyle(.red)
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("常用笔刷")
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement:.primaryAction) { EditButton() }
            }
        }
    }
}

private extension InkColor {
    private static let additional:[(color:Self,name:String)] = [
        (.rgb(236,105,25),String(localized:"橙色")),
        (.rgb(194,43,120),String(localized:"玫红")),
        (.rgb(125,68,196),String(localized:"紫色")),
        (.rgb(0,139,152),String(localized:"青色")),
        (.rgb(130,83,57),String(localized:"棕色"))
    ]
    static var extraSwatches:[Self] { additional.map(\.color) }
    var title:String { Self.additional.first { $0.color == self }?.name ?? textColorName(self) }
}

extension PaperTemplate {
    var title: String {
        switch kind {
        case .blank: return String(localized: "空白")
        case .ruled: return String(localized: "横线")
        case .grid: return String(localized: "方格")
        }
    }
}

struct ExternalSelection: View {
    let file: PreparedPDF
    let destination:String
    let insert: ([Int]) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection = [Int]()
    @State private var saving = false
    @State private var failure: String?
    @State private var renderer = ThumbnailRenderer()

    static func prepare(_ url: URL) async throws -> PreparedPDF {
        try await Task.detached {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            var error: NSError?
            var result: Result<PreparedPDF,Error>?
            NSFileCoordinator().coordinate(readingItemAt:url,options:[],error:&error) { coordinated in
                result = Result { try PreparedPDF(coordinated) { url in
                    let rights = try PDFProtection.permissions(url)
                    guard rights.assemble && rights.copy && rights.editable else { throw NoteError.invalid(String(localized: "外部原件权限不允许插入可编辑笔记本")) }
                    return try PDFSource.pages(url)
                } }
            }
            if let error { throw error }
            guard let result else { throw NoteError.invalid(String(localized: "无法读取所选文件")) }
            return try result.get()
        }.value
    }

    var body: some View {
        let ranks = Dictionary(uniqueKeysWithValues:selection.enumerated().map { ($1,$0) })
        NavigationStack {
            ScrollView {
                LazyVGrid(columns:[GridItem(.adaptive(minimum:120))],spacing:12) {
                    ForEach(file.pages.indices,id:\.self) { i in
                        let rank = ranks[i]
                        Button {
                            if let rank { selection.remove(at:rank) } else { selection.append(i) }
                        } label: {
                            RankedPagePreview(number:i+1,rank:rank) {
                                ThumbnailCell(page:file.pages[i],url:file.url,store:nil,renderer:renderer)
                            }
                        }.buttonStyle(.plain).accessibilityLabel(String(localized: "源页 \(i+1)"))
                         .accessibilityValue(rank.map { String(localized: "顺序 \($0+1)") } ?? String(localized: "未选"))
                         .accessibilityAddTraits(rank != nil ? .isSelected : [])
                    }
                }.padding()
            }
            .navigationTitle(file.name)
            .safeAreaInset(edge:.bottom) {
                HStack {
                    Text(destination).font(.subheadline).lineLimit(2)
                    Spacer()
                    Button(selection.count == file.pages.count ? String(localized: "清除选择") : String(localized: "按原顺序全选")) {
                        selection = selection.count == file.pages.count ? [] : Array(file.pages.indices)
                    }.frame(minHeight:44)
                }.padding(.horizontal,14).floatingNavigationChrome(in:Capsule()).padding(.horizontal,8)
            }
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button(String(localized: "插入 \(selection.count) 页")) {
                        saving = true
                        Task {
                            defer { saving = false }
                            do { try await insert(selection); dismiss() }
                            catch { failure = error.localizedDescription }
                        }
                    }.disabled(selection.isEmpty)
                }
            }.disabled(saving)
        }.interactiveDismissDisabled(saving)
        .alert("插入失败",isPresented:Binding(get:{ failure != nil },set:{ if !$0 { failure = nil } })) {
            Button("好") { failure = nil }
        } message: { Text(failure ?? "") }
    }
}

private struct ImagePlacement: Identifiable {
    let id = UUID()
    let page: UUID
    let point: Point
}

private struct ImageFilePicker: UIViewControllerRepresentable {
    let selected: (URL?) -> Void
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let selected: (URL?) -> Void
        init(_ selected: @escaping (URL?) -> Void) { self.selected = selected }
        func documentPicker(_ controller: UIDocumentPickerViewController,didPickDocumentsAt urls: [URL]) { selected(urls.first) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { selected(nil) }
    }
    func makeCoordinator() -> Coordinator { Coordinator(selected) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes:[.png,.jpeg],asCopy:false)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: UIDocumentPickerViewController,context: Context) {}
}

private struct ShapeSelection: Identifiable {
    let page: UUID
    let shape: PageShape
    var id: UUID { shape.id }
}

private struct ImageSelection: Identifiable {
    let page: UUID
    let object: PageImage
    var id: UUID { object.id }
}

private struct LayerSelection: Identifiable {
    let page: UUID
    let objects: [PageObject]
    var hit: LayerRef?
    let locks: Set<LayerRef>
    var id: UUID { page }
}

private struct LayerRowFrames:PreferenceKey {
    static let defaultValue = [LayerRef:CGRect]()
    static func reduce(value:inout [LayerRef:CGRect],nextValue:() -> [LayerRef:CGRect]) {
        value.merge(nextValue(),uniquingKeysWith:{ _,new in new })
    }
}

private struct LayerPanel: View {
    let selection: LayerSelection
    let select:(LayerRef) -> Void
    let close:() -> Void
    @EnvironmentObject private var library: LibraryModel
    @State private var multiple = false
    @State private var rowFrames = [LayerRef:CGRect]()
    @GestureState private var dragPoint:CGPoint?
    @State private var checked = Set<LayerRef>()
    @State private var horizontal = "0"
    @State private var vertical = "0"
    private var refs: [LayerRef] { selection.objects.map(\.ref).filter(checked.contains) }
    private var delta: Point? {
        guard let x = Double(horizontal), let y = Double(vertical), x.isFinite, y.isFinite, x != 0 || y != 0 else { return nil }
        return Point(x,y)
    }
    private func marked(_ ref: LayerRef) -> Bool { multiple ? checked.contains(ref) : selected == ref }
    private var selected:LayerRef? { selection.hit }

    var body: some View {
        VStack(alignment:.leading) {
            HStack { Text("页内图层 · 从顶到底").font(.headline); Spacer(); Button("完成") { close() } }
            if selection.objects.isEmpty { Text("本页还没有可选择的对象").foregroundStyle(.secondary) }
            HStack {
                Button(multiple ? String(localized: "退出多选") : String(localized: "多选对象")) { multiple.toggle(); checked.removeAll() }
                if multiple {
                    Button(checked.count == selection.objects.count ? String(localized: "取消全选") : String(localized: "全选")) {
                        checked = checked.count == selection.objects.count ? [] : Set(selection.objects.map(\.ref))
                    }
                    Spacer()
                    Text(String(localized: "已选 \(checked.count) 项")).font(.caption)
                }
            }
            GeometryReader { size in
                ScrollViewReader { scroller in
                    ScrollView {
                        LazyVStack(spacing:0) {
                            ForEach(selection.objects.reversed(),id:\.ref) { object in
                                layerRow(object).id(object.ref)
                            }
                        }
                    }.coordinateSpace(name:"layer-list")
                     .onPreferenceChange(LayerRowFrames.self) { rowFrames = $0 }
                     .onChange(of:selected) { _,ref in if dragPoint == nil,let ref { scroller.scrollTo(ref) } }
                     .task(id:scrollDirection(height:size.size.height)) {
                         let direction = scrollDirection(height:size.size.height)
                         guard direction != 0 else { return }
                         do {
                             while !Task.isCancelled {
                                 try await Task.sleep(for:.milliseconds(220))
                                 guard let point = dragPoint,let target = row(at:point) else { return }
                                 let next = target-direction
                                 guard selection.objects.indices.contains(next) else { return }
                                 scroller.scrollTo(selection.objects[next].ref,anchor:direction > 0 ? .bottom : .top)
                             }
                         } catch is CancellationError {} catch { library.message = error.localizedDescription }
                     }
                }
            }
            let targets = multiple ? refs : selected.map { [$0] } ?? []
            let hasLock = !selection.locks.isDisjoint(with:targets)
            if !targets.isEmpty {
                let locked = Set(targets).isSubset(of:selection.locks)
                Button(locked ? String(localized: "解锁对象") : String(localized: "锁定对象"),systemImage:locked ? "lock.open" : "lock") {
                    edit(.setLocked(page:selection.page,refs:targets,locked:!locked))
                }
            }
            if multiple {
                HStack {
                    Menu("对象改色",systemImage:"paintpalette") {
                        ForEach(InkColor.presets,id:\.self) { color in
                            Button(color.title) { edit(.recolorObjects(page:selection.page,refs:refs,color:color)) }
                        }
                    }.disabled(!refs.contains { $0.kind != .image })
                    Menu("缩放选区") {
                        ForEach([50,75,125,150,200],id:\.self) { percent in
                            Button("\(percent)%") { edit(.scaleObjects(page:selection.page,refs:refs,factor:Double(percent)/100)) }
                        }
                    }.disabled(checked.isEmpty)
                }.disabled(hasLock)
                DisclosureGroup(String(localized: "精确位移 (pt)")) {
                  HStack {
                    TextField("水平",text:$horizontal).accessibilityLabel("水平位移").textFieldStyle(.roundedBorder)
                    TextField("垂直",text:$vertical).accessibilityLabel("垂直位移").textFieldStyle(.roundedBorder)
                    Button("移动选区") {
                        guard let delta else { return }
                        edit(.moveObjects(page:selection.page,refs:refs,delta:delta))
                    }.disabled(checked.isEmpty || delta == nil)
                  }
                }.disabled(hasLock)
                HStack {
                    Button("在页上拖动") {
                        do {
                            guard let viewport = library.readerViewport else { throw NoteError.invalid(String(localized: "页面尚未就绪")) }
                            let page = selection.page, targets = refs
                            try viewport.beginObjectDrag(page:page,refs:targets) { delta in
                                Task { await library.editPages(.moveObjects(page:page,refs:targets,delta:delta)) }
                            }
                            close()
                        } catch { library.message = error.localizedDescription }
                    }.disabled(hasLock)
                    Button("复制所选对象") {
                        Task { if await library.copyObjects(page:selection.page,refs:refs) { close() } }
                    }.disabled(!library.permissions.copy)
                    Button("删除所选对象",role:.destructive) { edit(.deleteObjects(page:selection.page,refs:refs)) }.disabled(hasLock)
                }.disabled(checked.isEmpty).notebookAction().notebookGlassCluster()
            } else {
                HStack {
                ForEach(LayerMove.allCases,id:\.self) { move in
                    Button(move.title) { if let selected { edit(.reorderLayer(page:selection.page,target:selected,order:selection.objects.map(\.ref),move:move)) } }
                        .disabled(hasLock || !canMove(move))
                }
                }.notebookAction().notebookGlassCluster()
            }
        }.padding().frame(maxWidth:520).disabled(library.working)
    }

    private func row(at point:CGPoint) -> Int? {
        guard let ref = rowFrames.first(where:{ $0.value.contains(point) })?.key else { return nil }
        return selection.objects.firstIndex(where:{ $0.ref == ref })
    }

    private func scrollDirection(height:CGFloat) -> Int {
        guard let point = dragPoint else { return 0 }
        if point.y < 32 { return -1 }
        if point.y > height-32 { return 1 }
        return 0
    }

    private func layerRow(_ object:PageObject) -> some View {
        let ref = object.ref
        let locked = selection.locks.contains(ref)
        return HStack(spacing:0) {
            Button {
                if multiple {
                    if !checked.insert(ref).inserted { checked.remove(ref) }
                } else { select(ref) }
            } label: {
                HStack(spacing:10) {
                    if let store = library.store {
                        ElementThumbnail(store:store,id:ref.id,object:object).accessibilityHidden(true)
                    }
                    Text(object.title).lineLimit(2)
                    Spacer()
                    if locked { Image(systemName:"lock.fill") }
                    if marked(ref) { Image(systemName:"checkmark").foregroundStyle(.tint) }
                }.frame(minHeight:48).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(object.title)
             .accessibilityIdentifier("layer-object-"+ref.id.uuidString)
             .accessibilityValue(marked(ref) ? String(localized: "已选") : String(localized: "未选"))
            if !multiple && !locked {
                Image(systemName:"line.3.horizontal").foregroundStyle(.secondary)
                    .frame(width:44,height:48).contentShape(Rectangle())
                    .accessibilityLabel(String(localized: "拖动")+object.title).accessibilityIdentifier("layer-grip-"+ref.id.uuidString)
                    .highPriorityGesture(DragGesture(minimumDistance:3,coordinateSpace:.named("layer-list"))
                        .updating($dragPoint) { drag,location,_ in location = drag.location }
                        .onEnded { drag in
                            guard let target = row(at:drag.location),selection.objects[target].ref != ref else { return }
                            select(ref)
                            edit(.placeLayer(page:selection.page,target:ref,order:selection.objects.map(\.ref),at:target))
                        })
            }
        }
        .background { if marked(ref) { RoundedRectangle(cornerRadius:10).fill(Color.primary.opacity(0.08)) } }
        .overlay(alignment:.bottom) {
            if let p = dragPoint, rowFrames[ref]?.contains(p) == true { Rectangle().fill(.tint).frame(height:2) }
            else { Divider() }
        }
        .background(GeometryReader { proxy in
            Color.clear.preference(key:LayerRowFrames.self,value:[ref:proxy.frame(in:.named("layer-list"))])
        })
    }

    private func edit(_ command: PageCommand) {
        Task {
            guard await library.editPages(command) else { return }
            switch command {
            case .placeLayer,.reorderLayer: break
            default: close()
            }
        }
    }

    private func canMove(_ move: LayerMove) -> Bool {
        guard let index = selection.objects.firstIndex(where:{ $0.ref == selected }) else { return false }
        return index != move.destination(from:index,count:selection.objects.count)
    }
}

private struct ObjectLinkPanel: View {
    let store: NotebookStore
    let note: Notebook
    let page: UUID
    let ref: LayerRef
    @EnvironmentObject private var library: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var pageLink = false
    @State private var address = ""
    @State private var number = ""
    @State private var existing: ObjectLink?
    @State private var ready = false
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Picker("链接到",selection:$pageLink) {
                    Text("网页").tag(false)
                    Text("笔记页").tag(true)
                }.pickerStyle(.segmented)
                if pageLink { TextField("目标页码",text:$number).keyboardType(.numberPad) }
                else { TextField("网页地址",text:$address).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never) }
                if let error { Text(error).foregroundStyle(.red) }
                if existing != nil { Button("移除链接",role:.destructive) { save(nil) } }
            }
            .navigationTitle("对象链接")
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("保存链接") {
                        if pageLink {
                            guard let n = Int(number), (1...note.pages.count).contains(n) else {
                                error = String(localized: "页码应在 1 到 \(note.pages.count) 之间"); return
                            }
                            save(.page(note.pages[n-1].id))
                        } else {
                            let text = address.trimmingCharacters(in:.whitespacesAndNewlines)
                            guard let url = URL(string:text) else { error = String(localized: "请输入有效网址"); return }
                            save(.web(url))
                        }
                    }.disabled(!ready || saving)
                }
            }
            .disabled(saving)
            .task {
                do {
                    let objects = try await store.pageContent(on:page).objects
                    guard let object = objects.first(where:{ $0.ref == ref }) else { throw NoteError.invalid(String(localized: "链接对象已移除")) }
                    existing = object.link
                    switch object.link {
                    case .web(let url): address = url.absoluteString
                    case .page(let pageID):
                        pageLink = true
                        if let i = note.pages.firstIndex(where:{ $0.id == pageID }) { number = String(i+1) }
                        else { error = String(localized: "当前链接指向其他笔记本或已移除的页面") }
                    case nil: break
                    }
                    ready = true
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    private func save(_ target:ObjectLink?) {
        guard ready, !saving else { return }
        do { try target?.validate() } catch { self.error = error.localizedDescription; return }
        saving = true
        Task {
            defer { saving = false }
            if await library.editPages(.setObjectLink(page:page,ref:ref,target:target)) { dismiss() }
            else {
                error = library.message ?? String(localized: "无法保存链接，请重试")
                library.message = nil
            }
        }
    }
}

private struct PageObjectTarget: Identifiable {
    let page: UUID
    let refs: [LayerRef]
    var id: UUID { page }
}

private struct ElementShelf: View {
    let store: NotebookStore
    let document: UUID
    let target: PageObjectTarget
    @EnvironmentObject private var library: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var elements = [ElementFavorite]()
    @State private var saving = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            List {
                if !target.refs.isEmpty {
                    Section("收藏选区") {
                        TextField("元素名称",text:$name)
                        Button("保存到收藏") {
                            saving = true
                            Task {
                                defer { saving = false }
                                do {
                                    guard library.active?.id == document, library.permissions.copy else {
                                        throw NoteError.invalid(String(localized: "文档不允许复制"))
                                    }
                                    _ = try await store.saveElement(named:name,document:document,page:target.page,refs:target.refs)
                                    dismiss()
                                } catch { failure = error.localizedDescription }
                            }
                        }.disabled(name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || saving)
                    }
                }
                Section("插入到本页") {
                    if elements.isEmpty { Text("暂无收藏元素").foregroundStyle(.secondary) }
                    ForEach(elements) { element in
                        Button {
                            Task {
                                guard library.active?.id == document else { return }
                                if await library.editPages(.insertElement(page:target.page,favorite:element.id)) { dismiss() }
                                else if let message = library.message { failure = message; library.message = nil }
                            }
                        } label: {
                            HStack {
                                ElementThumbnail(store:store,id:element.id)
                                VStack(alignment:.leading) {
                                    Text(element.name)
                                    Text(String(localized: "\(element.count) 个对象")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.disabled(library.working)
                        .swipeActions {
                            Button("移除",role:.destructive) {
                                Task {
                                    do { try await store.removeElement(element.id); elements = try await store.elementFavorites() }
                                    catch { failure = error.localizedDescription }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("元素收藏")
            .toolbar { Button("完成") { dismiss() } }
            .task { do { elements = try await store.elementFavorites() } catch { failure = error.localizedDescription } }
            .alert("元素收藏",isPresented:Binding(get:{ failure != nil },set:{ if !$0 { failure = nil } })) {
                Button("好") { failure = nil }
            } message: { Text(failure ?? "") }
        }
    }
}

private struct ElementThumbnail: View {
    let store: NotebookStore
    let id: UUID
    var object:PageObject?
    @State private var tile: CGImage?
    @State private var failure: String?

    var body: some View {
        Group {
            if let tile { Image(decorative:tile,scale:1).resizable().scaledToFit() }
            else if let failure { Image(systemName:"exclamationmark.triangle").accessibilityLabel(failure) }
            else { ProgressView() }
        }
        .frame(width:object == nil ? 84 : 60,height:object == nil ? 56 : 40)
        .task(id:id) {
            do {
                let objects:[PageObject]
                if let object { objects = [object] }
                else { objects = try await store.elementObjects(id) }
                try Task.checkCancellation()
                let preview = try await Task.detached(priority:.utility) {
                    let box = try ObjectSelection(objects).bounds
                    let width = 168, height = 112
                    guard let ctx = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,
                        space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else {
                        throw NoteError.invalid(String(localized: "无法生成元素预览"))
                    }
                    ctx.setFillColor(gray:1,alpha:1)
                    ctx.fill(CGRect(x:0,y:0,width:width,height:height))
                    let scale = min(160/max(1,box.width),104/max(1,box.height))
                    ctx.translateBy(x:84,y:56)
                    ctx.scaleBy(x:scale,y:-scale)
                    ctx.translateBy(x:-box.x-box.width/2,y:-box.y-box.height/2)
                    let images = objects.compactMap { if case .image(let source) = $0 { return source }; return nil as PageImage? }
                    try PageObjectDrawing.draw(objects,in:ctx,imageURLs:store.imageURLs(images),density:scale)
                    guard let image = ctx.makeImage() else { throw NoteError.invalid(String(localized: "无法生成元素预览")) }
                    return image
                }.value
                try Task.checkCancellation()
                tile = preview
            } catch is CancellationError {} catch { failure = error.localizedDescription }
        }
    }
}

private struct ReaderSceneCallbacks: ViewModifier {
    let viewport: ViewportHandle
    let library: LibraryModel

    func body(content: Content) -> some View {
        content
            // The reader is presented over the Files root. Its SwiftUI host
            // may retain the same scenePhase while the actual window backgrounds.
            .onReceive(NotificationCenter.default.publisher(for:UIScene.didEnterBackgroundNotification)) { notification in
                guard let scene = notification.object as? UIWindowScene, scene === viewport.view?.viewIfLoaded?.window?.windowScene else { return }
                viewport.view?.background()
                // A lecture recording is allowed to continue when this window
                // leaves the foreground. Closing the notebook still calls
                // AudioCapture.finish() through finishCurrentInput().
                library.audioPlayback.pause()
                library.saveOnBackground()
            }
            .onReceive(NotificationCenter.default.publisher(for:UIScene.didActivateNotification)) { notification in
                guard let scene = notification.object as? UIWindowScene, scene === viewport.view?.viewIfLoaded?.window?.windowScene else { return }
                viewport.view?.foreground()
                library.reconcileForeground()
            }
    }
}
