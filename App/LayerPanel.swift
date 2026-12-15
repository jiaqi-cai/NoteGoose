// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import Combine
import UniformTypeIdentifiers
import DocumentCore
import EditorKit
import PDFEngine
import Persistence
import ImageEngine
import InkGeometry

struct LayerSelection: Identifiable {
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

struct LayerPanel: View {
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
