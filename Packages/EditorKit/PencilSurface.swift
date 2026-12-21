#if canImport(UIKit)
import UIKit
import DocumentCore
import InkEngine
import InkGeometry

private func path(_ points: [Point], closed: Bool) -> CGPath {
    let result = CGMutablePath()
    if let first = points.first {
        result.move(to: CGPoint(x: first.x, y: first.y))
        for p in points.dropFirst() { result.addLine(to: CGPoint(x: p.x, y: p.y)) }
        if closed { result.closeSubpath() }
    }
    return result
}

final class PencilSurface: UIView {
    var onSelectionChange: () -> Void = {}
    let lasso = LassoOverlay()
    var committedObjects: () -> [PageObject] = { [] }
    var selecting = false {
        didSet {
            guard selecting != oldValue else { return }
            leavePage()
            if selecting { bringSubviewToFront(lasso) }
            lasso.isHidden = !selecting
            lasso.load(selecting ? committedObjects() : [])
        }
    }
    var fingerWriting = false {
        didSet {
            guard oldValue != fingerWriting else { return }
            fingerEraser.isEnabled = erases && !fingerWriting
            accessibilityHint = fingerWriting ? String(localized: "单指书写，双指滚动") : String(localized: "Apple Pencil 书写，单指滚动")
            if drawing?.type == .direct { clear() }
        }
    }
    var partial = false { didSet { if oldValue != partial { leavePage(); prepareEraser() } } }
    var erases = false { didSet { if oldValue != erases { leavePage(); prepareEraser() } } }
    var eraserRadius = StrokeHitTarget.eraserRadius
    var legacyGlyphs: (Stroke) async -> [HighlightGlyph]? = { _ in nil }
    var submitErase: ([Point],Double,[UUID]?) async -> Void = { _,_,_ in }
    private var glyphCache = [UUID:[HighlightGlyph]]()
    private var glyphJob: Task<Void,Never>?
    private let erasePreview = EraserPreview()
    private var currentSweep: EraserPreview.Sweep?
    private var submitted = [(id:UUID,sweep:EraserPreview.Sweep)]()

    private func prepareEraser() {
        fingerEraser.isEnabled = erases && !fingerWriting
        targets = erases || partial || !submitted.isEmpty ? saved.map(StrokeHitTarget.init) : []
        glyphJob?.cancel()
        guard erases || partial else { return }
        let missing = saved.filter { $0.highlightedText != nil && $0.highlightGlyphs == nil && glyphCache[$0.id] == nil }
        if !missing.isEmpty {
            glyphJob = Task { [weak self] in
                guard let self else { return }
                for stroke in missing {
                    let glyphs = await legacyGlyphs(stroke)
                    guard !Task.isCancelled else { return }
                    if let glyphs { glyphCache[stroke.id] = glyphs }
                }
                if currentSweep != nil { redrawEraser() }
            }
        }
    }

    func resetEraserPage() {
        submitted.removeAll(); currentSweep = nil
        glyphJob?.cancel(); glyphCache.removeAll()
        redrawEraser()
    }
    private let fingerEraser = UITapGestureRecognizer()
    private let eraserCursor = CAShapeLayer()
    private var targets = [StrokeHitTarget]()
    private var hits = Set<UUID>()
    var lockedRefs = Set<LayerRef>()
    var brush = Brush()
    var committed: (Stroke) -> Void = { _ in }
    var failure: (String) -> Void = { _ in }
    var appearanceChanged: (CGRect) -> Void = { _ in }
    var updateMarker: (MarkerLayer) -> Void = { _ in }
    private func inkLayer(color: CGColor, marker: Bool) -> CAShapeLayer {
        if marker { return MarkerLayer(pigment:color) }
        let shape = CAShapeLayer()
        shape.fillColor = color
        return shape
    }
    private var active = CAShapeLayer()
    private let prediction = CAShapeLayer()
    private var live = LiveInk()
    weak var contentHost: UIView?
    private var frozenLayers = [CALayer]()
    var displayedLayers: [(LayerRef,CALayer)] {
        zip(saved,frozenLayers).map { (LayerRef(.ink,$0.0.id),$0.1) }
    }
    private let history = CALayer()
    private let pendingHost = CALayer()
    private var pendingLayers = [UUID:CAShapeLayer]()
    private var saved = [Stroke]()
    private var actual = [Sample](), indices = [Int: Int]()
    private var firstTime = 0.0
    var hasActiveInput: Bool { drawing != nil || pendingFinish != nil }
    private var drawing: UITouch?
    private var pendingFinish: DispatchWorkItem?
    var onPencilContact: (Bool) -> Void = { _ in }
    private var pencilDown = false {
        didSet { if pencilDown != oldValue { onPencilContact(pencilDown) } }
    }
    var willBeginInput: () -> Void = {}
    var writingColor = InkColor.graphite
    private var strokeColor = InkColor.graphite
    private var strokeBrush = Brush()

