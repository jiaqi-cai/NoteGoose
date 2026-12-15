#if canImport(UIKit)
import UIKit
import PDFEngine
import PDFTiles
import ObjectEngine
import InkGeometry
import DocumentCore

private final class PDFSelectionDrag: UIPanGestureRecognizer {
    private(set) var initial: CGPoint?
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if initial == nil { initial = touches.first?.location(in:view) }
        super.touchesBegan(touches,with:event)
    }
    override func reset() {
        super.reset()
        initial = nil
    }
}

private final class MarkerTextHold: UILongPressGestureRecognizer {
    var lookup: (Point) async -> SourceTextReader.MarkerSelection? = { _ in nil }
    private var lookupTask: Task<Void,Never>?
    private(set) var origin: CGPoint?
    private(set) var selection: SourceTextReader.MarkerSelection?

    override func touchesBegan(_ touches:Set<UITouch>,with event:UIEvent) {
        if origin == nil,let touch = touches.first {
            let point = touch.location(in:view)
            origin = point
            lookupTask = Task { [weak self] in
                guard let self,!Task.isCancelled else { return }
                let hit = await lookup(Point(point.x,point.y))
                guard !Task.isCancelled,state == .possible else { return }
                selection = hit
                if hit == nil { state = .failed }
            }
        }
        super.touchesBegan(touches,with:event)
    }
    override func reset() {
        lookupTask?.cancel(); lookupTask = nil
        origin = nil; selection = nil
        super.reset()
    }
}

// Keep the original typed image for compositing underneath translucent ink.
private final class BackgroundTileLayer: CALayer {
    var bitmap: CGImage? { didSet { contents = bitmap } }
}

private final class PageContact:UIGestureRecognizer {
    var contact:(()->Void)?
    override func touchesBegan(_ touches:Set<UITouch>,with event:UIEvent) {
        contact?()
        state = .failed
    }
}

