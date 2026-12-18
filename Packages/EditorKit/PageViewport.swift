#if canImport(UIKit)
import ImageEngine
import DocumentCore
import PDFEngine
import PDFTiles
import UIKit

@MainActor
public final class PageViewport: UIViewController, UIScrollViewDelegate, UIPencilInteractionDelegate, UIGestureRecognizerDelegate {
    private let scroll = UIScrollView(), world = UIView()
    public let renderer: TileRenderer
    private var prefetchTask: Task<Void, Never>?
    private var plannedKeys = [TileKey]()
    private var lastScrollPosition: CGFloat = 0
    private var forward = true
    public private(set) var prefetched = 0

    public init(renderer: TileRenderer = .application) {
        self.renderer = renderer
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic viewport") }
    private var writingLens: WritingLens?
    private lazy var aimLens = UITapGestureRecognizer(target:self,action:#selector(placeWritingLens(_:)))
    public var paperHidesStatusBar = false {
        didSet {
            guard paperHidesStatusBar != oldValue else { return }
            setNeedsStatusBarAppearanceUpdate()
        }
    }
    public override var prefersStatusBarHidden:Bool { paperHidesStatusBar }

    public var onBeginInk: () -> Void = {}
    public var onCloseWritingLens: () -> Void = {}
    private var notebook: Notebook?
    private var pageGeneration = 0
    private var layout = ContinuousLayout([])
    private var horizontal = PageAxisAlignment.center, vertical = PageAxisAlignment.center
    private var axis = ReaderScrollAxis.vertical
    private var singlePage = false
    public var hasActivePageInteraction: Bool { writingLens?.paper.ink.hasActiveInput == true || pencilDown || fittedDrag != nil || scroll.isDragging || scroll.isZooming || scrubber.engaged || surfaces.values.contains { $0.ink.hasActiveInput } }
    private var pencilDown = false
    private let scrubber = PageScrubHandle()
    private lazy var scrubPress = UILongPressGestureRecognizer(target:self,action:#selector(scrubDocument(_:)))
    private var scrubDrag: PageScrubDrag?
    private var scrubberDismissal:Task<Void,Never>?
    private var showingScrubber = false
    public var pageDockAtRight = false { didSet { if oldValue != pageDockAtRight { updateScrubber() } } }

    private func setScrubberVisible(_ visible:Bool) {
        scrubberDismissal?.cancel()
        scrubberDismissal = nil
        showingScrubber = visible && !pencilDown && !singlePage && pinchDensity == nil
        updateScrubber()
    }

    private func dismissScrubberAfterScroll() {
        guard showingScrubber, !scrubber.engaged else { return }
        scrubberDismissal?.cancel()
        // Leave a brief opportunity to grab the thumb after lifting the scrolling finger.
        scrubberDismissal = Task { @MainActor [weak self] in
            do { try await Task.sleep(for:.milliseconds(700)) } catch { return }
            self?.setScrubberVisible(false)
        }
    }

    private func beginInk() {
        setScrubberVisible(false)
        onBeginInk()
    }

    private var scrubRange: (lower:CGFloat,span:CGFloat) {
        let inset = scroll.adjustedContentInset
        if horizontalFlow {
            return (-inset.left,max(0,scroll.contentSize.width+inset.left+inset.right-scroll.bounds.width))
        }
        return (-inset.top,max(0,scroll.contentSize.height+inset.top+inset.bottom-scroll.bounds.height))
    }
    // Keep the thumb clear of the floating page controls at either end.
    private var horizontalDockSpace:CGFloat { min(320,scroll.bounds.width*0.42) }
    private var scrubTravel:CGFloat { (horizontalFlow ? scroll.bounds.width-horizontalDockSpace-44 : scroll.bounds.height-145)-64 }

    private func updateScrubber() {
        guard isViewLoaded else { return }
        let range = scrubRange
        scrubber.isHidden = !showingScrubber || singlePage || pencilDown || pinchDensity != nil ||
            (notebook?.pages.count ?? 0) < 2 || range.span < 1 || scrubTravel < ScrollGripPill.length
        guard !scrubber.isHidden else {
            if scrubber.engaged {
                scrubber.engaged = false
                scrubDrag = nil
            }
            return
        }
        let bounds = scroll.bounds
        let offset = horizontalFlow ? scroll.contentOffset.x : scroll.contentOffset.y
        let fraction = min(1,max(0,(offset-range.lower)/range.span))
        scrubber.horizontal = horizontalFlow
        scrubber.leftEdge = pageDockAtRight
        scrubber.frame = horizontalFlow
            ? CGRect(x:bounds.minX+(pageDockAtRight ? 44 : horizontalDockSpace)+scrubTravel*fraction,y:bounds.maxY-48,width:64,height:48)
            : CGRect(x:pageDockAtRight ? bounds.minX : bounds.maxX-48,y:bounds.minY+94+scrubTravel*fraction,width:48,height:64)
        if let id = position?.pageID, let i = layout.index(of:id),let count = notebook?.pages.count {
            scrubber.updatePage(i+1,total:count)
        }
        scroll.bringSubviewToFront(scrubber)
    }

    private var singleScrubTouch: Bool {
        scrubPress.numberOfTouches == 1 && (scroll.pinchGestureRecognizer?.numberOfTouches ?? 0) < 2
    }

    private func finishScrub() {
        guard scrubber.engaged else { return }
        let moved = scrubDrag?.moved == true
        scrubDrag = nil
        scrubber.engaged = false
        dismissScrubberAfterScroll()
        if moved { checkpoint() }
    }

    @objc private func scrubDocument(_ gesture:UILongPressGestureRecognizer) {
        // The scroll view's bounds move with the document. Measure in a fixed space.
        let location = gesture.location(in:scroll.superview)
        switch gesture.state {
        case .began:
            scroll.stopScrollingAndZooming()
            scrubDrag = PageScrubDrag(origin:location,offset:horizontalFlow ? scroll.contentOffset.x : scroll.contentOffset.y,
                                      horizontal:horizontalFlow)
            scrubber.engaged = true
            setScrubberVisible(true)
        case .changed:
            guard singleScrubTouch else { finishScrub(); return }
            guard let value = scrubDrag?.offset(at:location,range:scrubRange,travel:scrubTravel) else { return }
            var point = scroll.contentOffset
            if horizontalFlow { point.x = value } else { point.y = value }
            scroll.setContentOffset(point,animated:false)
        case .ended,.cancelled,.failed:
            finishScrub()
        default: break
        }
    }

    private func pencilContact(_ down: Bool) {
        guard pencilDown != down else { return }
        pencilDown = down
        scrubPress.isEnabled = !down
        if down {
            setScrubberVisible(false)
            pagePan = nil
            pageAfterDrag = nil
            toolEdgeDirection = nil
            scroll.stopScrollingAndZooming()
        }
        scroll.panGestureRecognizer.isEnabled = !down
        scroll.pinchGestureRecognizer?.isEnabled = !down
        fittedTurnPan.isEnabled = !down
        toolEdgePan.isEnabled = !down
    }
    private var spread = PageSpread.individual
    private var openingSearchPage:UUID?
    private var preferredPage:UUID?
    private var singleIndex = 0
    private var singleRange:Range<Int> { spread.range(containing:singleIndex,count:notebook?.pages.count ?? 0) }
    private func rebuildSingleLayout() {
        let pages = singlePage ? notebook.map { Array($0.pages[singleRange]) } ?? [] : []
        singleLayout = ContinuousLayout(pages,horizontal:horizontal,vertical:vertical,axis:axis,spread:pages.count > 1 ? .paired : .individual)
    }
    private func nextSpread(from index:Int,by delta:Int) -> Int? {
        guard let count = notebook?.pages.count else { return nil }
        let range = spread.range(containing:index,count:count)
        let next = delta > 0 ? range.upperBound : range.lowerBound-1
        return (0..<count).contains(next) ? spread.range(containing:next,count:count).lowerBound : nil
    }
    public func turn(by delta:Int) {
        guard let id = position?.pageID,let i = layout.index(of:id),let next = nextSpread(from:i,by:delta) else { return }
        jump(to:next)
    }

    private var pagePan: SinglePagePan?
    // A fitted page has no scroll range. Read the finger travel without pulling the paper off its bounds.
    private lazy var fittedTurnPan = UIPanGestureRecognizer(target:self,action:#selector(turnFittedPage(_:)))
    private var fittedDrag: SinglePagePan?
    private var usesFittedTurn: Bool { singlePage && scrubRange.span < 1 }
    private var toolEdgeDirection: Int?
    private lazy var toolEdgePan = UIPanGestureRecognizer(target:self,action:#selector(turnFromToolEdge(_:)))
    private var pageAfterDrag: UUID?
    private var singleLayout = ContinuousLayout([])
    private var visibleLayout: ContinuousLayout { singlePage ? singleLayout : layout }
    private func configureWorld() {
        let size = CGSize(width:visibleLayout.width,height:visibleLayout.height)
        scroll.setZoomScale(1,animated:false)
        world.frame = CGRect(origin:.zero,size:size)
        scroll.contentSize = size
        alignContentInsets()
    }

    private func alignContentInsets() {
        let x = max(0,scroll.bounds.width-scroll.contentSize.width)
        let y = max(0,scroll.bounds.height-scroll.contentSize.height)
        var left = x*horizontal.fraction, right = x-left
        var top = y*vertical.fraction, bottom = y-top
        if !singlePage, axis == .vertical, y == 0, let first = layout.firstBand, let last = layout.lastBand {
            let viewportHeight = scroll.bounds.height
            top = max(0,viewportHeight-first.height*scroll.zoomScale)*vertical.fraction
            bottom = max(0,viewportHeight-last.height*scroll.zoomScale)*(1-vertical.fraction)
        }
        if !singlePage, axis == .horizontal, x == 0, let first = layout.firstBand, let last = layout.lastBand {
            left = max(0,scroll.bounds.width-first.width*scroll.zoomScale)*horizontal.fraction
            right = max(0,scroll.bounds.width-last.width*scroll.zoomScale)*(1-horizontal.fraction)
        }
        let inset = UIEdgeInsets(top:top,left:left,bottom:bottom,right:right)
        if scroll.contentInset != inset { scroll.contentInset = inset }
    }
    private var resolveAsset: (String) -> URL? = { _ in nil }
    private func source(for page: NotePage) -> (String, URL)? {
        guard let hash = notebook?.hash(for:page), let url = resolveAsset(hash) else { return nil }
        return (hash,url)
    }
    // Retain at most one adjacent surface exposed at the start of a pinch.
    // Reversing direction can then reveal its already decoded ink and PDF again.
    private var pinchNeighbor: Int?
    private var surfaces = [Int: PageSurface](), pool = [PageSurface]()
    // Keep one outgoing spread visible while all visible tiles and objects of its replacement load.
    private var outgoingSpread: (cover:UIView, pages:[PageSurface])?
    private func holdDisplayedSpread() {
        guard outgoingSpread == nil, !surfaces.isEmpty, scroll.window != nil else { return }
        let cover = UIView(frame:scroll.bounds)
        cover.backgroundColor = scroll.backgroundColor
        cover.clipsToBounds = true
        cover.accessibilityElementsHidden = true
        let paper = UIView()
        paper.isUserInteractionEnabled = false
        paper.layer.anchorPoint = .zero
        paper.bounds = world.bounds
        paper.transform = world.transform
        cover.addSubview(paper)
        scroll.addSubview(cover)
        paper.layer.position = world.convert(world.bounds.origin,to:cover)
        let pages = singleRange.compactMap { surfaces.removeValue(forKey:$0) }
        for surface in pages { paper.addSubview(surface) }
        outgoingSpread = (cover,pages)
    }
    private func releaseDisplayedSpread() {
        guard let outgoing = outgoingSpread else { return }
        outgoingSpread = nil
        outgoing.cover.removeFromSuperview()
        for surface in outgoing.pages {
            surface.recycle()
            if pool.count < 2 { pool.append(surface) }
        }
    }
    private func revealSpreadIfReady() {
        guard outgoingSpread != nil, !restoring, singleRange.allSatisfy({ surfaces[$0]?.loaded == true && surfaces[$0]?.tilesReady == true }) else { return }
        releaseDisplayedSpread()
    }
    private var lastSize = CGSize.zero
    private var lastPosition: ReadingPosition?
    // Preserve the document-space reference across a sequence of UIKit size changes.
    // Feeding each pixel-rounded offset into the next resize accumulates half-pixel errors.
    private var resizeReference: (anchor: ReadingPosition, offset: CGPoint, zoom: CGFloat)?
    private var restoring = false
    private var writingColor = InkColor.graphite
    private var brush = Brush()
    private var partial = false
    public var eraserRadius = StrokeHitTarget.eraserRadius
    public var legacyEraserGlyphs: (NotePage,Stroke) async -> [HighlightGlyph]? = { _,_ in nil }
    public var onPartialErase: (UUID,[Point],Double) async -> Bool = { _,_,_ in false }
    private var selecting = false
    public var onMoveSelection: (UUID, [LayerRef], Point) -> Void = { _,_,_ in }
    private var followedInk:(page:UUID,stroke:UUID)?
    private var searchHighlight: (UUID,[PageBox])?
    private var fingerWriting = false
    private var erases = false
    public var onErase: (UUID, [UUID], [Point], Double) async -> Bool = { _,_,_,_ in false }
    private var lastFocus: (Int, Int)?
    // UIKit retains ownership of the pinch and the scroll view's zoom transform.
    // This small preview correction disappears before the final tiles are requested.
    private var pinchBand: PageBox?
    private var fitPinch = FitWidthPinch()
    private func fitPreview() -> (scale: CGFloat, center: CGPoint)? {
        guard let band = pinchBand, band.width > 0 else { return nil }
        let fit = scroll.bounds.width / band.width, raw = scroll.zoomScale
        guard (scroll.minimumZoomScale...scroll.maximumZoomScale).contains(fit) else { return nil }
        let weight = fitPinch.attraction(scale: raw, fit: fit)
        guard weight > 0 else { return nil }
        let area = visibleRect
        var center = CGPoint(x:area.midX, y:area.midY)
        // Avoid pulling a horizontally scrolling reader onto another page.
        let drift = abs(center.x - band.midX) / area.width
        let centering = min(1, max(0, (0.12 - drift) / 0.06))
        center.x += weight * centering * (band.midX - center.x)
        return (raw + weight * (fit - raw), center)
    }
    private func updateFitPreview() {
        guard pinchBand != nil else { return }
        var transform = CATransform3DIdentity
        if let fit = fitPreview() {
            let area = visibleRect, ratio = fit.scale / scroll.zoomScale
            transform = CATransform3DMakeScale(ratio,ratio,1)
            transform.m41 = area.midX - ratio * fit.center.x
            transform.m42 = area.midY - ratio * fit.center.y
        }
        if !CATransform3DEqualToTransform(world.layer.sublayerTransform,transform) {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            world.layer.sublayerTransform = transform
            CATransaction.commit()
        }
    }
    private func clearFitPreview() {
        pinchBand = nil
        fitPinch = FitWidthPinch()
        UIView.performWithoutAnimation { world.layer.sublayerTransform = CATransform3DIdentity }
    }
    private var pinchDensity: CGFloat?
    private var needsPinchRefresh = false
    private var frameLink: CADisplayLink?
    public var ready: Bool {
        pinchDensity == nil && surfaces.values.contains { !$0.isHidden } && surfaces.values.allSatisfy { $0.isHidden || ($0.tilesReady && $0.loaded) }
    }
    public var onError: (String) -> Void = { _ in }
    public var onStroke: (NotePage, Stroke) -> Void = { _,_ in }
    public var queuedInk: (UUID) -> [Stroke] = { _ in [] }

    public func presentPending(_ stroke: Stroke,on page: UUID) {
        if let panel = writingLens, panel.paper.pageID == page {
            panel.paper.discardPreview()
            panel.paper.ink.presentPending(stroke)
        }
        if let index = layout.index(of:page), let cell = surfaces[index], cell.pageID == page {
            cell.discardPreview()
            cell.ink.presentPending(stroke)
        }
    }
    public var onPosition: (ReadingPosition, Bool) -> Void = { _,_ in }
    public var onPage: (Int, Int) -> Void = { _,_ in }
    private var loadContent: ((UUID) async throws -> PageContent)?
    private var readOnly = false
    private var cursorMode = false
    private var regionSelection = false
    private var pdfSelection = false
    public var selectablePageText: ((NotePage) async -> SourceTextReader.PageText?)?
    private func configureTextSelection(_ surface:PageSurface,page:NotePage) {
        let enabled = selectablePageText != nil && page.sourceIndex != nil && !pdfSelection &&
            !imageMode && shapeKind == nil && !layersMode
        let finger = cursorMode || (!fingerWriting && !selecting && !partial && passageColor == nil)
        surface.paperSelection.configure(on:surface,page:enabled ? page.id : nil,finger:finger,pencil:cursorMode,
            immediateFingerDrag:cursorMode || textMode || readOnly || erases || regionSelection) { [weak self] in
            await self?.selectablePageText?(page)
        }
    }

    public var passageColor:InkColor?
    public var markerSelection:(NotePage,Point) async -> SourceTextReader.MarkerSelection? = { _,_ in nil }
    public var onPDFSelection: (UUID,Point,Point?,SourceTextReader.Passage?) -> Void = { _,_,_,_ in }
    public func clearPassagePreview(on page:UUID) {
        if let index = layout.index(of:page) { surfaces[index]?.clearPassagePreview() }
    }
    private var layersMode = false
    public var onLayerPick: (UUID,[PageObject],LayerRef?) -> Void = { _,_,_ in }
    private var shapeKind: ShapeKind?
    private var rulerDegrees: Double?
    public var onShapeEdit: (PageCommand) -> Void = { _ in }
    public var onShapeTap: (UUID,PageShape) -> Void = { _,_ in }
    private var imageMode = false
    public var imageURL: (String) -> URL? = { _ in nil }
    public var onImageTap: (UUID,PageImage?,Point) -> Void = { _,_,_ in }
    public var onImageMove: (UUID,PageImage,Point) -> Void = { _,_,_ in }
    public var onImageDrop: (UUID,ImageSource,Point) -> Void = { _,_,_ in }
    private var textMode = false
    public var onTextCommit: (PageCommand) async -> Bool = { _ in false }
    public var onInlineTextEditing: (InlineTextState?) -> Void = { _ in }
    public var textCopyAllowed = true {
        didSet { if oldValue != textCopyAllowed { for cell in surfaces.values { cell.text.allowsCopying = textCopyAllowed } } }
    }
    private weak var activeTextSurface: TextBoxSurface?
    public var onTextMove: (UUID,TextBox,Point) -> Void = { _,_,_ in }
    public var inlineTextDefaults = InlineTextDefaults() {
        didSet {
            guard inlineTextDefaults != oldValue else { return }
            for cell in surfaces.values { cell.text.textDefaults = inlineTextDefaults }
        }
    }

    private var openNotebook: (() -> Void)?
    public func setNotebookShortcut(_ action:(() -> Void)?) {
        let wasActive = openNotebook != nil
        openNotebook = action
        if wasActive != (action != nil) { updateKeyboardFocusAfterLayout() }
    }
    // UIKit rebuilds the system menus when the responder changes. Let SwiftUI
    // finish presenting the editor and dismissing the picker first.
    private func updateKeyboardFocusAfterLayout() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if openNotebook == nil {
                if isFirstResponder { resignFirstResponder() }
            } else if !isFirstResponder,viewIfLoaded?.window?.isKeyWindow == true,
                      presentedViewController == nil {
                becomeFirstResponder()
            }
        }
    }
    public override var canBecomeFirstResponder:Bool { openNotebook != nil }
    public override func viewDidAppear(_ animated:Bool) {
        super.viewDidAppear(animated)
        if openNotebook != nil { updateKeyboardFocusAfterLayout() }
    }
    public override var keyCommands:[UIKeyCommand]? {
        guard openNotebook != nil else { return super.keyCommands }
        return (super.keyCommands ?? []) + ["t","o"].map { key in
            let command = UIKeyCommand(input:key,modifierFlags:.command,action:#selector(chooseNotebook))
            command.discoverabilityTitle = key == "t" ? String(localized: "新标签页") : String(localized: "打开笔记")
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }
    @objc private func chooseNotebook() { openNotebook?() }

    public var onPencilAction: (UIPencilPreferredAction) -> Void = { _ in }

    public func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        routePencilAction(UIPencilInteraction.preferredTapAction)
    }

    public func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        if squeeze.phase == .ended { routePencilAction(UIPencilInteraction.preferredSqueezeAction) }
    }

    private func routePencilAction(_ action: UIPencilPreferredAction) {
        guard viewIfLoaded?.window?.isKeyWindow == true, !surfaces.values.contains(where:{ $0.ink.hasActiveInput }),
              !scroll.isDragging, !scroll.isZooming else { return }
        onPencilAction(action)
    }

    public override func loadView() {
        view = scroll
        scroll.accessibilityIdentifier = "workspace-viewport"
        scroll.addInteraction(UIPencilInteraction(delegate:self))
        scroll.backgroundColor = .secondarySystemBackground
        scroll.delegate = self
        fittedTurnPan.allowedTouchTypes = [NSNumber(value:UITouch.TouchType.direct.rawValue)]
        fittedTurnPan.delegate = self
        scroll.addGestureRecognizer(fittedTurnPan)
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        // A status-bar tap would scroll the entire notebook back to its first page.
        scroll.scrollsToTop = false
        setScrubberVisible(false)
        toolEdgePan.allowedTouchTypes = [NSNumber(value:UITouch.TouchType.direct.rawValue)]
        toolEdgePan.maximumNumberOfTouches = 1
        toolEdgePan.delaysTouchesBegan = true
        toolEdgePan.delegate = self
        scroll.addGestureRecognizer(toolEdgePan)
        scroll.delaysContentTouches = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.panGestureRecognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        scroll.pinchGestureRecognizer?.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        world.layer.anchorPoint = .zero
        scroll.addSubview(world)
        scroll.addSubview(scrubber)
        scrubber.step = { [weak self] direction in
            self?.turn(by:direction)
        }
        // A swipe should pan the paper even if it starts directly on the thumb.
        scrubPress.allowedTouchTypes = [NSNumber(value:UITouch.TouchType.direct.rawValue)]
        scrubPress.minimumPressDuration = 0.22
        scrubPress.allowableMovement = PageScrubDrag.movementTolerance
        scrubPress.delegate = self
        scroll.addGestureRecognizer(scrubPress)
        scroll.panGestureRecognizer.require(toFail:scrubPress)
    }

    public func show(_ note: Notebook, url: URL?, restoring anchor: ReadingPosition?, brush: Brush,
                     erases: Bool, selecting: Bool, partial: Bool, textMode: Bool, imageMode: Bool = false, writingColor: InkColor = .graphite, fingerWriting: Bool = false, shapeKind: ShapeKind? = nil, rulerDegrees: Double? = nil, layersMode: Bool = false, pdfSelection: Bool = false, regionSelection:Bool = false, readOnly: Bool = false, cursorMode: Bool = false, singlePage: Bool = false, spread:PageSpread = .individual, axis:ReaderScrollAxis = .vertical, horizontal:PageAxisAlignment = .center, vertical:PageAxisAlignment = .center, generation: Int,
                     assetURL: ((String) -> URL?)?, loadContent: @escaping (UUID) async throws -> PageContent) {
        self.loadContent = loadContent
        loadViewIfNeeded()
        self.readOnly = readOnly
        self.cursorMode = cursorMode
        self.regionSelection = regionSelection
        self.rulerDegrees = rulerDegrees
        self.writingColor = writingColor
        self.brush = brush; self.erases = erases
        if self.fingerWriting != fingerWriting || self.selecting != selecting || self.partial != partial || self.textMode != textMode || self.imageMode != imageMode || self.shapeKind != shapeKind || self.layersMode != layersMode || self.pdfSelection != pdfSelection || self.cursorMode != cursorMode {
            self.pdfSelection = pdfSelection
            self.cursorMode = cursorMode
            self.fingerWriting = fingerWriting
            self.layersMode = layersMode
            self.shapeKind = shapeKind
            self.imageMode = imageMode
            self.textMode = textMode
            self.partial = partial
            self.selecting = selecting
            let navigationTouches = fingerWriting || selecting || partial || textMode || imageMode || layersMode || pdfSelection || shapeKind != nil ? 2 : 1
            scroll.panGestureRecognizer.minimumNumberOfTouches = navigationTouches
            fittedTurnPan.minimumNumberOfTouches = navigationTouches
        }
        let spreadChanged = self.spread != spread
        let refitSpread = spreadChanged && notebook?.id == note.id
        let placementChanged = self.horizontal != horizontal || self.vertical != vertical
        if placementChanged && !spreadChanged && spread == .individual && self.axis == axis && notebook?.id == note.id && pageGeneration == generation && self.singlePage == singlePage {
            let prior = position
            let adjustX = self.horizontal != horizontal, adjustY = self.vertical != vertical
            if (axis == .vertical && adjustX) || (axis == .horizontal && adjustY) {
                layout = ContinuousLayout(note.pages,horizontal:horizontal,vertical:vertical,axis:axis,spread:spread)
                if !singlePage {
                    for (index,surface) in surfaces {
                        let box = layout.frames[index]
                        surface.frame.origin = CGPoint(x:box.x,y:box.y)
                    }
                }
            }
            self.horizontal = horizontal; self.vertical = vertical
            restoring = true
            alignContentInsets()
            if let prior,let index = visibleLayout.index(of:prior.pageID) {
                let frame = visibleLayout.frames[index], z = scroll.zoomScale
                var target = scroll.contentOffset
                if adjustX {
                    target.x = frame.x*z+(frame.width*z-scroll.bounds.width)*horizontal.fraction
                }
                if adjustY {
                    target.y = frame.y*z+(frame.height*z-scroll.bounds.height)*vertical.fraction
                }
                setOffset(target)
            } else { setOffset(scroll.contentOffset) }
            restoring = false; resizeReference = nil
            refresh(); checkpoint()
        }
        if notebook?.id != note.id || pageGeneration != generation || self.singlePage != singlePage || self.axis != axis || spreadChanged || (placementChanged && spread != .individual) {
            var saved = (self.singlePage != singlePage || self.axis != axis || spreadChanged || placementChanged) && notebook?.id == note.id && pageGeneration == generation ? position ?? anchor : anchor
            self.horizontal = horizontal; self.vertical = vertical
            releaseDisplayedSpread()
            self.singlePage = singlePage; self.axis = axis; self.spread = spread
            // Only the continuous reading direction gets elastic edges. The
            // other axis can still pan over genuine overflow at any zoom.
            scroll.bouncesHorizontally = !singlePage && axis == .horizontal
            scroll.bouncesVertically = !singlePage && axis == .vertical
            setScrubberVisible(false)
            pageGeneration = generation
            stopPrefetch()
            restoring = true
            pagePan = nil; fittedDrag = nil; pageAfterDrag = nil; toolEdgeDirection = nil; pinchNeighbor = nil
            surfaces.values.forEach { $0.recycle() }; surfaces.removeAll(); pool.removeAll()
            if let (id,boxes) = searchHighlight,
               notebook?.id == note.id,
               let old = notebook?.pages.first(where:{ $0.id == id }),
               let new = note.pages.first(where:{ $0.id == id }) {
                if old.mapping != new.mapping {
                    searchHighlight = (id,boxes.map { box in
                        let a = new.mapping.canonical(old.mapping.source(Point(box.x,box.y)))
                        let b = new.mapping.canonical(old.mapping.source(Point(box.maxX,box.maxY)))
                        return PageBox(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(a.x-b.x),height:abs(a.y-b.y))
                    })
                }
            } else { searchHighlight = nil }
            notebook = note; layout = ContinuousLayout(note.pages,horizontal:horizontal,vertical:vertical,axis:axis,spread:spread)
            resolveAsset = assetURL ?? { hash in hash == note.sourceHash ? url : nil }
            scroll.minimumZoomScale = 0.001; scroll.maximumZoomScale = 12; scroll.zoomScale = 1
            singleIndex = saved.flatMap { layout.index(of:$0.pageID) } ?? 0
            rebuildSingleLayout()
            preferredPage = saved?.pageID
            if refitSpread,let anchor = saved,let slot = layout.index(of:anchor.pageID) {
                saved = layout.spreadAnchor(at:slot,viewportWidth:scroll.bounds.width,viewportHeight:scroll.bounds.height,entire:true) ?? saved
            }
            configureWorld()
            lastSize = .zero; lastPosition = saved; resizeReference = nil; lastFocus = nil
            restoring = false
            view.setNeedsLayout()
        }
        for (i,surface) in surfaces where note.pages.indices.contains(i) {
            configureTextSelection(surface,page:note.pages[i])
            surface.configureReading(readOnly:readOnly,selectingPDF:pdfSelection,region:regionSelection,color:passageColor)
            if !layersMode { surface.clearObjectDrag() }
            surface.layerPicker.isHidden = !layersMode
            surface.images.editing = imageMode
            surface.ink.isUserInteractionEnabled = !readOnly && !cursorMode && !imageMode && shapeKind == nil
            surface.shapes.kind = cursorMode ? nil : shapeKind
            surface.shapes.rulerDegrees = rulerDegrees
            surface.text.editing = textMode
            surface.text.textDefaults = inlineTextDefaults
            surface.ink.eraserRadius = eraserRadius
            surface.ink.partial = partial
            surface.ink.selecting = selecting
            surface.ink.erases = erases
            surface.ink.fingerWriting = fingerWriting
            surface.ink.writingColor = writingColor
            surface.restyle(brush)
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        defer { updateScrubber() }
        let size = scroll.bounds.size
        guard notebook != nil, size.width > 0, size.height > 0, !restoring else { return }
        if size != lastSize {
            clearFitPreview()
            releaseDisplayedSpread()
            let anchor = resizeReference?.anchor ?? lastPosition
            restoring = true
            let fit = min(scroll.maximumZoomScale, size.width / max(1, visibleLayout.fitWidth))
            let initial = lastSize == .zero
            lastSize = size
            scroll.minimumZoomScale = min(1, fit) * 0.75
            if let anchor, layout.index(of: anchor.pageID) != nil {
                apply(anchor)
                resizeReference = (anchor, scroll.contentOffset, scroll.zoomScale)
            }
            else if initial { scroll.setZoomScale(fit,animated:false); alignContentInsets(); setOffset(.zero) }
            restoring = false
        }
        if let target = openingSearchPage, let i = layout.index(of:target),
           let (page,boxes) = searchHighlight, page == target, let box = boxes.first {
            openingSearchPage = nil
            if position?.pageID != target {
                // When several small pages fit together, clamping at the document edge
                // can leave the viewport center on the neighbor of the selected match.
                let frame = layout.frames[i]
                let fit = axis == .vertical ? size.height/frame.height : size.width/frame.width
                navigate(to:ReadingPosition(pageID:target,point:box.center,alignment:Point(0.5,0.5),
                                            zoom:max(scroll.zoomScale,fit)))
            }
        }
        viewportChanged()
    }

    private var visibleRect: CGRect { world.convert(scroll.bounds, from: scroll) }
    private func pageBox(_ rect: CGRect) -> PageBox {
        PageBox(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }
    public var position: ReadingPosition? { visibleLayout.position(in:pageBox(visibleRect),zoom:scroll.zoomScale,preferred:preferredPage) }

    /// Layout can center a page that now fits on screen. Retain the user's last
    /// requested anchor until an actual pan or zoom changes the applied view.
    public var readingAnchorToSave:ReadingPosition? {
        if let reference = resizeReference,reference.offset == scroll.contentOffset,
           reference.zoom == scroll.zoomScale,position?.pageID == reference.anchor.pageID {
            return reference.anchor
        }
        return position
    }

    private func apply(_ anchor: ReadingPosition) {
        preferredPage = anchor.pageID
        if singlePage,let index = layout.index(of:anchor.pageID),!singleRange.contains(index) {
            holdDisplayedSpread()
            singleIndex = index
            let previousSize = CGSize(width:singleLayout.width,height:singleLayout.height)
            rebuildSingleLayout()
            if previousSize != CGSize(width:singleLayout.width,height:singleLayout.height) { configureWorld() }
            scroll.minimumZoomScale = min(1,scroll.bounds.width/max(1,singleLayout.width))*0.75
        }
        if anchor.zoom < scroll.minimumZoomScale,let index = layout.index(of:anchor.pageID),
           let band = layout.boundsOfSpread(containing:index),band.height > 0, scroll.bounds.height > 0 {
            scroll.minimumZoomScale = min(scroll.minimumZoomScale,scroll.bounds.height/band.height)
        }
        scroll.setZoomScale(min(scroll.maximumZoomScale, max(scroll.minimumZoomScale, anchor.zoom)), animated: false)
        let zoom = scroll.zoomScale
        let viewport = CGSize(width: scroll.bounds.width/zoom, height: scroll.bounds.height/zoom)
        alignContentInsets()
        if let origin = visibleLayout.origin(for: anchor, visibleWidth: viewport.width, visibleHeight: viewport.height) {
            setOffset(CGPoint(x: origin.x*zoom, y: origin.y*zoom))
        }
    }
    private func constrainedOffset(_ target:CGPoint) -> CGPoint {
        let inset = scroll.contentInset
        let x = min(max(-inset.left,target.x),max(-inset.left,scroll.contentSize.width-scroll.bounds.width+inset.right))
        let y = min(max(-inset.top,target.y),max(-inset.top,scroll.contentSize.height-scroll.bounds.height+inset.bottom))
        return CGPoint(x:x,y:y)
    }
    private func setOffset(_ target: CGPoint) {
        scroll.setContentOffset(constrainedOffset(target),animated:false)
    }
    public func jump(to index: Int) {
        guard let notebook, layout.frames.indices.contains(index) else { return }
        if spread != .individual,let group = layout.spreadAnchor(at:index,viewportWidth:scroll.bounds.width,viewportHeight:scroll.bounds.height,entire:true),
           let current = layout.index(of:position?.pageID ?? notebook.pages[index].id),
           let from = layout.spreadAnchor(at:current,viewportWidth:scroll.bounds.width,viewportHeight:scroll.bounds.height,entire:true),
           scroll.zoomScale <= from.zoom*1.02 {
            navigate(to:group); return
        }
        let frame = layout.frames[index]
        let viewportHeight = scroll.bounds.height/scroll.zoomScale
        // On a tall page, jumping to its beginning keeps the start of the page readable.
        let y = frame.height > viewportHeight ? 0 : vertical.fraction
        let x = axis == .horizontal && frame.width*scroll.zoomScale > scroll.bounds.width ? 0 : horizontal.fraction
        navigate(to:ReadingPosition(pageID:notebook.pages[index].id,
                                    point:Point(frame.width*x,frame.height*y),
                                    alignment:Point(x,y),zoom:scroll.zoomScale))
    }
    public func zoomToTextBox(_ box:TextBox,on page:UUID) {
        guard let index = layout.index(of:page) else { return }
        let frame = layout.frames[index]
        let bounds = box.frame.rotatedBounds(box.rotation)
        _ = fitRegion(on:page,from:Point(frame.x+bounds.x,frame.y+bounds.y),
                      to:Point(frame.x+bounds.maxX,frame.y+bounds.maxY))
    }

    public func fitRegion(on page:UUID,from start:Point,to end:Point) -> Bool {
        guard let index = layout.index(of:page) else { return false }
        let frame = layout.frames[index]
        guard let anchor = ReadingPosition.fittingRegion(on:page,from:start,to:end,pageWidth:frame.width,pageHeight:frame.height,
                                                         viewportWidth:scroll.bounds.width,viewportHeight:scroll.bounds.height) else { return false }
        navigate(to:anchor)
        return true
    }

    public func fitCurrentPageToHeight() {
        guard let current = position,let anchor = layout.heightFitAnchor(for:current,
            viewportWidth:scroll.bounds.width,viewportHeight:scroll.bounds.height) else { return }
        navigate(to:anchor)
    }

    public func fitCurrentPage(entire: Bool) {
        guard let anchor = position, let index = layout.index(of:anchor.pageID) else { return }
        let frame = layout.frames[index]
        if spread != .individual,let group = layout.spreadAnchor(at:index,viewportWidth:scroll.bounds.width,viewportHeight:scroll.bounds.height,entire:entire) {
            navigate(to:group); return
        }
        let widthScale = scroll.bounds.width/frame.width
        let zoom = entire ? min(widthScale,scroll.bounds.height/frame.height) : widthScale
        let center = Point(frame.width/2,entire ? frame.height/2 : anchor.point.y)
        navigate(to:ReadingPosition(pageID:anchor.pageID,point:center,alignment:Point(0.5,0.5),zoom:zoom))
    }

    public func navigate(to anchor: ReadingPosition) {
        guard anchor.isValid, layout.index(of: anchor.pageID) != nil else { return }
        setScrubberVisible(false)
        if scroll.isDecelerating { scroll.stopScrollingAndZooming() }
        resizeReference = nil
        lastPosition = anchor
        restoring = true; apply(anchor); restoring = false
        outgoingSpread?.cover.frame = scroll.bounds
        refresh(); checkpoint()
    }
    public func checkpoint() {
        if let anchor = readingAnchorToSave,!restoring,lastSize != .zero { onPosition(anchor,true) }
    }
    public var onSelectionChange: () -> Void = {}
    public func lockedObjects(on page:UUID) -> Set<LayerRef> {
        guard let index = layout.index(of:page), let cell = surfaces[index], cell.pageID == page else { return [] }
        return cell.lockedRefs
    }

    private var inspectedPage:UUID?
    private var inspectedRef:LayerRef?
    public func showLayerSelection(on page:UUID?,ref:LayerRef?) {
        guard inspectedPage != page || inspectedRef != ref else { return }
        if let inspectedPage,let index = layout.index(of:inspectedPage) { surfaces[index]?.inspectedObject = nil }
        inspectedPage = page
        inspectedRef = ref
        if let page,let index = layout.index(of:page) { surfaces[index]?.inspectedObject = ref }
    }

    public func objectLink(on page:UUID,at point:Point) -> ObjectLink? {
        guard let index = layout.index(of:page), let surface = surfaces[index], surface.loaded else { return nil }
        return surface.objectLink(at:point)
    }

    public var objectSelection: (page: UUID, refs: [LayerRef])? {
        for cell in surfaces.values where !cell.isHidden && cell.loaded && cell.ink.selecting {
            if let page = cell.pageID, !cell.ink.lasso.selected.isEmpty { return (page,cell.ink.lasso.selected) }
        }
        return nil
    }

    public var selectedViewportBounds: CGRect? {
        for surface in surfaces.values where surface.loaded && !surface.isHidden && surface.ink.selecting {
            let lasso = surface.ink.lasso
            if !lasso.selected.isEmpty {
                let box = lasso.convert(lasso.selectionBox,to:view).intersection(view.bounds)
                if !box.isNull { return box.offsetBy(dx:-view.bounds.minX,dy:-view.bounds.minY) }
            }
        }
        return nil
    }

    public func selectionColors(on page:UUID,refs:[LayerRef]) -> Set<InkColor> {
        guard let index = layout.index(of:page),let surface = surfaces[index],surface.pageID == page else { return [] }
        return surface.ink.lasso.selected == refs ? surface.ink.lasso.colors : []
    }

    public var selectionTransformBounds:CGRect? {
        guard let selection = objectSelection,let index = layout.index(of:selection.page),let surface = surfaces[index] else { return nil }
        let lasso = surface.ink.lasso
        guard !lasso.transformBounds.isNull else { return nil }
        return lasso.convert(lasso.transformBounds,to:view).offsetBy(dx:-view.bounds.minX,dy:-view.bounds.minY)
    }

    public func previewSelectionResize(page:UUID,refs:[LayerRef],factor:CGFloat) -> CGFloat? {
        guard let index = layout.index(of:page),let cell = surfaces[index],cell.pageID == page else { return nil }
        return cell.previewResize(factor,refs:refs)
    }

    public func endSelectionResize(page:UUID) {
        guard let index = layout.index(of:page),let cell = surfaces[index],cell.pageID == page else { return }
        cell.endResizePreview()
    }

    public func beginObjectDrag(page: UUID,refs: [LayerRef],move: @escaping (Point) -> Void) throws {
        guard let index = layout.index(of:page), let surface = surfaces[index], surface.pageID == page else {
            throw NoteError.invalid("请先滚动到选区所在页面")
        }
        try surface.beginObjectDrag(refs,move:move)
    }

    public func reloadVisibleInk() {
        guard let loadContent else { return }
        writingLens?.paper.reload(loadContent)
        for surface in surfaces.values { surface.reload(loadContent) }
    }
    public func reloadInk(on id: UUID, select ids: [LayerRef] = []) {
        if let loadContent, let index = layout.index(of:id) {
            surfaces[index]?.reload(loadContent,select:ids)
            if writingLens?.paper.pageID == id { writingLens?.paper.reload(loadContent) }
        }
    }
    private func publishFocus() {
        guard let anchor = position, let index = layout.index(of: anchor.pageID) else { return }
        let count = surfaces[index]?.strokes.count ?? 0
        if lastFocus?.0 != index || lastFocus?.1 != count {
            lastFocus = (index,count)
            onPage(index,count)
        }
    }
    private func refresh() {
        guard !restoring, lastSize == scroll.bounds.size, lastSize != .zero,
              let notebook, let loadContent, let window = scroll.window else { return }
        if let reference = resizeReference, reference.offset != scroll.contentOffset || reference.zoom != scroll.zoomScale {
            resizeReference = nil
        }
        let area = visibleRect
        let range = singlePage ? singleRange : layout.visible(in:pageBox(area))
        if let old = pinchNeighbor, range.contains(old) || (old != range.lowerBound-1 && old != range.upperBound) { pinchNeighbor = nil }
        if pinchDensity != nil, pinchNeighbor == nil, !singlePage, !range.isEmpty {
            pinchNeighbor = [range.lowerBound-1,range.upperBound].first { surfaces[$0] != nil }
        }
        for i in surfaces.keys where !range.contains(i) {
            if i == pinchNeighbor { surfaces[i]?.isHidden = true; continue }
            if let cell = surfaces[i],cell.text.hasDraft {
                cell.text.finishEditing()
                if cell.text.hasDraft { continue }
            }
            if let cell = surfaces.removeValue(forKey: i) {
                cell.recycle()
                if pool.count < 2 { pool.append(cell) }
            }
        }
        let target = CGFloat(TileKey.deviceDensity(zoom:Double(scroll.zoomScale),
                                                   screenScale:Double(window.screen.scale)))
        // PDF bitmaps have a tighter working-set limit than vector objects.
        // Keep the annotation scale independent when PDF preview tiles change level.
        func previewDensity(limit: CGFloat) -> CGFloat {
            guard var preview = pinchDensity else { return target }
            while preview > limit*target { preview = ceil(preview*4)/8 }
            return preview
        }
        let density = previewDensity(limit:2)
        let annotationDensity = previewDensity(limit:4)
        for i in range {
            let box = singlePage ? singleLayout.frames[i-singleRange.lowerBound] : layout.frames[i], page = notebook.pages[i]
            let frame = CGRect(x: box.x, y: box.y, width: box.width, height: box.height)
            let cell: PageSurface
            if let existing = surfaces[i] { cell = existing; cell.isHidden = false }
            else {
                if let reused = pool.popLast() { cell = reused }
                else { cell = PageSurface() }
                cell.isHidden = false
                surfaces[i] = cell
                cell.onContact = { [weak self] in
                    guard let self,self.spread != .individual,self.preferredPage != page.id else { return }
                    self.preferredPage = page.id
                    self.resizeReference = nil
                    self.publishFocus()
                    self.checkpoint()
                }
                cell.frame = frame; world.addSubview(cell)
                cell.failure = { [weak self,weak cell] message in
                    guard let self,let cell,surfaces[i] === cell,cell.pageID == page.id else { return }
                    releaseDisplayedSpread()
                    onError(message)
                }
                cell.ink.failure = cell.failure
                cell.onBeginInk = { [weak self] in self?.beginInk() }
                cell.ink.onPencilContact = { [weak self] down in self?.pencilContact(down) }
                cell.ink.isAccessibilityElement = true
                cell.ink.accessibilityLabel = String(localized: "第 \(i+1) 页书写区域")
                cell.ink.accessibilityIdentifier = "canvas-page-\(i+1)"
                cell.ink.accessibilityTraits = .allowsDirectInteraction
                cell.configureReading(readOnly:readOnly,selectingPDF:pdfSelection,region:regionSelection,color:passageColor)
                configureTextSelection(cell,page:page)
                cell.textPicker.accessibilityIdentifier = "pdf-selection-page-\(i+1)"
                cell.textPicker.accessibilityLabel = String(localized: "第 \(i+1) 页原文选择")
                cell.markerSelection = { [weak self] start in await self?.markerSelection(page,start) }
                cell.selectPDF = { [weak self] start,end,preview in self?.onPDFSelection(page.id,start,end,preview) }
                cell.layerPicker.isHidden = !layersMode
                cell.inspectedObject = inspectedPage == page.id ? inspectedRef : nil
                cell.layerPicker.accessibilityIdentifier = "layers-page-\(i+1)"
                cell.layerPicker.accessibilityLabel = String(localized: "第 \(i+1) 页图层")
                cell.pick = { [weak self,weak cell] objects,hit in
                    guard cell?.loaded == true, cell?.pageID == page.id else { return }
                    self?.onLayerPick(page.id,objects,hit)
                }
                cell.images.editing = imageMode
                cell.ink.isUserInteractionEnabled = !readOnly && !cursorMode && !imageMode && shapeKind == nil
                cell.shapes.kind = shapeKind
                cell.shapes.rulerDegrees = rulerDegrees
                cell.shapes.accessibilityIdentifier = "shape-page-\(i+1)"
                cell.shapes.commit = { [weak self,weak cell] prior,after in
                    guard cell?.loaded == true, cell?.pageID == page.id else { return }
                    if let prior {
                        self?.onShapeEdit(.moveShape(page:page.id,before:prior,delta:Point(after.start.x-prior.start.x,after.start.y-prior.start.y)))
                    } else { self?.onShapeEdit(.createShape(page:page.id,object:after)) }
                }
                cell.shapes.select = { [weak self,weak cell] shape in
                    guard cell?.loaded == true, cell?.pageID == page.id else { return }
                    self?.onShapeTap(page.id,shape)
                }
                cell.images.url = imageURL
                cell.images.accessibilityIdentifier = "image-page-\(i+1)"
                cell.images.tapObject = { [weak self,weak cell] object,point in
                    guard cell?.loaded==true, cell?.pageID==page.id else { return }
                    self?.onImageTap(page.id,object,point)
                }
                cell.images.move = { [weak self,weak cell] object,point in
                    guard cell?.loaded==true, cell?.pageID==page.id else { return }
                    self?.onImageMove(page.id,object,point)
                }
                cell.images.drop = { [weak self,weak cell] source,point in
                    guard cell?.loaded==true, cell?.pageID==page.id else { return }
                    self?.onImageDrop(page.id,source,point)
                }
                cell.images.failure = cell.failure
                cell.text.editing = textMode
                cell.text.textDefaults = inlineTextDefaults
                cell.text.accessibilityIdentifier = "text-page-\(i+1)"
                cell.text.accessibilityLabel = String(localized: "第 \(i+1) 页文字区域")
                cell.text.page = page
                cell.text.commit = onTextCommit
                cell.text.allowsCopying = textCopyAllowed
                cell.text.presentSelectionFormat = { [weak self] field,range in
                    if let self { field.showFormat(from:self,selection:range) }
                }
                cell.text.editingChanged = { [weak self,weak text = cell.text] in
                    guard let self,let text else { return }
                    if text.hasDraft { activeTextSurface = text }
                    else if activeTextSurface === text { activeTextSurface = nil }
                    cell.paperSelection.setSuspended(text.hasDraft)
                    onInlineTextEditing(activeTextSurface?.editorState)
                }
                cell.text.failure = cell.failure
                cell.text.zoomToBox = { [weak self,weak cell] box in
                    guard let self,cell?.pageID == page.id else { return }
                    self.zoomToTextBox(box,on:page.id)
                }
                cell.ink.eraserRadius = eraserRadius
                cell.ink.legacyGlyphs = { [weak self] stroke in await self?.legacyEraserGlyphs(page,stroke) }
                cell.ink.partial = partial
                cell.ink.submitErase = { [weak self,weak cell] trail,radius,ids in
                    guard let self, let cell, cell.pageID == page.id else { return }
                    if let ids { _ = await self.onErase(page.id,ids,trail,radius) }
                    else { _ = await self.onPartialErase(page.id,trail,radius) }
                    await cell.waitForDisplayedContent()
                }
                cell.ink.selecting = selecting
                cell.ink.onSelectionChange = { [weak self] in self?.onSelectionChange() }
                cell.ink.lasso.began = { [weak self, weak cell] in
                    guard let self else { return }
                    for other in self.surfaces.values where other !== cell { other.ink.lasso.reset() }
                }
                cell.ink.lasso.move = { [weak self,weak cell] ids, delta in
                    guard cell?.pageID == page.id, cell?.loaded == true else { return }
                    self?.onMoveSelection(page.id,ids,delta)
                }
                cell.ink.erases = erases
                cell.queuedInk = { [weak self] page in self?.queuedInk(page) ?? [] }
                cell.ink.committed = { [weak self] stroke in self?.onStroke(page, stroke) }
                cell.followedStrokeID = followedInk?.page == page.id ? followedInk?.stroke : nil
                cell.onLoaded = { [weak self] in self?.publishFocus(); self?.revealSpreadIfReady() }
                cell.onTilesReady = { [weak self] in self?.revealSpreadIfReady() }
                cell.ink.fingerWriting = fingerWriting
                cell.ink.writingColor = writingColor
                cell.restyle(brush); cell.bind(page,url:source(for:page)?.1,load:loadContent)
                if let (id,boxes) = searchHighlight, id == page.id { cell.highlight(boxes) }
            }
            var local = frame.intersection(area).offsetBy(dx:-frame.minX,dy:-frame.minY)
            if pinchDensity != nil && !local.isNull {
                if cell.covers(local,at:density,annotationDensity:annotationDensity) { continue }
                if cell.coverExposedPaper() {
                    continue
                }
                // Refill in small stable bands as the gesture exposes more paper.
                let step = 96/density
                let left = floor(local.minX/step)*step, top = floor(local.minY/step)*step
                local = CGRect(x:left,y:top,width:ceil(local.maxX/step)*step-left,
                               height:ceil(local.maxY/step)*step-top).intersection(cell.bounds)
            }
            cell.render(page: page, source: source(for:page), area: local,
                        density:density, annotationDensity:annotationDensity, renderer:renderer)
        }
        revealSpreadIfReady()
        if pinchDensity == nil { schedulePrefetch(range:range,area:area,density:density,note:notebook) }
        updateWritingLens()
        publishFocus()
        if pinchDensity == nil,let anchor = readingAnchorToSave,anchor != lastPosition {
            lastPosition = anchor
            onPosition(anchor,false)
        }
        alignVisiblePagesToDevicePixels()
    }
    public func showWritingLens(_ enabled:Bool) {
        if !enabled {
            if let writingLens {
                writingLens.remove(); self.writingLens = nil
                scroll.removeGestureRecognizer(aimLens)
            }
            return
        }
        if writingLens == nil {
            let panel = WritingLens()
            writingLens = panel; view.addSubview(panel)
            aimLens.allowedTouchTypes = [NSNumber(value:UITouch.TouchType.direct.rawValue)]
            aimLens.cancelsTouchesInView = false
            scroll.addGestureRecognizer(aimLens)
            panel.close = { [weak self] in self?.onCloseWritingLens() }
            panel.changed = { [weak self] in self?.updateWritingLens() }
            panel.paper.failure = { [weak self] in self?.onError($0) }
            panel.paper.ink.failure = panel.paper.failure
            panel.paper.onBeginInk = { [weak self] in self?.beginInk() }
            panel.paper.ink.onPencilContact = { [weak self] in self?.pencilContact($0) }
            panel.paper.queuedInk = { [weak self] in self?.queuedInk($0) ?? [] }
            panel.paper.ink.committed = { [weak self,weak panel] stroke in
                guard let self,let page = panel?.displayedPage else { return }
                onStroke(page,stroke)
            }
        }
        updateWritingLens()
    }

    @objc private func placeWritingLens(_ gesture:UITapGestureRecognizer) {
        guard let anchor = position,let i = layout.index(of:anchor.pageID),let main = surfaces[i] else { return }
        let p = gesture.location(in:main)
        if main.bounds.contains(p) { writingLens?.aim(at:p) }
    }

    private func updateWritingLens() {
        guard let panel = writingLens else { return }
        guard !readOnly,let anchor = position,let i = layout.index(of:anchor.pageID),
              let page = notebook?.pages[i],let main = surfaces[i],let loadContent else { panel.isHidden = true; return }
        panel.isHidden = false
        let width = min(720,max(1,view.bounds.width-24))
        let height = min(236,max(108,view.bounds.height*0.29))
        panel.frame = CGRect(x:view.bounds.midX-width/2,
                             y:view.bounds.minY+max(0,view.bounds.height-height-view.safeAreaInsets.bottom-58),
                             width:width,height:height)
        if aimLens.isEnabled == fingerWriting { aimLens.isEnabled = !fingerWriting }
        panel.paper.images.url = imageURL
        panel.paper.ink.fingerWriting = fingerWriting
        panel.paper.ink.writingColor = writingColor
        panel.paper.restyle(brush)
        panel.show(page:page,in:main,anchor:anchor.point,readerScale:scroll.zoomScale,source:source(for:page),renderer:renderer,load:loadContent)
    }

    private func stopPrefetch() {
        prefetchTask?.cancel(); prefetchTask = nil; plannedKeys.removeAll()
    }

    private func schedulePrefetch(range: Range<Int>, area: CGRect, density: CGFloat, note: Notebook) {
        guard !range.isEmpty else { stopPrefetch(); return }
        let location = axis == .vertical ? area.minY : area.minX
        if location != lastScrollPosition { forward = location > lastScrollPosition; lastScrollPosition = location }
        let candidates = forward ? [range.upperBound,range.lowerBound-1] : [range.lowerBound-1,range.upperBound]
        let side = CGFloat(TileKey.side)/density
        var keys = [TileKey]()
        for i in candidates where note.pages.indices.contains(i) {
            let page = note.pages[i], frame = layout.frames[i]
            guard let index = page.sourceIndex, let hash = note.hash(for:page) else { continue }
            let horizontal = axis == .horizontal
            let span = horizontal ? frame.height : frame.width
            let depth = horizontal ? frame.width : frame.height
            let cross = horizontal ? area.midY-frame.y : area.midX-frame.x
            let cols = max(1,TileKey.tileCount(length:span,density:density))
            let center = min(cols-1,max(0,Int(floor(cross/side))))
            let row = i < range.lowerBound ? max(0,TileKey.tileCount(length:depth,density:density)-1) : 0
            for col in center..<min(cols,center+2) {
                if let key = try? TileKey(sourceHash:hash, page:index, mapping:page.mapping, column:horizontal ? row : col, row:horizontal ? col : row, density:density, originalMapping:page.originalMapping) {
                    keys.append(key)
                }
            }
        }
        guard keys != plannedKeys else { return }
        stopPrefetch(); plannedKeys = keys
        prefetchTask = Task(priority: .utility) { [weak self, renderer] in
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
                for key in keys {
                    while self?.ready == false { try await Task.sleep(nanoseconds: 30_000_000) }
                    guard self != nil else { return }
                    try Task.checkCancellation()
                    guard let url = self?.resolveAsset(key.sourceHash) else { return }
                    _ = try await renderer.tile(key, at:url)
                    try Task.checkCancellation()
                    self?.prefetched += 1
                    try await Task.sleep(nanoseconds: 60_000_000)
                }
            } catch is CancellationError { }
            catch { self?.onError(error.localizedDescription) }
        }
    }

    public func followAudioStroke(on page:UUID?, stroke:Stroke?) {
        if let previous = followedInk, let index = layout.index(of:previous.page) {
            surfaces[index]?.followedStrokeID = nil
        }
        followedInk = nil
        guard let page,let stroke,let index = layout.index(of:page) else { return }
        followedInk = (page,stroke.id)
        let center = PageObject.ink(stroke).visualBounds.center
        let point = CGPoint(x:center.x,y:center.y)
        let visible = surfaces[index].map { !$0.isHidden && visibleRect.contains($0.convert(point,to:world)) } ?? false
        if !visible && !hasActivePageInteraction {
            navigate(to:ReadingPosition(pageID:page,point:center,alignment:Point(0.5,0.5),zoom:scroll.zoomScale))
        }
        surfaces[index]?.followedStrokeID = stroke.id
    }

    public func revealAudioCue(on page:UUID,stroke:Stroke?) {
        guard let index = layout.index(of:page) else { return }
        guard let stroke else { jump(to:index); return }
        let box = PageObject.ink(stroke).visualBounds
        navigate(to:ReadingPosition(pageID:page,point:box.center,alignment:Point(0.5,0.5),zoom:scroll.zoomScale))
        if let cell = surfaces[index],cell.pageID == page { cell.indicateRecordedStroke(stroke) }
    }

    public func revealSearch(on page: UUID, boxes: [PageBox]) {
        guard let box = boxes.first, layout.index(of:page) != nil else { return }
        highlight(on:page,boxes:boxes)
        navigate(to:ReadingPosition(pageID:page,point:Point(box.x+box.width/2,box.y+box.height/2),
                                    alignment:Point(0.5,0.5),zoom:scroll.zoomScale))
        if let index = layout.index(of:page) { surfaces[index]?.highlight(boxes) }
    }

    public func highlightOnOpen(page:UUID,boxes:[PageBox]) {
        highlight(on:page,boxes:boxes)
        openingSearchPage = page
        view.setNeedsLayout()
    }

    public func highlight(on page: UUID, boxes: [PageBox]) {
        clearSearch()
        searchHighlight = (page,boxes)
        if let index = layout.index(of:page) { surfaces[index]?.highlight(boxes) }
    }

    public func clearSearch() {
        openingSearchPage = nil
        searchHighlight = nil
        for cell in surfaces.values { cell.highlight([]) }
    }

    public func selectThumbnail(_ id: UUID) {
        if let index = layout.index(of: id) { jump(to:index) }
    }

    private func startDisplayLink() {
        guard frameLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(frameTick(_:)))
        if let screen = view.window?.screen {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: Float(screen.maximumFramesPerSecond),
                                                            preferred: Float(screen.maximumFramesPerSecond))
        }
        link.add(to: .main, forMode: .common); frameLink = link
    }
    @objc private func frameTick(_ link: CADisplayLink) {
        if needsPinchRefresh { needsPinchRefresh = false; refresh() }
    }
    private func stopDisplayLink() {
        frameLink?.invalidate(); frameLink = nil
    }
    private var horizontalFlow: Bool { axis == .horizontal }
    private func pageDrag(_ gesture: UIPanGestureRecognizer) -> SinglePagePan {
        let horizontal = horizontalFlow, inset = scroll.contentInset
        let offset = horizontal ? scroll.contentOffset.x : scroll.contentOffset.y
        let length = horizontal ? scroll.bounds.width : scroll.bounds.height
        let leading = horizontal ? -inset.left : -inset.top
        let extent = horizontal ? scroll.contentSize.width+inset.right : scroll.contentSize.height+inset.bottom
        let point = gesture.location(in:scroll), motion = gesture.translation(in:scroll)
        let start = (horizontal ? point.x-motion.x : point.y-motion.y)-offset
        let fit = scroll.bounds.width/max(1,singleLayout.width)
        return SinglePagePan(start:start,length:length,before:offset-leading,after:extent-length-offset,
                             readingScale:scroll.zoomScale <= fit*1.015)
    }
    private func destination(for drag:SinglePagePan,gesture:UIPanGestureRecognizer) -> UUID? {
        guard singlePage, pinchDensity == nil, let notebook else { return nil }
        let pan = gesture.translation(in:scroll), speed = gesture.velocity(in:scroll)
        guard let delta = drag.pageDelta(travel:horizontalFlow ? pan.x : pan.y,cross:horizontalFlow ? pan.y : pan.x,
                                         velocity:horizontalFlow ? speed.x : speed.y) else { return nil }
        return nextSpread(from:singleIndex,by:delta).map { notebook.pages[$0].id }
    }
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === fittedTurnPan {
            return usesFittedTurn && !pencilDown && pinchDensity == nil && touch.type == .direct
        }
        if gestureRecognizer === scrubPress {
            guard touch.type == .direct, scrubber.acceptsTouch(at:touch.location(in:scrubber)) else { return false }
            // Give a press near the end of the visibility timeout time to complete.
            dismissScrubberAfterScroll()
            return true
        }
        guard gestureRecognizer === toolEdgePan, singlePage, scroll.panGestureRecognizer.minimumNumberOfTouches > 1,
              touch.type == .direct, let notebook else { return false }
        let point = touch.location(in:scroll)
        let start = horizontalFlow ? point.x-scroll.bounds.minX : point.y-scroll.bounds.minY
        let length = horizontalFlow ? scroll.bounds.width : scroll.bounds.height
        if singleRange.lowerBound > 0 && start <= SinglePagePan.edgeWidth { toolEdgeDirection = -1 }
        else if singleRange.upperBound < notebook.pages.count && start >= length-SinglePagePan.edgeWidth { toolEdgeDirection = 1 }
        else { toolEdgeDirection = nil }
        return toolEdgeDirection != nil
    }
    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === scrubPress {
            return singleScrubTouch && scrubber.acceptsTouch(at:scrubPress.location(in:scrubber))
        }
        if gestureRecognizer === fittedTurnPan {
            let v = fittedTurnPan.velocity(in:scroll)
            return usesFittedTurn && pinchDensity == nil && (horizontalFlow ? abs(v.x) > abs(v.y)*1.15 : abs(v.y) > abs(v.x)*1.15)
        }
        guard gestureRecognizer === toolEdgePan else { return true }
        // UIKit can report zero accumulated translation while deciding whether
        // to begin, even though the initial finger velocity is already available.
        let pan = toolEdgePan.velocity(in:scroll)
        let primary = horizontalFlow ? pan.x : pan.y, cross = horizontalFlow ? pan.y : pan.x
        return abs(primary) > abs(cross)*1.15 && toolEdgeDirection == (primary > 0 ? -1 : 1)
    }
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        gestureRecognizer === toolEdgePan && other.view?.isDescendant(of:world) == true
    }
    public func gestureRecognizer(_ gestureRecognizer:UIGestureRecognizer,shouldRecognizeSimultaneouslyWith other:UIGestureRecognizer) -> Bool {
        gestureRecognizer === fittedTurnPan && (other === scroll.panGestureRecognizer || other === scroll.pinchGestureRecognizer)
    }
    @objc private func turnFittedPage(_ gesture:UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            fittedDrag = pageDrag(gesture)
        case .ended:
            defer { fittedDrag = nil }
            if let fittedDrag,let id = destination(for:fittedDrag,gesture:gesture),let index = layout.index(of:id) { jump(to:index) }
        case .cancelled,.failed: fittedDrag = nil
        default: break
        }
    }
    @objc private func turnFromToolEdge(_ gesture:UIPanGestureRecognizer) {
        guard gesture.state == .ended, let delta = toolEdgeDirection else { return }
        toolEdgeDirection = nil
        guard singlePage, pinchDensity == nil, let notebook else { return }
        let pan = gesture.translation(in:scroll)
        let along = horizontalFlow ? pan.x : pan.y, cross = horizontalFlow ? pan.y : pan.x
        guard let next = nextSpread(from:singleIndex,by:delta) else { return }
        if -along*CGFloat(delta) >= 44, abs(along) > abs(cross)*1.15, notebook.pages.indices.contains(next) {
            jump(to:next)
        }
    }
    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        setScrubberVisible(true)
        if scroll.pinchGestureRecognizer?.numberOfTouches ?? 0 < 2 { pinchNeighbor = nil }
        startDisplayLink()
        pageAfterDrag = nil
        pagePan = singlePage && !usesFittedTurn && pinchDensity == nil ? pageDrag(scroll.panGestureRecognizer) : nil
    }
    public func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                          targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard let pagePan else { return }
        pageAfterDrag = destination(for:pagePan,gesture:scroll.panGestureRecognizer)
        if pageAfterDrag != nil { targetContentOffset.pointee = scroll.contentOffset }
    }
    private func finishPageDrag() {
        let destination = pageAfterDrag
        pagePan = nil
        pageAfterDrag = nil
        if singlePage, let destination, let index = layout.index(of:destination) { jump(to:index) }
    }
    public func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        releaseDisplayedSpread()
        if let pinch = scroll.pinchGestureRecognizer, pinch.numberOfTouches >= 2,
           let page = position?.pageID, let index = visibleLayout.index(of:page) {
            pinchBand = visibleLayout.boundsOfSpread(containing:index)
        }
        setScrubberVisible(false)
        stopPrefetch()
        pagePan = nil; fittedDrag = nil; pageAfterDrag = nil
        pinchDensity = ceil(scroll.zoomScale*(scroll.window?.screen.scale ?? 1)*8)/8
        updateScrubber()
        startDisplayLink()
    }
    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { dismissScrubberAfterScroll() }
        guard pinchDensity == nil else { return }
        if pageAfterDrag != nil || !decelerate {
            finishPageDrag(); alignVisiblePagesToDevicePixels(); stopDisplayLink(); checkpoint()
        }
    }
    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        dismissScrubberAfterScroll()
        if pinchDensity == nil {
            finishPageDrag(); alignVisiblePagesToDevicePixels(); stopDisplayLink(); checkpoint()
        }
    }
    public func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        let fit = fitPreview()
        clearFitPreview()
        if let fit {
            scroll.setZoomScale(fit.scale,animated:false)
            alignContentInsets()
            setOffset(CGPoint(x:fit.center.x*scroll.zoomScale-scroll.bounds.width/2,
                              y:fit.center.y*scroll.zoomScale-scroll.bounds.height/2))
        }
        pinchDensity = nil; needsPinchRefresh = false
        refresh()
        alignVisiblePagesToDevicePixels()
        updateScrubber()
        if !scrollView.isDragging && !scrollView.isDecelerating { stopDisplayLink(); checkpoint() }
    }

    public func viewForZooming(in scrollView: UIScrollView) -> UIView? { world }
    private func viewportChanged() {
        if pinchDensity != nil { updateFitPreview(); needsPinchRefresh = true }
        else { refresh() }
    }
    public func scrollViewDidScroll(_ scrollView: UIScrollView) { outgoingSpread?.cover.frame = scroll.bounds; viewportChanged(); updateScrubber(); if selecting { onSelectionChange() } }
    public func scrollViewDidZoom(_ scrollView: UIScrollView) { alignContentInsets(); viewportChanged() }
    public override func didReceiveMemoryWarning() {
        releaseDisplayedSpread()
        releasePinchNeighbor()
        surfaces.values.forEach { $0.discardPreview() }
        super.didReceiveMemoryWarning(); stopPrefetch(); pool.removeAll(); purgeDerivedMemory()
    }
    private func releasePinchNeighbor() {
        if let i = pinchNeighbor, let surface = surfaces[i], surface.isHidden {
            surfaces.removeValue(forKey:i)?.recycle()
        }
        pinchNeighbor = nil
    }
    public func finishInlineText() async -> Bool {
        for surface in Array(surfaces.values) where surface.text.hasDraft {
            if !(await surface.text.finishAndWait()) { return false }
        }
        return true
    }
    public var hasInlineTextDraft:Bool { surfaces.values.contains { $0.text.hasDraft } }
    public func editInlineText(_ action:InlineTextAction,allowCopy:Bool) {
        activeTextSurface?.perform(action,from:self,allowCopy:allowCopy)
    }
    /// A system picker presented by the text tool owns the screen briefly. Keep
    /// the draft alive across that focus change and return typing afterwards.
    public func setInlineTextChromePresented(_ presented:Bool) {
        activeTextSurface?.setChromePresented(presented)
    }
    public func resumeInlineTextEditing() {
        activeTextSurface?.resumeEditing()
    }
    /// A pressure pause disables touch handling. Finalize actual samples
    /// before UIKit can cancel the active touch in any visible canvas.
    public func finishInkBeforePausing() {
        writingLens?.finishInput()
        for surface in Array(surfaces.values) { surface.ink.finishLensInput() }
    }

    public func finishInput() {
        writingLens?.finishInput()
        writingLens?.paper.cancelTiles()
        releasePinchNeighbor()
        clearFitPreview()
        pinchDensity = nil; needsPinchRefresh = false
        stopPrefetch()
        stopDisplayLink()
        for surface in surfaces.values { surface.ink.leavePage(); surface.cancelTiles() }
    }
    public func background() { checkpoint(); finishInput(); purgeDerivedMemory() }
    public func foreground() { refresh() }
    private func purgeDerivedMemory() {
        for surface in surfaces.values { surface.discardSourceOverview() }
        Task {
            await renderer.purge()
        }
    }

    /// Move every mounted page by less than half a physical pixel so its
    /// origin lands on the device-pixel grid. Tile bitmaps have integer pixel
    /// dimensions; without this final alignment Core Animation samples each
    /// tile at a fractional phase and softens the glyph edges again.
    public func alignVisiblePagesToDevicePixels() {
        guard !restoring, !hasActivePageInteraction, !scroll.isDragging,
              !scroll.isDecelerating, !scroll.isZooming, pinchDensity == nil,
              !surfaces.values.contains(where: { $0.text.hasDraft }),
              let window = scroll.window, scroll.zoomScale > 0 else { return }
        let scale = window.screen.scale
        guard scale > 0 else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for surface in surfaces.values where !surface.isHidden {
            let frame = surface.convert(surface.bounds, to: window)
            let dx = (frame.minX * scale).rounded() / scale - frame.minX
            let dy = (frame.minY * scale).rounded() / scale - frame.minY
            if abs(dx) > 0.0001 { surface.frame.origin.x += dx / scroll.zoomScale }
            if abs(dy) > 0.0001 { surface.frame.origin.y += dy / scroll.zoomScale }
        }
        CATransaction.commit()
    }
}
/// Visual grip only. The parent recognizes direct-touch drags without intercepting Pencil hits.
@MainActor private final class PageScrubHandle: UIView {
    private let pill = ScrollGripPill()
    func acceptsTouch(at point:CGPoint) -> Bool {
        !isHidden && bounds.contains(point) && pill.frame.insetBy(dx:-5,dy:-5).contains(point)
    }
    private let pageLabel = UILabel()
    private var shownPage = 0, shownCount = 0
    var leftEdge = false { didSet { if oldValue != leftEdge { setNeedsLayout() } } }
    func updatePage(_ page:Int,total:Int) {
        guard page != shownPage || total != shownCount else { return }
        shownPage = page; shownCount = total
        accessibilityValue = String(localized: "第 \(page) 页，共 \(total) 页")
        pageLabel.text = "\(page) / \(total)"
        setNeedsLayout()
    }
    var horizontal = false { didSet { if oldValue != horizontal { setNeedsLayout() } } }
    var engaged = false { didSet { pill.engaged = engaged; pageLabel.isHidden = !engaged } }
    var step: ((Int)->Void)?
    init() {
        super.init(frame:.zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityIdentifier = "reader-scroll-handle"
        accessibilityLabel = String(localized: "快速滚动")
        accessibilityTraits = .adjustable
        pageLabel.textAlignment = .center
        pageLabel.font = .monospacedDigitSystemFont(ofSize:14,weight:.semibold)
        pageLabel.backgroundColor = .secondarySystemBackground
        pageLabel.textColor = .label
        pageLabel.layer.cornerRadius = 9
        pageLabel.clipsToBounds = true
        pageLabel.isHidden = true
        addSubview(pill); addSubview(pageLabel)
    }
    required init?(coder:NSCoder) { fatalError("Programmatic scrubber") }
    override func layoutSubviews() {
        super.layoutSubviews()
        let size = horizontal ? CGSize(width:ScrollGripPill.length,height:ScrollGripPill.thickness) : CGSize(width:ScrollGripPill.thickness,height:ScrollGripPill.length)
        pill.bounds = CGRect(origin:.zero,size:size); pill.center = CGPoint(x:horizontal ? bounds.midX : leftEdge ? 14 : bounds.width-14,y:horizontal ? bounds.maxY-4-size.height/2 : bounds.midY)
        let labelWidth = pageLabel.intrinsicContentSize.width+18
        pageLabel.bounds = CGRect(x:0,y:0,width:labelWidth,height:30)
        pageLabel.center = horizontal ? CGPoint(x:bounds.midX,y:bounds.midY-27) :
            CGPoint(x:leftEdge ? pill.frame.maxX+8+labelWidth/2 : pill.frame.minX-8-labelWidth/2,y:bounds.midY)
    }
    override func accessibilityIncrement() { step?(1) }
    override func accessibilityDecrement() { step?(-1) }
}
#endif