    private func topInkPosition(in host: CALayer) -> CGFloat {
        (host.sublayers?.map(\.zPosition).max() ?? 0) + 1
    }

    var density: CGFloat = 1 {
        didSet {
            guard density != oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for layer in frozenLayers { layer.contentsScale = density }
            for layer in pendingLayers.values { layer.contentsScale = density }
            for layer in [active,prediction,eraserCursor] { layer.contentsScale = density }
            CATransaction.commit()
        }
    }

    private func beginStyle() {
        strokeBrush = brush
        strokeColor = writingColor
        active = inkLayer(color:strokeColor.fill(for:strokeBrush),marker:strokeBrush.kind == .highlighter)
        active.contentsScale = density
        active.actions = ["path":NSNull(),"fillColor":NSNull(),"zPosition":NSNull()]
        if let host = contentHost?.layer {
            active.zPosition = topInkPosition(in:host)
            host.addSublayer(active)
        } else { pendingHost.addSublayer(active) }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        clipsToBounds = true
        lasso.frame = bounds
        lasso.autoresizingMask = [.flexibleWidth,.flexibleHeight]
        lasso.isHidden = true
        addSubview(lasso)
        lasso.selectionChanged = { [weak self] count in
            guard let self else { return }
            onSelectionChange()
            guard count > 0 else { accessibilityValue = nil; return }
            if lasso.selected.allSatisfy({ $0.kind == .ink }) {
                accessibilityValue = count == 1 ? String(localized: "已选择 1 笔") : String(localized: "已选择 \(count) 笔")
            } else {
                accessibilityValue = count == 1 ? String(localized: "已选择 1 项") : String(localized: "已选择 \(count) 项")
            }
        }
        fingerEraser.addTarget(self, action: #selector(eraseTap(_:)))
        fingerEraser.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        fingerEraser.isEnabled = false
        addGestureRecognizer(fingerEraser)
        eraserCursor.fillColor = UIColor.white.withAlphaComponent(0.08).cgColor
        eraserCursor.strokeColor = UIColor.darkGray.cgColor
        eraserCursor.shadowColor = UIColor.white.cgColor
        eraserCursor.shadowOffset = .zero; eraserCursor.shadowOpacity = 1
        eraserCursor.actions = ["path":NSNull(),"shadowPath":NSNull(),"lineWidth":NSNull()]
        layer.addSublayer(history); layer.addSublayer(pendingHost); layer.addSublayer(prediction); layer.addSublayer(eraserCursor)
        active.actions = ["path":NSNull(),"fillColor":NSNull()]
        prediction.actions = ["path":NSNull()]
        active.fillColor = InkColor.graphite.fillColor
        prediction.fillColor = nil
    }
    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    func display(_ strokes: [Stroke], brush: Brush) {
        let strokesChanged = saved != strokes
        guard strokesChanged || self.brush != brush else { return }
        defer {
            if strokesChanged, erases || partial || !submitted.isEmpty {
                prepareEraser()
                if !submitted.isEmpty || currentSweep != nil { redrawEraser() }
            }
        }
        if strokes.count >= saved.count,
           zip(saved, strokes).allSatisfy({ $0 == $1 }) {
            for stroke in strokes.dropFirst(saved.count) { addFrozen(stroke.frozenPath, color:stroke.frozenColor, id:stroke.id, marker:stroke.brush.kind == .highlighter) }
            saved = strokes; self.brush = brush
            return
        }
        saved = strokes; self.brush = brush
        // One fill per stroke avoids compound-path cancellation between strokes.
        erasePreview.forgetLayers()
        frozenLayers.forEach { $0.removeFromSuperlayer() }
        frozenLayers.removeAll()
        history.sublayers?.forEach { $0.removeFromSuperlayer() }
        for stroke in strokes {
            addFrozen(stroke.frozenPath, color:stroke.frozenColor, id:stroke.id, marker:stroke.brush.kind == .highlighter)
        }
    }
    func presentPending(_ stroke: Stroke) {
        guard pendingLayers[stroke.id] == nil else { return }
        let shape: CAShapeLayer
        if live.visible?.id == stroke.id, active.superlayer != nil {
            shape = active
            active = CAShapeLayer()
        } else {
            shape = inkLayer(color:stroke.frozenColor,marker:stroke.brush.kind == .highlighter)
            shape.contentsScale = density
            shape.actions = ["path":NSNull(),"fillColor":NSNull(),"zPosition":NSNull()]
            shape.path = stroke.frozenPath
            if let host = contentHost?.layer {
                shape.zPosition = topInkPosition(in:host)
                host.addSublayer(shape)
            } else { pendingHost.addSublayer(shape) }
        }
        pendingLayers[stroke.id] = shape
        if let marker = shape as? MarkerLayer { updateMarker(marker) }
    }

    /// Reconcile only against the page snapshot just installed. A write acknowledgement
    /// alone does not mean a history layer has been displayed yet.
    func reconcilePending(_ queued: [Stroke]) {
        guard !queued.isEmpty || !pendingLayers.isEmpty else { return }
        let storedIDs = Set(saved.map(\.id))
        let waiting = queued.filter { !storedIDs.contains($0.id) }
        let wanted = Set(waiting.map(\.id))
        for id in pendingLayers.keys.filter({ !wanted.contains($0) }) {
            pendingLayers.removeValue(forKey:id)?.removeFromSuperlayer()
        }
        for stroke in waiting { presentPending(stroke) }
    }

    private func addFrozen(_ outline: CGPath, color: CGColor, id: UUID, marker: Bool) {
        let pending = pendingLayers.removeValue(forKey:id)
        let shape = pending ?? inkLayer(color:color,marker:marker)
        shape.contentsScale = density
        shape.path = outline
        let parent = contentHost?.layer ?? history
        if shape.superlayer !== parent { parent.addSublayer(shape) }
        frozenLayers.append(shape)
    }
    private func sample(_ touch: UITouch) -> Sample {
        let p = touch.preciseLocation(in: self)
        if touch.type == .direct { return Sample(Point(p.x,p.y),max(0,touch.timestamp-firstTime)) }
        let pressure = traitCollection.forceTouchCapability == .available || touch.force > 0
            ? (touch.maximumPossibleForce > 0 ? min(1, max(0, touch.force / touch.maximumPossibleForce)) : nil) : nil
        var value = Sample(Point(p.x, p.y), max(0, touch.timestamp-firstTime), pressure: pressure.map { Double($0) },
                      altitude: touch.altitudeAngle, azimuth: touch.azimuthAngle(in: self))
        value.estimatedMask = touch.estimatedProperties.rawValue
        value.awaitingMask = touch.estimatedPropertiesExpectingUpdates.rawValue
        value.updateIndex = touch.estimationUpdateIndex?.intValue
        return value
    }
    private func ingest(_ touch: UITouch, event: UIEvent?, predicting: Bool) {
        let previousCount = actual.count
        for item in event?.coalescedTouches(for: touch) ?? [touch] {
            let value = sample(item)
            if let last = actual.last, value.seconds < last.seconds { continue }
            if actual.last == value { continue }
            if let index = item.estimationUpdateIndex?.intValue, !item.estimatedPropertiesExpectingUpdates.isEmpty {
                indices[index] = actual.count
            }
            actual.append(value)
        }
        if actual.count != previousCount || live.visible == nil { preview(lifting:!predicting) }
        prediction.path = nil
        guard predicting, let tip = actual.last?.point, let predicted = event?.predictedTouches(for:touch), !predicted.isEmpty else { return }
        // A broad marker already covers the near tip. A second translucent layer
        // there would darken a single stroke.
        guard !strokeBrush.usesSweptNib, strokeBrush.kind != .highlighter, strokeBrush.kind != .brushPen, strokeBrush.kind != .pencil,
              !(strokeBrush.kind == .fountain && strokeBrush.version >= 2),
              let next = predicted.first else { return }
        let p = next.preciseLocation(in:self), dx = p.x-tip.x, dy = p.y-tip.y
        let length = hypot(dx,dy)
        guard length > 0 else { return }
        let fraction = min(1,1/(pageScale*length))
        prediction.strokeColor = strokeColor.fillColor
        prediction.lineWidth = max(0.35,strokeBrush.width*0.25)
        prediction.path = path([tip,Point(tip.x+dx*fraction,tip.y+dy*fraction)],closed:false)
    }
    private var pageScale: CGFloat {
        guard let window else { return 1 }
        let a = convert(CGPoint.zero,to:window), b = convert(CGPoint(x:1,y:0),to:window)
        return max(0.01,hypot(b.x-a.x,b.y-a.y))
    }

    private func preview(lifting: Bool = false, revisingDisplayed: Bool = false) {
        guard !actual.isEmpty else { return }
        do {
            let scale = max(1,(window?.screen.scale ?? 1)*pageScale)
            let previous = live.visible?.id
            if revisingDisplayed { try live.reviseDisplayed(actual) }
            else { try live.update(actual,brush:strokeBrush,color:strokeColor,lifting:lifting,pointTolerance:0.5/scale) }
            if previous != live.visible?.id {
                active.path = live.visible?.frozenPath
                if let marker = active as? MarkerLayer { updateMarker(marker) }
            }
        }
        catch { failure(error.localizedDescription) }
    }
    @objc private func eraseTap(_ gesture: UITapGestureRecognizer) {
        guard erases, drawing == nil, gesture.state == .ended else { return }
        let p = gesture.location(in:self)
        eraseBatch([Point(p.x,p.y)])
        commitErase()
    }

    private func applyErase(_ sweep:EraserPreview.Sweep) -> (CGRect,Set<UUID>) {
        erasePreview.apply(sweep,strokes:saved,layers:frozenLayers,targets:targets,locked:lockedRefs,legacy:glyphCache)
    }

    private func redrawEraser() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        var dirty = erasePreview.restore()
        for entry in submitted { dirty = dirty.union(applyErase(entry.sweep).0) }
        if let currentSweep {
            let (region,selected) = applyErase(currentSweep)
            dirty = dirty.union(region); hits = selected
        }
        if !dirty.isNull { appearanceChanged(dirty) }
        CATransaction.commit()
    }