@MainActor
final class PageSurface: UIView {
    var onBeginInk:(()->Void)?
    var onContact:(()->Void)?
    private let contentHost = UIView()
    private let inspectedLayer = CAShapeLayer()
    var inspectedObject:LayerRef? {
        didSet { if inspectedObject != oldValue { updateInspectedObject() } }
    }
    private func updateInspectedObject() {
        guard let inspectedObject,let object = objects.first(where:{ $0.ref == inspectedObject }) else {
            inspectedLayer.path = nil
            return
        }
        inspectedLayer.path = PageObjectLasso.selectionPath(object)
    }
    private let searchLayer = CAShapeLayer()
    func highlight(_ boxes: [PageBox]) {
        let path = CGMutablePath()
        for box in boxes { path.addRect(CGRect(x:box.x,y:box.y,width:box.width,height:box.height)) }
        searchLayer.frame = bounds
        searchLayer.path = path
    }
    private var audioIndicator: CAShapeLayer?
    private let followedInk = CAShapeLayer()
    var followedStrokeID:UUID? {
        didSet { if oldValue != followedStrokeID { updateFollowedInk() } }
    }
    private func updateFollowedInk() {
        guard let followedStrokeID,let stroke = strokes.first(where:{ $0.id == followedStrokeID }) else {
            followedInk.removeFromSuperlayer()
            return
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        followedInk.path = stroke.frozenPath
        followedInk.fillColor = UIColor.systemTeal.cgColor
        followedInk.strokeColor = UIColor.systemTeal.cgColor
        followedInk.lineWidth = 2
        followedInk.lineJoin = .round
        followedInk.zPosition = 100
        if followedInk.superlayer == nil { layer.addSublayer(followedInk) }
        CATransaction.commit()
    }
    func indicateRecordedStroke(_ stroke:Stroke) {
        audioIndicator?.removeFromSuperlayer()
        let mark = CAShapeLayer()
        mark.path = stroke.frozenPath
        mark.fillColor = UIColor.systemTeal.cgColor
        mark.strokeColor = UIColor.systemTeal.cgColor
        mark.lineWidth = 2
        mark.lineJoin = .round
        mark.zPosition = 100
        layer.addSublayer(mark)
        audioIndicator = mark
        if !UIAccessibility.isReduceMotionEnabled {
            let fade = CABasicAnimation(keyPath:"opacity")
            fade.fromValue = 1; fade.toValue = 0; fade.duration = 1.5
            fade.fillMode = .forwards; fade.isRemovedOnCompletion = false
            mark.add(fade,forKey:"cue")
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+1.5) { [weak self,weak mark] in
            guard let self,let mark,self.audioIndicator === mark else { return }
            mark.removeFromSuperlayer()
            self.audioIndicator = nil
        }
    }
    let paperSelection = PaperTextSelection()
    let textPicker = UIView()
    func containsTextBox(at point:CGPoint) -> Bool { text.containsBox(at:point) }
    private lazy var selectionDrag = PDFSelectionDrag(target:self,action:#selector(dragPDF))
    private lazy var markerHold = MarkerTextHold(target:self,action:#selector(holdMarker))
    private let passageCaret = CAShapeLayer()
    private let regionOutline = CAShapeLayer()
    private var regionSelection = false
    private var passageLayer: MarkerLayer?
    private var passageColor: InkColor?
    var markerSelection:(Point) async -> SourceTextReader.MarkerSelection? = { _ in nil }
    private var displayedOffset:Int?
    private var lastValidPassage:SourceTextReader.Passage?
    private var awaitingPassage = false

    func clearPassagePreview() {
        displayedOffset = nil; lastValidPassage = nil; awaitingPassage = false
        if let layer = passageLayer,layer.path != nil {
            layer.path = nil
            refresh(layer,dirty:nil)
        }
        passageCaret.path = nil
        textPicker.accessibilityValue = nil
    }

    private func showPassage(_ result:SourceTextReader.Passage) {
        guard lastValidPassage != result else { return }
        passageCaret.path = nil
        lastValidPassage = result
        let path = CGMutablePath()
        for box in result.boxes {
            path.addRect(CGRect(x:box.x,y:box.y,width:box.width,height:box.height))
        }
        if let layer = passageLayer {
            layer.path = path
            refresh(layer,dirty:nil)
        }
        textPicker.accessibilityValue = result.text
    }

    override func gestureRecognizerShouldBegin(_ gesture:UIGestureRecognizer) -> Bool {
        if gesture === markerHold { return markerHold.selection != nil && passageColor != nil }
        return super.gestureRecognizerShouldBegin(gesture)
    }

    @objc private func holdMarker(_ gesture:MarkerTextHold) {
        guard let origin = gesture.origin,let selection = gesture.selection else { return }
        let box = selection.anchorBox
        let current = gesture.location(in:self)
        let start = Point(origin.x,origin.y), end = Point(current.x,current.y)
        let rotated = (boundPage?.mapping.rotation ?? 0) % 180 != 0
        let a = convert(origin,to:window), b = convert(current,to:window)
        let screenBox = convert(CGRect(x:box.x,y:box.y,width:box.width,height:box.height),to:window)
        let tolerance = min(gesture.allowableMovement,(rotated ? screenBox.height : screenBox.width)/2)
        let moved = hypot(a.x-b.x,a.y-b.y) > tolerance
        switch gesture.state {
        case .began:
            ink.cancelActiveMarkerForSelection()
            showPassageCaret(at:origin,box:box,rotated:rotated)
        case .changed:
            guard let offset = selection.endpoint(at:end) else { return }
            if !moved && offset == selection.anchorOffset {
                showPassageCaret(at:origin,box:box,rotated:rotated)
            } else if displayedOffset != offset,let result = selection.passage(through:offset) {
                displayedOffset = offset
                showPassage(result)
            }
        case .ended:
            guard let displayed = lastValidPassage else { clearPassagePreview(); return }
            awaitingPassage = true
            selectPDF(start,end,displayed)
        case .cancelled,.failed: clearPassagePreview()
        default: break
        }
    }

    private func showPassageCaret(at point:CGPoint,box:PageBox,rotated:Bool) {
        if passageCaret.path != nil { return }
        clearPassagePreview()
        let path = CGMutablePath()
        if rotated {
            path.move(to:CGPoint(x:box.x,y:point.y)); path.addLine(to:CGPoint(x:box.maxX,y:point.y))
        } else {
            path.move(to:CGPoint(x:point.x,y:box.y)); path.addLine(to:CGPoint(x:point.x,y:box.maxY))
        }
        let unit = convert(CGRect(x:0,y:0,width:1,height:1),to:window)
        passageCaret.lineWidth = 1.5/max(unit.width,0.01)
        passageCaret.path = path
    }

    func configureReading(readOnly: Bool, selectingPDF: Bool, region:Bool,color:InkColor?) {
        if color != passageColor {
            clearPassagePreview()
            passageColor = color
            passageLayer?.removeFromSuperlayer()
            passageLayer = color.map { MarkerLayer(pigment:$0.fillColor.copy(alpha:Brush(kind:.highlighter).opacity)!) }
            if let passageLayer { passageLayer.zPosition = 99; layer.addSublayer(passageLayer) }
        }
        markerHold.isEnabled = color != nil && !readOnly && !selectingPDF && !region
        regionSelection = region
        if !region { regionOutline.path = nil }
        textPicker.isHidden = !(readOnly || selectingPDF)
        selectionDrag.isEnabled = selectingPDF
    }
    var selectPDF: (Point,Point?,SourceTextReader.Passage?) -> Void = { _,_,_ in }
    @objc private func tapPDF(_ gesture: UITapGestureRecognizer) {
        let p = gesture.location(in:self)
        clearPassagePreview()
        selectPDF(Point(p.x,p.y),nil,nil)
    }
    @objc private func dragPDF(_ gesture: PDFSelectionDrag) {
        guard let start = gesture.initial else { regionOutline.path = nil; return }
        let end = gesture.location(in:self)
        if regionSelection,gesture.state == .began || gesture.state == .changed {
            let rect = CGRect(x:start.x,y:start.y,width:end.x-start.x,height:end.y-start.y).standardized.intersection(bounds)
            regionOutline.path = rect.isNull ? nil : CGPath(rect:rect,transform:nil)
        } else { regionOutline.path = nil }
        guard gesture.state == .ended else { return }
        selectPDF(Point(start.x,start.y),Point(end.x,end.y),nil)
    }
    let layerPicker = UIView()
    var pick: ([PageObject], LayerRef?) -> Void = { _,_ in }
    private(set) var lockedRefs = Set<LayerRef>()
    private var objects = [PageObject]()



    func objectLink(at point:Point) -> ObjectLink? {
        for object in objects.reversed() {
            guard let link = object.link else { continue }
            let box = object.visualBounds
            if point.x >= box.x, point.x <= box.maxX, point.y >= box.y, point.y <= box.maxY { return link }
        }
        return nil
    }

    @objc private func pickLayer(_ gesture: UITapGestureRecognizer) {
        guard loaded, !objects.isEmpty else { return }
        clearObjectDrag()
        let point = gesture.location(in:self)
        let location = Point(point.x,point.y)
        let hit = objects.last {
            switch $0 {
            case .shape(let shape): return ShapeDrawing.hits(shape,at:point,tolerance:2)
            case .image, .text: return PageObjectLasso.selectionPath($0).contains(point)
            case .ink(let stroke): return StrokeHitTarget(stroke).hits(from:location,to:location,radius:2)
            }
        }
        pick(objects,hit?.ref)
    }

    private weak var objectDrag: ObjectDragSurface?
    private var resizeLayers:[(layer:CALayer,position:CGPoint,transform:CGAffineTransform)]?
    private var resizeRefs:[LayerRef] = []
    func clearObjectDrag() { objectDrag?.cancel(); endResizePreview() }

    func endResizePreview() {
        guard let resizeLayers else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for entry in resizeLayers {
            entry.layer.position = entry.position
            entry.layer.setAffineTransform(entry.transform)
        }
        ink.lasso.previewScale(1,about:.zero)
        CATransaction.commit()
        self.resizeLayers = nil; resizeRefs = []
    }

    func previewResize(_ requested:CGFloat,refs:[LayerRef]) -> CGFloat? {
        let box = ink.lasso.transformBounds
        guard loaded,ink.selecting,ink.lasso.selected == refs,lockedRefs.isDisjoint(with:refs),
              !box.isNull,box.width > 0,box.height > 0,requested.isFinite else { endResizePreview(); return nil }
        if resizeRefs != refs { endResizePreview() }
        if resizeLayers == nil {
            // Multiply markers depend on the backdrop. For those pages preview only the selection contour.
            let all = objectLayers
            let hasMarker = all.values.contains { $0 is MarkerLayer }
            resizeLayers = hasMarker ? [] : refs.compactMap { ref in all[ref].map { ($0,$0.position,$0.affineTransform()) } }
            resizeRefs = refs
        }
        let center = CGPoint(x:box.midX,y:box.midY)
        let limit = max(1,min(min(center.x,bounds.width-center.x)*2/box.width,
                              min(center.y,bounds.height-center.y)*2/box.height))
        let factor = min(limit,max(1/max(1,box.width,box.height),requested))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for entry in resizeLayers ?? [] {
            entry.layer.position = CGPoint(x:center.x+(entry.position.x-center.x)*factor,y:center.y+(entry.position.y-center.y)*factor)
            entry.layer.setAffineTransform(entry.transform.scaledBy(x:factor,y:factor))
        }
        ink.lasso.previewScale(factor,about:center)
        CATransaction.commit()
        return factor
    }
    private var objectLayers: [LayerRef:CALayer] {
        Dictionary(uniqueKeysWithValues:images.displayedLayers + shapes.displayedLayers + ink.displayedLayers + text.displayedLayers)
    }
    func beginObjectDrag(_ refs: [LayerRef], move: @escaping (Point) -> Void) throws {
        clearObjectDrag()
        let wanted = Set(refs), targets = objects.filter { wanted.contains($0.ref) }
        let layers = objectLayers
        guard loaded, !layerPicker.isHidden, targets.count == refs.count, refs.allSatisfy({ layers[$0] != nil }) else {
            throw NoteError.invalid("页面已变化，请重新选择要移动的对象")
        }
        guard wanted.isDisjoint(with:lockedRefs) else { throw NoteError.invalid("请先解锁选区") }
        let drag = try ObjectDragSurface(selection:ObjectSelection(targets),layers:refs.compactMap { layers[$0] },move:move)
        drag.appearanceChanged = { [weak self] rect in self?.refreshMarkers(dirty:rect) }
        layerPicker.addSubview(drag)
        objectDrag = drag
    }

    private static let overviewRenderer = ThumbnailRenderer()
    private var previewTask: Task<Void,Never>?
    private var preview: CGImage?
    private let exposedPaper = CALayer()
    private var boundPage: NotePage?
    private var boundURL: URL?

    private let sourceOverview = BackgroundTileLayer()
    private var overviewJob:Task<Void,Never>?

    /// Paper only: all editable content keeps its normal, independent z-order.
    private func showSourceWhileFilling(_ page:NotePage,url:URL) {
        guard sourceOverview.superlayer == nil, !desired.isEmpty, !tilesReady else { return }
        if sourceOverview.bitmap != nil {
            sourceOverview.frame = bounds
            backgroundTiles.insertSublayer(sourceOverview,at:0)
            refreshMarkers(dirty:bounds)
            return
        }
        guard overviewJob == nil else { return }
        overviewJob = Task { [weak self] in
            do {
                try await Task.sleep(for:.milliseconds(100))
                guard let self, pageID == page.id, !tilesReady else { return }
                let bitmap = try await Self.overviewRenderer.image(page:page,url:url,strokes:[],longestSide:512)
                guard !Task.isCancelled, pageID == page.id else { return }
                sourceOverview.bitmap = bitmap
                CATransaction.begin(); CATransaction.setDisableActions(true)
                showSourceWhileFilling(page,url:url)
                CATransaction.commit()
            } catch { /* Exact tile rendering proceeds independently. */ }
        }
    }

    private func finishSourceOverview() {
        overviewJob?.cancel(); overviewJob = nil
        sourceOverview.removeFromSuperlayer()
    }

    func discardSourceOverview() {
        finishSourceOverview()
        sourceOverview.bitmap = nil
    }

    func discardPreview() {
        previewTask?.cancel(); previewTask = nil; preview = nil
        removePreviewLayer()
    }

    private func removePreviewLayer() {
        guard exposedPaper.superlayer != nil else { return }
        exposedPaper.removeFromSuperlayer(); exposedPaper.contents = nil
    }

    private func preparePreview(_ content: PageContent) {
        guard let page = boundPage, content.strokes.contains(where:{ $0.brush.kind == .highlighter }) else { return }
        let url = boundURL
        let resources = content.images.reduce(into:[String:URL]()) { $0[$1.resource.hash] = images.url($1.resource.hash) }
        previewTask = Task(priority:.utility) { [weak self] in
            do {
                try await Task.sleep(for:.milliseconds(350))
                let image = try await Self.overviewRenderer.gesturePreview(page:page,url:url,content:content,imageURLs:resources)
                try Task.checkCancellation()
                guard self?.pageID == page.id else { return }
                self?.preview = image
            } catch { /* Exact rendering remains available if the optional preview cannot be built. */ }
        }
    }

    /// Existing sharp tiles and ink remain exposed through the hole in the mask.
    /// Only paper newly revealed by the gesture samples the committed overview.
    func coverExposedPaper() -> Bool {
        guard let preview, loaded, tilesReady, let pageID,
              queuedInk(pageID).isEmpty, !ink.hasActiveInput, objectDrag == nil,
              !ink.selecting, !ink.erases, !ink.partial, layerPicker.isHidden, shapes.kind == nil, !images.editing, !text.editing else { return false }
        if exposedPaper.superlayer == nil {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            let path = CGMutablePath()
            path.addRect(bounds)
            let sharp = markerArea.intersection(bounds)
            if !sharp.isNull && !sharp.isEmpty { path.addRect(sharp) }
            let mask = CAShapeLayer()
            mask.frame = bounds; mask.path = path; mask.fillRule = .evenOdd
            exposedPaper.frame = bounds; exposedPaper.contents = preview; exposedPaper.mask = mask
            exposedPaper.zPosition = 1
            layer.addSublayer(exposedPaper)
            CATransaction.commit()
        }
        return true
    }

    private func finishPreviewIfReady() {
        if tilesReady { removePreviewLayer() }
    }

    private var markerArea = CGRect.null
    private var markerDensity: CGFloat = 1
    // A frozen outline's exact bounds are independent of zoom and layer position.
    private var pathBounds = [ObjectIdentifier:(path:CGPath,box:CGRect)]()

    private func paintedBounds(of layer:CALayer) -> CGRect {
        guard let shape = layer as? CAShapeLayer, let path = shape.path else { return layer.frame }
        let key = ObjectIdentifier(layer)
        let box: CGRect
        if let saved = pathBounds[key], saved.path === path { box = saved.box }
        else {
            box = path.boundingBoxOfPath
            pathBounds[key] = (path,box)
        }
        let pad = shape.strokeColor == nil ? 0 : shape.lineWidth/2
        return layer.convert(box.insetBy(dx:-pad,dy:-pad),to:contentHost.layer)
    }

    private func refreshMarkers(dirty: CGRect? = nil) {
        for case let marker as MarkerLayer in contentHost.layer.sublayers ?? [] {
            refresh(marker,dirty:dirty)
        }
        if let passageLayer,passageLayer.path != nil { refresh(passageLayer,dirty:dirty) }
    }

    private func refresh(_ marker: MarkerLayer, dirty: CGRect?) {
        let dx = marker.position.x, dy = marker.position.y
        var backdrop: [(layer:CALayer, extent:CGRect)]?
        marker.refresh(page:bounds,visible:markerArea.offsetBy(dx:-dx,dy:-dy),density:markerDensity,
                       dirty:dirty?.offsetBy(dx:-dx,dy:-dy)) { c,localRect in
            c.translateBy(x:-dx,y:-dy)
            // One marker can have dozens of patches. Compute the paint order and
            // path bounds once for this synchronous pass through the same scene.
            if backdrop == nil {
                let ordered = (self.contentHost.layer.sublayers ?? []).sorted { $0.zPosition < $1.zPosition }
                backdrop = ordered.prefix { $0 !== marker }.compactMap { layer in
                    guard !layer.isHidden, layer.opacity > 0 else { return nil }
                    return (layer,self.paintedBounds(of:layer))
                }
            }
            self.drawBackdrop(backdrop ?? [],in:c,rect:localRect.offsetBy(dx:dx,dy:dy))
        }
    }

    private func drawBackdrop(_ objects: [(layer:CALayer, extent:CGRect)],in c: CGContext,rect: CGRect) {
        c.setFillColor(UIColor.white.cgColor); c.fill(rect)
        if let path = ruling.path {
            c.setLineWidth(ruling.lineWidth); c.setStrokeColor(PaperRuling.color)
            c.addPath(path); c.strokePath()
        }
        for case let tile as BackgroundTileLayer in backgroundTiles.sublayers ?? [] where tile.frame.intersects(rect) {
            if let bitmap = tile.bitmap { UIImage(cgImage:bitmap).draw(in:tile.frame) }
        }
        for (item,extent) in objects where extent.intersects(rect) {
            c.saveGState()
            c.translateBy(x:item.position.x,y:item.position.y)
            c.concatenate(item.affineTransform())
            c.translateBy(x:-item.bounds.minX-item.bounds.width*item.anchorPoint.x,
                          y:-item.bounds.minY-item.bounds.height*item.anchorPoint.y)
            if let shape = item as? CAShapeLayer, let path = shape.path {
                c.setAlpha(CGFloat(shape.opacity))
                if let previous = shape as? MarkerLayer {
                    c.setBlendMode(.multiply); c.setFillColor(previous.pigment)
                    c.addPath(path); c.fillPath()
                } else {
                    if let fill = shape.fillColor { c.setFillColor(fill); c.addPath(path); c.fillPath() }
                    if let stroke = shape.strokeColor {
                        c.setStrokeColor(stroke); c.setLineWidth(shape.lineWidth)
                        c.setLineCap(.round); c.setLineJoin(.round); c.addPath(path); c.strokePath()
                    }
                }
            } else if item.frame.intersects(rect) {
                item.displayIfNeeded()
                item.render(in:c)
            }
            c.restoreGState()
        }
    }

    private func arrange(unchangedPrefix: Int = 0) {
        let layers = objectLayers
        if !pathBounds.isEmpty {
            let live = Set((contentHost.layer.sublayers ?? []).map(ObjectIdentifier.init))
            pathBounds = pathBounds.filter { live.contains($0.key) }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index,object) in objects.enumerated() { layers[object.ref]?.zPosition = CGFloat(index+1) }
        for case let marker as MarkerLayer in contentHost.layer.sublayers ?? [] {
            // Appending an ordinary pen above an existing marker cannot change that marker’s backdrop.
            refresh(marker,dirty:marker.zPosition <= CGFloat(unchangedPrefix) ? nil : bounds)
        }
        CATransaction.commit()
    }
    let shapes = ShapeSurface()
    let images = ImageSurface()
    let ink = PencilSurface()
    let text = TextBoxSurface()
    private let ruling = CAShapeLayer()
    let backgroundTiles = CALayer()
    private var layers = [TileKey: CALayer](), jobs = [TileKey: Task<Void, Never>]()
    private var fallbackDensity: Double?
    private var desired = Set<TileKey>()
    private var strokeJob: Task<Void, Never>?
    private(set) var pageID: UUID?
    private(set) var strokes = [Stroke]()
    private(set) var loaded = false
    var failure: (String) -> Void = { _ in }
    var onLoaded: () -> Void = {}
    var onTilesReady: () -> Void = {}
    var queuedInk: (UUID) -> [Stroke] = { _ in [] }
    var brush = Brush()
    var tilesReady: Bool { jobs.isEmpty && desired.allSatisfy { layers[$0] != nil } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let contact = PageContact(target:nil,action:nil)
        contact.cancelsTouchesInView = false
        contact.contact = { [weak self] in self?.onContact?() }
        addGestureRecognizer(contact)
        backgroundColor = .white; clipsToBounds = true
        ruling.fillColor = nil
        ruling.strokeColor = PaperRuling.color
        layer.addSublayer(ruling)
        sourceOverview.actions = ["bounds":NSNull(),"position":NSNull(),"contents":NSNull(),"orderIn":NSNull(),"orderOut":NSNull()]
        layer.addSublayer(backgroundTiles)
        contentHost.isUserInteractionEnabled = false
        contentHost.frame = bounds
        contentHost.autoresizingMask = [.flexibleWidth,.flexibleHeight]
        addSubview(contentHost)
        shapes.contentHost = contentHost
        images.contentHost = contentHost
        ink.contentHost = contentHost
        ink.willBeginInput = { [weak self] in
            self?.paperSelection.clearSelection()
            self?.removePreviewLayer()
            self?.onBeginInk?()
        }
        ink.updateMarker = { [weak self] marker in self?.refresh(marker,dirty:nil) }
        let invalidateMarkerBackdrop: (CGRect) -> Void = { [weak self] rect in self?.refreshMarkers(dirty:rect) }
        images.appearanceChanged = invalidateMarkerBackdrop
        text.appearanceChanged = invalidateMarkerBackdrop
        shapes.appearanceChanged = invalidateMarkerBackdrop
        ink.appearanceChanged = invalidateMarkerBackdrop
        text.contentHost = contentHost
        addSubview(images)
        images.frame = bounds
        images.autoresizingMask = [.flexibleWidth,.flexibleHeight]
        addSubview(shapes)
        shapes.frame = bounds
        shapes.autoresizingMask = [.flexibleWidth,.flexibleHeight]
        ink.committedObjects = { [weak self] in self?.objects ?? [] }
        addSubview(ink)
        ink.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        ink.frame = bounds
        addSubview(text)
        text.autoresizingMask = [.flexibleWidth,.flexibleHeight]
        text.frame = bounds
        layerPicker.frame = bounds
        layerPicker.autoresizingMask = [.flexibleWidth,.flexibleHeight]
        layerPicker.isAccessibilityElement = true
        layerPicker.isHidden = true
        layerPicker.addGestureRecognizer(UITapGestureRecognizer(target:self,action:#selector(pickLayer)))
        addSubview(layerPicker)
        textPicker.frame = bounds
        textPicker.autoresizingMask = [.flexibleWidth,.flexibleHeight]
        textPicker.isHidden = true
        textPicker.isAccessibilityElement = true
        let drag = selectionDrag
        drag.maximumNumberOfTouches = 1
        let tap = UITapGestureRecognizer(target:self,action:#selector(tapPDF))
        tap.require(toFail:drag)
        textPicker.addGestureRecognizer(drag)
        textPicker.addGestureRecognizer(tap)
        regionOutline.fillColor = UIColor.systemBlue.withAlphaComponent(0.16).cgColor
        regionOutline.strokeColor = UIColor.systemBlue.cgColor
        regionOutline.lineWidth = 1.5
        regionOutline.actions = ["path":NSNull()]
        textPicker.layer.addSublayer(regionOutline)
        addSubview(textPicker)
        passageCaret.strokeColor = UIColor.systemBlue.cgColor
        passageCaret.fillColor = nil
        passageCaret.zPosition = 100
        passageCaret.actions = ["path":NSNull(),"lineWidth":NSNull()]
        layer.addSublayer(passageCaret)
        markerHold.lookup = { [weak self] point in
            guard let self,boundPage?.sourceIndex != nil else { return nil }
            return await markerSelection(point)
        }
        markerHold.allowedTouchTypes = [NSNumber(value:UITouch.TouchType.direct.rawValue),NSNumber(value:UITouch.TouchType.pencil.rawValue)]
        markerHold.cancelsTouchesInView = false
        markerHold.delaysTouchesBegan = false
        markerHold.delaysTouchesEnded = false
        markerHold.isEnabled = false
        addGestureRecognizer(markerHold)
        searchLayer.fillColor = UIColor.systemOrange.withAlphaComponent(0.36).cgColor
        searchLayer.strokeColor = UIColor.systemOrange.cgColor
        searchLayer.lineWidth = 1
        searchLayer.zPosition = 100
        searchLayer.actions = ["path":NSNull(),"bounds":NSNull(),"position":NSNull()]
        layer.addSublayer(searchLayer)
        inspectedLayer.fillColor = UIColor.systemBlue.withAlphaComponent(0.12).cgColor
        inspectedLayer.strokeColor = UIColor.systemBlue.cgColor
        inspectedLayer.lineWidth = 1.5
        inspectedLayer.zPosition = 101
        inspectedLayer.actions = ["path":NSNull()]
        layer.addSublayer(inspectedLayer)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    func bind(_ page: NotePage, url:URL?, load: @escaping (UUID) async throws -> PageContent) {
        if boundPage != page || boundURL != url { discardSourceOverview() }
        boundPage = page; boundURL = url
        ruling.frame = bounds
        ruling.lineWidth = PaperRuling.lineWidth(for:page)
        ruling.path = PaperRuling.path(for:page)
        pageID = page.id
        ink.reconcilePending(queuedInk(page.id))
        reload(load)
    }
    func reload(_ load: @escaping (UUID) async throws -> PageContent, select ids: [LayerRef] = []) {
        guard let pageID else { return }
        discardPreview()
        clearObjectDrag()
        if ink.selecting { ink.lasso.reset() }
        strokeJob?.cancel(); loaded = false
        strokeJob = Task { [weak self] in
            do {
                let result = try await load(pageID)
                guard !Task.isCancelled, let self, self.pageID == pageID else { return }
                lockedRefs = result.lockedRefs
                ink.lockedRefs = lockedRefs
                ink.lasso.lockedRefs = lockedRefs
                shapes.lockedRefs = lockedRefs
                text.lockedRefs = lockedRefs
                images.lockedRefs = lockedRefs
                let updated = result.objects
                if awaitingPassage, updated.contains(where:{ object in
                    if case .ink(let stroke) = object,stroke.highlightedText != nil { return !self.objects.contains(where:{ $0.ref == object.ref }) }
                    return false
                }) { clearPassagePreview() }
                let prefix = zip(objects,updated).prefix(while:{ $0.0 == $0.1 }).count
                let nextImages = updated.compactMap { if case .image(let image) = $0 { return image }; return nil as PageImage? }
                objects = updated
                updateInspectedObject()
                let shapesInOrder = objects.compactMap { if case .shape(let value) = $0 { return value }; return nil as PageShape? }
                shapes.display(shapesInOrder)
                try text.display(objects.compactMap { if case .text(let value) = $0 { return value }; return nil })
                strokes = objects.compactMap { if case .ink(let value) = $0 { return value }; return nil }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                ink.display(strokes, brush:brush)
                ink.reconcilePending(queuedInk(pageID))
                arrange(unchangedPrefix:prefix)
                CATransaction.commit()
                let imagesChanged: Bool
                do { imagesChanged = try await images.display(nextImages) }
                catch {
                    guard !Task.isCancelled, self.pageID == pageID else { return }
                    images.clear()
                    throw error
                }
                guard !Task.isCancelled, self.pageID == pageID else { return }
                if imagesChanged { arrange() }
                layerPicker.accessibilityValue = objects.map { $0.ref.id.uuidString }.joined(separator:",")
                loaded = true
                updateFollowedInk()
                if ink.selecting {
                    ink.lasso.load(objects)
                    if !ids.isEmpty { ink.lasso.select(ids:ids) }
                }
                preparePreview(result)
                onLoaded()
            } catch {
                if !Task.isCancelled { self?.failure(error.localizedDescription) }
            }
        }
    }
    func waitForDisplayedContent() async { await strokeJob?.value }

    func restyle(_ brush: Brush) {
        guard self.brush != brush else { return }
        clearObjectDrag()
        self.brush = brush
        ink.display(strokes, brush: brush)
        arrange()
    }
    private var lastTileDensity: CGFloat = 0
    func covers(_ area: CGRect, at density: CGFloat, annotationDensity:CGFloat) -> Bool {
        lastTileDensity == density && ink.density == annotationDensity && markerArea.contains(area) && (!jobs.isEmpty || tilesReady)
    }
    func cancelTiles() {
        finishSourceOverview()
        markerArea = .null
        jobs.values.forEach { $0.cancel() }; jobs.removeAll()
    }
    func recycle() {
        // A pooled surface can be rebound in the same run loop. Never animate its old layers out.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        paperSelection.reset()
        text.finishEditing()
        markerHold.isEnabled = false
        clearPassagePreview()
        discardSourceOverview()
        discardPreview(); boundPage = nil; boundURL = nil
        clearObjectDrag()
        searchLayer.path = nil
        followedStrokeID = nil
        audioIndicator?.removeFromSuperlayer(); audioIndicator = nil
        inspectedObject = nil
        objects.removeAll()
        ink.lasso.load([])
        shapes.clear()
        images.clear()
        text.clear()
        ink.resetEraserPage()
        ink.leavePage()
        ink.reconcilePending([])
        strokeJob?.cancel(); strokeJob = nil
        ruling.path = nil; pathBounds.removeAll()
        markerDensity = 1
        pageID = nil; loaded = false; strokes = []
        ink.display([], brush: brush)
        cancelTiles()
        layers.values.forEach { $0.removeFromSuperlayer() }; layers.removeAll()
        desired.removeAll(); fallbackDensity = nil
        removeFromSuperview()
    }
    func render(page: NotePage, source: (String, URL)?, area: CGRect, density: CGFloat, annotationDensity:CGFloat, renderer: TileRenderer) {
        defer {
            finishPreviewIfReady()
            if tilesReady { finishSourceOverview() }
            else if let url = source?.1 { showSourceWhileFilling(page,url:url) }
        }
        let markerViewportChanged = markerArea != area || markerDensity != annotationDensity
        markerDensity = annotationDensity
        lastTileDensity = density
        markerArea = area
        ink.density = annotationDensity
        shapes.density = annotationDensity
        images.setDensity(annotationDensity)
        text.setDensity(annotationDensity,area:area)
        if ruling.path != nil, ruling.contentsScale != annotationDensity { ruling.contentsScale = annotationDensity }
        if markerViewportChanged { refreshMarkers() }
        guard let (hash, url) = source, let index = page.sourceIndex else { return }
        guard !area.isNull, !area.isEmpty else {
            cancelTiles(); desired.removeAll()
            layers.values.forEach { $0.removeFromSuperlayer() }; layers.removeAll()
            return
        }
        let tileSize = CGFloat(TileKey.side) / density
        var visible = [TileKey]()
        let rows = TileKey.tileCount(length:area.maxY,density:density)
        let columns = TileKey.tileCount(length:area.maxX,density:density)
        for y in Int(floor(area.minY/tileSize))..<rows {
            for x in Int(floor(area.minX/tileSize))..<columns {
                do { visible.append(try TileKey(sourceHash: hash, page: index, mapping: page.mapping,
                                                column: x, row: y, density: density, originalMapping:page.originalMapping)) }
                catch { failure(error.localizedDescription); return }
            }
        }
        if let previous = desired.first?.density, previous != visible.first?.density,
           fallbackDensity == nil || desired.allSatisfy({ layers[$0] != nil }) {
            fallbackDensity = previous
        }
        desired = Set(visible)
        for key in jobs.keys where !desired.contains(key) { jobs.removeValue(forKey: key)?.cancel() }
        for key in layers.keys where !key.rect.intersects(area) || (!desired.contains(key) && key.density != fallbackDensity) {
            layers.removeValue(forKey: key)?.removeFromSuperlayer()
        }
        for key in visible where layers[key] == nil && jobs[key] == nil {
            jobs[key] = Task { [weak self, renderer] in
                do {
                    let tile = try await renderer.tile(key,at:url)
                    guard !Task.isCancelled, let self, self.pageID == page.id, desired.contains(key) else { return }
                    CATransaction.begin(); CATransaction.setDisableActions(true)
                    let layer = BackgroundTileLayer()
                    layer.bitmap = tile; layer.frame = key.rect
                    // Old high density tiles may remain until the whole replacement set is ready.
                    backgroundTiles.addSublayer(layer); layers[key] = layer; jobs.removeValue(forKey: key)
                    refreshMarkers(dirty:key.rect)
                    CATransaction.commit()
                    if desired.allSatisfy({ self.layers[$0] != nil }) {
                        finishPreviewIfReady()
                        self.finishSourceOverview()
                        for stale in layers.keys where !desired.contains(stale) { layers.removeValue(forKey: stale)?.removeFromSuperlayer() }
                        onTilesReady()
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.jobs.removeValue(forKey: key)
                    self?.failure(error.localizedDescription)
                }
            }
        }
    }
}
#endif