    private func eraseBatch(_ points:[Point]) {
        guard let tip = points.last else { return }
        if currentSweep == nil { currentSweep = .init(whole:erases,radius:eraserRadius,points:[]) }
        let radius = currentSweep!.radius
        var batch = [Point]()
        if let previous = currentSweep?.points.last { batch.append(previous) }
        for p in points where batch.last != p {
            currentSweep?.points.append(p)
            batch.append(p)
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if !batch.isEmpty {
            let (dirty,selected) = applyErase(.init(whole:erases,radius:radius,points:batch))
            hits.formUnion(selected)
            if !dirty.isNull { appearanceChanged(dirty) }
        }
        let circle = CGPath(ellipseIn:CGRect(x:tip.x-radius,y:tip.y-radius,width:2*radius,height:2*radius),transform:nil)
        eraserCursor.lineWidth = 1/pageScale
        eraserCursor.shadowRadius = 1/pageScale
        eraserCursor.path = circle; eraserCursor.shadowPath = nil
        CATransaction.commit()
    }

    private func sweep(_ touch: UITouch, event: UIEvent?) {
        eraseBatch((event?.coalescedTouches(for:touch) ?? [touch]).map { sample in
            let p = sample.preciseLocation(in:self); return Point(p.x,p.y)
        })
    }

    private func commitErase() {
        guard let gesture = currentSweep, !gesture.points.isEmpty, !hits.isEmpty else { clear(); return }
        let ids = gesture.whole ? targets.compactMap { hits.contains($0.id) ? $0.id : nil } : nil
        let token = UUID()
        let save = submitErase
        submitted.append((token,gesture))
        currentSweep = nil
        clear()
        Task { [weak self] in
            await save(gesture.points,gesture.radius,ids)
            guard let self, let index = submitted.firstIndex(where:{ $0.id == token }) else { return }
            submitted.remove(at:index)
            redrawEraser()
        }
    }

    private func multipleFingers(in event: UIEvent?) -> Bool {
        (event?.allTouches ?? []).filter { $0.type == .direct && $0.phase != .cancelled && $0.phase != .ended }.count > 1
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let pencil = touches.first { $0.type == .pencil }
        if pencil != nil, drawing?.type == .direct { clear() }
        if drawing?.type == .pencil, pencil == nil { return }
        let direct = touches.first { $0.type == .direct }
        if pencil == nil, partial || fingerWriting, multipleFingers(in:event) { clear(); return }
        guard let touch = pencil ?? (partial || fingerWriting ? direct : nil) else { return }
        if pendingFinish != nil { finish() }
        guard drawing == nil else { return }
        pencilDown = touch.type == .pencil
        willBeginInput()
        drawing = touch; firstTime = touch.timestamp
        if partial || erases { sweep(touch,event:event); return }
        beginStyle()
        ingest(touch, event: event, predicting: true)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let drawing, touches.contains(drawing) else { return }
        if drawing.type == .direct, multipleFingers(in:event) { clear(); return }
        if partial || erases { sweep(drawing, event: event); return }
        ingest(drawing, event: event, predicting: true)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let drawing, touches.contains(drawing) else { return }
        pencilDown = false
        if partial || erases { sweep(drawing,event:event); commitErase(); return }
        ingest(drawing, event: event, predicting: false)
        if indices.isEmpty { finish(); return }
        let work = DispatchWorkItem { [weak self] in self?.finish() }
        pendingFinish = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }
    override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
        var changed = false
        for touch in touches {
            guard let key = touch.estimationUpdateIndex?.intValue, let i = indices[key] else { continue }
            let update = sample(touch)
            let awaiting = UITouch.Properties(rawValue:actual[i].awaitingMask ?? 0)
            if awaiting.contains(.force) {
                if !touch.estimatedProperties.contains(.force), touch.maximumPossibleForce > 0 {
                    actual[i].pressure = min(1,max(0,Double(touch.force / touch.maximumPossibleForce)))
                } else if let pressure = update.pressure {
                    actual[i].pressure = pressure
                }
            }
            if awaiting.contains(.altitude) { actual[i].altitude = update.altitude }
            if awaiting.contains(.azimuth) { actual[i].azimuth = update.azimuth }
            if awaiting.contains(.location) { actual[i].point = update.point }
            changed = true
            actual[i].estimatedMask = update.estimatedMask; actual[i].awaitingMask = update.awaitingMask
            if touch.estimatedPropertiesExpectingUpdates.isEmpty { indices.removeValue(forKey: key) }
        }
        if pendingFinish != nil {
            if changed, strokeBrush.version >= 7 { preview(revisingDisplayed:true) }
            if indices.isEmpty { finish() }
        } else if changed { preview() }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let drawing, touches.contains(drawing) { clear() }
    }
    func cancelActiveMarkerForSelection() {
        if drawing != nil,brush.kind == .highlighter,pendingFinish == nil { clear() }
    }

    func finishLensInput() {
        if !actual.isEmpty { finish() } else { leavePage() }
    }

    func leavePage() {
        lasso.reset()
        if pendingFinish != nil { finish() } else { clear() }
    }
    private func finish() {
        defer { clear() }
        guard !actual.isEmpty else { return }
        if let stroke = live.freeze(recording:actual) { committed(stroke) }
    }
    private func clear() {
        pencilDown = false
        if currentSweep != nil { currentSweep = nil; redrawEraser() }
        hits.removeAll()
        eraserCursor.path = nil
        pendingFinish?.cancel(); pendingFinish = nil; drawing = nil
        indices.removeAll(); actual.removeAll()
        live = LiveInk()
        active.removeFromSuperlayer(); active.path = nil; prediction.path = nil
    }
}
#endif
