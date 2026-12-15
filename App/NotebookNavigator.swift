import SwiftUI
import DocumentCore
import Persistence
import PDFEngine

struct NotebookNavigationRequest: Identifiable {
    let id = UUID()
    let tab: NavigatorTab
    let anchor: ReadingPosition
}

enum NavigatorTab: String, Identifiable {
    case bookmarks, outline, search
    var id: Self { self }
}

struct NotebookNavigator<Content: View>: View {
    @State private var tab = NavigatorTab.outline
    let close: () -> Void
    @ViewBuilder let content: (NavigatorTab) -> Content

    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:4) {
                if tab == .bookmarks {
                    EditorIcon(title:String(localized: "返回目录"),symbol:"chevron.backward") { tab = .outline }
                }
                Text(tab == .bookmarks ? String(localized: "书签") : String(localized: "目录")).font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if tab == .outline {
                    EditorIcon(title:String(localized: "书签"),symbol:"bookmark") { tab = .bookmarks }
                }
                EditorIcon(title:String(localized: "关闭"),symbol:"xmark",action:close)
            }.padding(.horizontal,10).padding(.vertical,2)
                .floatingNavigationChrome(in:Capsule()).padding(6)
            content(tab).frame(maxWidth:.infinity,maxHeight:.infinity)
        }
        .navigationPanelSurface()
        .shadow(color:.black.opacity(0.12),radius:6,y:2)
    }
}

/// A persistent page strip for referring back and forth while the editor stays usable.
struct NotebookPageRail<AddPage:View>: View {
    let note: Notebook
    let current: UUID
    let store: NotebookStore
    let select: (UUID) -> Void
    let index: Int
    let positionIdentifier: String
    let organize, jump: () -> Void
    let dragWindow: UUID
    let movePage: ((PageCardDrag,UUID) -> Bool)?
    let insertPDF: ((UUID,InsertionSide,Result<DroppedLibraryFile,Error>) -> Void)?
    @State private var renderer = ThumbnailRenderer()
    let axis: ReaderScrollAxis
    @ViewBuilder let addPage: AddPage
    @State private var position = ScrollPosition(idType:UUID.self)
    private var horizontal: Bool { axis == .horizontal }

    private var header: some View {
        VStack(spacing:0) {
            HStack(spacing:0) {
                addPage
                Button(action:organize) {
                    Image(systemName:"square.grid.2x2").frame(width:44,height:44).contentShape(Rectangle())
                }.accessibilityLabel("页面管理").help("页面管理")
            }
            Button(action:jump) {
                Text("\(index+1) / \(note.pages.count)").font(.caption.monospacedDigit())
                    .lineLimit(1).minimumScaleFactor(0.75).frame(minWidth:44,minHeight:44).contentShape(Rectangle())
            }.accessibilityIdentifier(positionIdentifier).accessibilityLabel("跳转到页")
             .accessibilityValue("\(index+1) / \(note.pages.count)")
        }.frame(maxWidth:.infinity)
    }

    private var pages: some View {
        ForEach(Array(note.pages.enumerated()),id:\.element.id) { offset,page in
            Button { select(page.id) } label: {
                VStack(spacing:4) {
                    ThumbnailCell(page:page,url:note.hash(for:page).map(store.asset),store:store,
                        renderer:renderer,live:true)
                        .frame(maxWidth:.infinity).frame(height:horizontal ? 64 : 116)
                    Text(String(offset+1)).font(.caption.monospacedDigit())
                }.padding(5).contentShape(Rectangle())
                 .overlay { if current == page.id { RoundedRectangle(cornerRadius:8).strokeBorder(.primary,lineWidth:2) } }
            }.buttonStyle(.plain).frame(width:horizontal ? 110 : nil).id(page.id)
             .accessibilityLabel(String(localized: "第 \(offset+1) 页")).accessibilityIdentifier("rail-page-\(offset+1)")
             .accessibilityValue(page.sourceIndex.map { String(localized: "原 PDF 第 \($0+1) 页") } ?? String(localized: "笔记页"))
             .accessibilityAddTraits(current == page.id ? .isSelected : [])
             .modifier(ReorderPageCard(item:movePage == nil ? nil : PageCardDrag(document:note.id,page:page.id,library:store.root,window:dragWindow),
                                       axis:axis,dropPDF:insertPDF.map { insert in { result,side in insert(page.id,side,result) } }) { dragged in
                 movePage?(dragged,page.id) ?? false
             })

        }
    }

    var body: some View {
        let layout = horizontal ? AnyLayout(HStackLayout(spacing:0)) : AnyLayout(VStackLayout(spacing:0))
        layout {
            header.frame(width:horizontal ? 132 : nil)
            PanelScrollView(horizontal:horizontal,identifier:"rail-scroll-thumb",label:String(localized: "页面栏滚动条"),position:$position) {
                if horizontal {
                    LazyHStack(spacing:12) { pages }.scrollTargetLayout().padding(.horizontal,10).padding(.bottom,18)
                } else {
                    LazyVStack(spacing:12) { pages }.scrollTargetLayout().padding(.leading,6).padding(.trailing,20).padding(.vertical,8)
                }
            }
            .onAppear { position.scrollTo(id:current,anchor:.center) }
            .onChange(of:current) { _,next in position.scrollTo(id:next,anchor:.center) }
            .onChange(of:axis) { _,_ in position.scrollTo(id:current,anchor:.center) }
        }.navigationPanelSurface(radius:16)
    }
}

private struct HeadingDraft: Identifiable {
    let id: UUID
    let before: NotebookContents?
    let visible: NotebookContents
    let item: NotebookHeading
    let isNew: Bool
}

struct OutlinePanel: View {
    let note: Notebook
    let index: Int
    let anchor: ReadingPosition
    let editable: Bool
    @ObservedObject var library: LibraryModel
    let asset: @Sendable (String)->URL
    let select: (NotebookHeading)->Void
    @State private var contents: NotebookContents?
    @State private var loaded: Notebook?
    @State private var failure: String?
    @State private var managing = false
    @State private var restoring = false
    @State private var draft: HeadingDraft?

    private func currentHeading(in headings:[NotebookHeading],numbers:[UUID:Int]) -> NotebookHeading? {
        guard let readingPage = numbers[anchor.pageID] else { return nil }
        var result:NotebookHeading?
        var best = (0,-Double.infinity)
        for item in headings {
            guard let number = item.pageID.flatMap({ numbers[$0] }),number <= readingPage else { continue }
            let y = item.position(on:note.pages[number-1])?.y ?? 0
            guard number < readingPage || y <= anchor.point.y else { continue }
            if (number,y) > best {
                best = (number,y)
                result = item
            }
        }
        return result
    }

    var body: some View {
        VStack(spacing:0) {
            Group {
                if let failure { Text(failure).foregroundStyle(.secondary) }
                else if let contents,loaded == note {
                    let numbers = Dictionary(uniqueKeysWithValues:note.pages.enumerated().map { ($0.element.id,$0.offset+1) })
                    if contents.headings.isEmpty {
                        ContentUnavailableView("暂无目录",systemImage:"list.bullet.indent",
                            description:editable ? Text("把当前阅读位置添加为章节。") : nil)
                    } else {
                        let current = currentHeading(in:contents.headings,numbers:numbers)
                        let groups = Set(zip(contents.headings,contents.headings.dropFirst()).compactMap { item,next in
                            next.depth > item.depth ? item.id : nil
                        })
                        OutlineList(headings:contents.headings,numbers:numbers,current:current?.id,
                                    groups:groups,managing:managing) { item in
                            if managing { draft = HeadingDraft(id:item.id,before:note.contents,visible:contents,item:item,isNew:false) }
                            else { select(item) }
                        }
                    }
                } else { ProgressView(String(localized: "读取目录")) }
            }
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .safeAreaInset(edge:.bottom) {
                if managing,editable,note.contents != nil {
                    Button { restoring = true } label: {
                        Text(note.pages.contains(where:{ $0.sourceIndex != nil }) ? String(localized: "恢复原件目录") : String(localized: "清空目录"))
                            .frame(maxWidth:.infinity,minHeight:44).contentShape(Rectangle())
                    }
                    .alert("恢复自动目录？",isPresented:$restoring) {
                        Button("取消",role:.cancel) {}
                        Button("恢复目录",role:.destructive) {
                            let before = note.contents
                            Task { _ = await library.editPages(.editContents(page:anchor.pageID,before:before,after:nil)) }
                        }
                    } message: { Text("将移除笔记中自定义的章节，可通过撤销恢复。") }
                }
            }
            if editable,let contents,loaded == note {
                HStack {
                    if !contents.headings.isEmpty || note.contents != nil {
                        Button(managing ? String(localized: "结束编辑目录") : String(localized: "编辑目录")) { managing.toggle() }
                            .frame(minHeight:44)
                    }
                    Spacer()
                    EditorIcon(title:String(localized: "添加章节"),symbol:"plus") {
                        let position = library.readerViewport?.position ?? anchor
                        guard let page = note.pages.first(where:{ $0.id == position.pageID }) else { return }
                        let item = NotebookHeading(title:"",depth:0,pageID:page.id,point:position.point,mapping:page.mapping)
                        draft = HeadingDraft(id:item.id,before:note.contents,visible:contents,item:item,isNew:true)
                    }
                }.padding(.horizontal,16).padding(.bottom,4)
            }
        }
        .task(id:note) {
            failure = nil
            let work = Task.detached { [note,index,asset] in try NotebookOutline.contents(note,near:index,asset:asset) }
            do {
                let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                contents = result; loaded = note
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
        .sheet(item:$draft) { entry in
            HeadingForm(draft:entry,anchor:anchor,note:note) { value in
                let ok = await library.editPages(.editContents(page:anchor.pageID,before:entry.before,after:value))
                if ok { draft = nil }
                return ok
            }
        }
    }
}

private final class OutlineScrollTarget {
    weak var table:UITableView?
}

private struct OutlineList:View {
    let headings:[NotebookHeading]
    let numbers:[UUID:Int]
    let current:UUID?
    let groups:Set<UUID>
    let managing:Bool
    let select:(NotebookHeading)->Void
    @State private var handle = PanelScrollState()
    @State private var target = OutlineScrollTarget()

    var body:some View {
        OutlineTable(headings:headings,numbers:numbers,current:current,groups:groups,managing:managing,
                     select:select,handle:handle,target:target)
            .overlay {
                PanelScrollGrip(state:handle,horizontal:false,identifier:"outline-scroll-thumb",label:String(localized: "目录滚动条")) { fraction in
                    guard let table = target.table else { return }
                    table.setContentOffset(CGPoint(x:0,y:fraction*handle.metrics.range-table.adjustedContentInset.top),animated:false)
                }
            }
    }
}

private final class OutlineCell:UITableViewCell {
    let title = UILabel(), number = UILabel()
    private let disclosure = UIImageView(image:UIImage(systemName:"chevron.forward",withConfiguration:UIImage.SymbolConfiguration(textStyle:.caption1)))
    let action = UIButton(type:.custom)
    var choose:(()->Void)?
    private let highlight = UIView()
    var leading:CGFloat = 0
    var numberWidth:CGFloat = 0
    static let trailing:CGFloat = 32
    static let gap:CGFloat = 8
    static let disclosureWidth:CGFloat = 16

    override init(style:UITableViewCell.CellStyle,reuseIdentifier:String?) {
        super.init(style:style,reuseIdentifier:reuseIdentifier)
        contentView.clipsToBounds = true
        backgroundColor = .systemBackground
        highlight.layer.cornerRadius = 9
        highlight.backgroundColor = UIColor.label.withAlphaComponent(0.09)
        title.numberOfLines = 0
        number.textAlignment = .right
        number.textColor = .secondaryLabel
        contentView.addSubview(action)
        action.addTarget(self,action:#selector(tap),for:.touchUpInside)
        action.isPointerInteractionEnabled = true
        action.addSubview(highlight)
        highlight.isUserInteractionEnabled = false
        action.addSubview(title)
        action.addSubview(number)
        disclosure.tintColor = .tertiaryLabel
        disclosure.contentMode = .scaleAspectFit
        action.addSubview(disclosure)
        selectionStyle = .none
        isAccessibilityElement = false
    }
    required init?(coder:NSCoder) { fatalError("Programmatic cell") }

    @objc private func tap() { choose?() }

    func configureAppearance(current:Bool,managing:Bool) {
        disclosure.isHidden = !managing
        highlight.isHidden = !current
        title.textColor = .label
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        action.frame = b
        let end = b.width-Self.trailing-(disclosure.isHidden ? 0 : Self.disclosureWidth)
        disclosure.frame = CGRect(x:end+3,y:b.midY-7,width:10,height:14)
        highlight.frame = b.inset(by:UIEdgeInsets(top:1,left:5,bottom:1,right:Self.trailing-3))
        title.frame = CGRect(x:leading,y:4,width:max(1,end-numberWidth-Self.gap-leading),height:max(0,b.height-8))
        number.frame = CGRect(x:end-numberWidth,y:0,width:numberWidth,height:b.height)
    }
}

private struct OutlineTable:UIViewControllerRepresentable {
    let headings:[NotebookHeading]
    let numbers:[UUID:Int]
    let current:UUID?
    let groups:Set<UUID>
    let managing:Bool
    let select:(NotebookHeading)->Void
    let handle:PanelScrollState
    let target:OutlineScrollTarget
    @Environment(\.dynamicTypeSize) private var textSize
    init(headings:[NotebookHeading],numbers:[UUID:Int],current:UUID?,groups:Set<UUID>,managing:Bool,
         select:@escaping(NotebookHeading)->Void,handle:PanelScrollState,target:OutlineScrollTarget) {
        self.headings = headings; self.numbers = numbers; self.current = current; self.groups = groups
        self.managing = managing; self.select = select; self.handle = handle; self.target = target
    }

    func makeUIViewController(context:Context) -> Controller {
        let vc = Controller(style:.plain)
        vc.loadViewIfNeeded()
        target.table = vc.tableView
        return vc
    }
    func updateUIViewController(_ vc:Controller,context:Context) {
        vc.configure(self,textSize:textSize)
    }

    final class Controller:UITableViewController {
        var source:OutlineTable?
        var textSize:DynamicTypeSize?
        var pendingCenter:UUID?
        var width:CGFloat = 0
        var rows:[CGFloat] = []
        var regular = UIFont.preferredFont(forTextStyle:.body), strong = UIFont.preferredFont(forTextStyle:.headline)
        var digits = UIFont.preferredFont(forTextStyle:.caption1)
        var numberWidth:CGFloat = 0

        override func viewDidLoad() {
            super.viewDidLoad()
            tableView.register(OutlineCell.self,forCellReuseIdentifier:"heading")
            tableView.separatorStyle = .none
            tableView.contentInsetAdjustmentBehavior = .never
            tableView.showsVerticalScrollIndicator = false
            tableView.backgroundColor = .systemBackground
            tableView.estimatedRowHeight = 0
        }

        func configure(_ new:OutlineTable,textSize:DynamicTypeSize) {
            let previous = source
            source = new
            if previous?.headings != new.headings || previous?.numbers != new.numbers || previous?.groups != new.groups ||
                previous?.managing != new.managing || previous?.current != new.current || self.textSize != textSize {
                if previous == nil || previous?.current != new.current { pendingCenter = new.current }
                self.textSize = textSize
                width = 0
                view.setNeedsLayout()
                if view.bounds.width > 0 { view.layoutIfNeeded() }
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            let w = tableView.bounds.width
            guard let source,w > 0 else { return }
            if width != w {
                width = w
                regular = .preferredFont(forTextStyle:.body,compatibleWith:traitCollection)
                strong = .preferredFont(forTextStyle:.headline,compatibleWith:traitCollection)
                let size = UIFont.preferredFont(forTextStyle:.caption1,compatibleWith:traitCollection).pointSize
                digits = .monospacedDigitSystemFont(ofSize:size,weight:.regular)
                numberWidth = ceil((String(source.numbers.count) as NSString).size(withAttributes:[.font:digits]).width)
                rows = source.headings.map { item in
                    let available = w-indent(item)-OutlineCell.trailing-OutlineCell.gap-numberWidth-(source.managing ? OutlineCell.disclosureWidth : 0)
                    let font = source.groups.contains(item.id) ? strong : regular
                    let bounds = (item.title as NSString).boundingRect(with:CGSize(width:max(1,available),height:.greatestFiniteMagnitude),
                        options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:[.font:font],context:nil)
                    return max(44,ceil(bounds.height)+10)
                }
                tableView.reloadData()
            }
            if let pendingCenter,let row = source.headings.firstIndex(where:{ $0.id == pendingCenter }) {
                self.pendingCenter = nil
                tableView.scrollToRow(at:IndexPath(row:row,section:0),at:.middle,animated:false)
            }
            updateHandle()
        }

        private func indent(_ item:NotebookHeading)->CGFloat { 12+CGFloat(min(8,item.depth))*9 }
        override func tableView(_ tableView:UITableView,numberOfRowsInSection section:Int)->Int { rows.count }
        override func tableView(_ tableView:UITableView,heightForRowAt indexPath:IndexPath)->CGFloat { rows[indexPath.row] }
        override func tableView(_ tableView:UITableView,cellForRowAt indexPath:IndexPath)->UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier:"heading",for:indexPath) as? OutlineCell
                ?? OutlineCell(style:.default,reuseIdentifier:"heading")
            guard let source else { return cell }
            let item = source.headings[indexPath.row]
            let page = item.pageID.flatMap { source.numbers[$0] }.map(String.init)
            cell.title.text = item.title
            cell.title.font = source.groups.contains(item.id) ? strong : regular
            cell.number.font = digits
            cell.number.text = page
            cell.leading = indent(item)
            cell.numberWidth = numberWidth
            cell.configureAppearance(current:item.id == source.current,managing:source.managing)
            cell.action.accessibilityLabel = [item.title,page].compactMap { $0 }.joined(separator:", ")
            cell.action.accessibilityIdentifier = "outline-row-"+item.id.uuidString
            cell.action.isEnabled = source.managing || page != nil
            cell.action.accessibilityHint = source.managing ? String(localized: "编辑章节") : nil
            cell.choose = { source.select(item) }
            cell.setNeedsLayout()
            return cell
        }
        override func tableView(_ tableView:UITableView,didSelectRowAt indexPath:IndexPath) {
            tableView.deselectRow(at:indexPath,animated:false)
            guard let source else { return }
            let item = source.headings[indexPath.row]
            if source.managing || item.pageID.flatMap({ source.numbers[$0] }) != nil { source.select(item) }
        }
        override func scrollViewDidScroll(_ scrollView:UIScrollView) { updateHandle() }
        private func updateHandle() {
            guard let table = tableView,let source else { return }
            let range = max(0,table.contentSize.height-table.bounds.height)
            source.handle.metrics = PanelScrollMetrics(offset:table.contentOffset.y,range:range,viewport:table.bounds.height)
        }
    }
}

private struct HeadingForm: View {
    let draft: HeadingDraft
    let anchor: ReadingPosition
    let note: Notebook
    let commit: (NotebookContents) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var parent: UUID?
    @State private var slot: Int
    @State private var retarget = false
    @State private var deleting = false
    @State private var saving = false
    @State private var error: String?

    init(draft:HeadingDraft,anchor:ReadingPosition,note:Notebook,commit:@escaping (NotebookContents) async -> Bool) {
        self.draft = draft; self.anchor = anchor; self.note = note; self.commit = commit
        _title = State(initialValue:draft.item.title)
        let p = draft.visible.parent(of:draft.id),siblings = draft.visible.children(of:p)
        _parent = State(initialValue:p)
        _slot = State(initialValue:siblings.firstIndex(of:draft.id) ?? siblings.count)
    }

    private var excluded: Set<UUID> {
        guard let i = draft.visible.headings.firstIndex(where:{ $0.id == draft.id }) else { return [] }
        return Set(draft.visible.headings[draft.visible.subtree(at:i)].map(\.id))
    }
    private var siblingCount: Int { draft.visible.children(of:parent).filter { $0 != draft.id }.count }

    var body: some View {
        NavigationStack {
            Form {
                TextField("章节标题",text:$title).accessibilityIdentifier("outline-heading-title")
                Section("目录位置") {
                    Picker("上级章节",selection:$parent) {
                        Text("顶层").tag(nil as UUID?)
                        let forbidden = excluded
                        ForEach(draft.visible.headings.filter { !forbidden.contains($0.id) }) { row in
                            Text(row.title).tag(Optional(row.id))
                        }
                    }.accessibilityIdentifier("outline-parent")
                    Stepper(String(localized: "同级顺序 · 第 \(slot+1) 项"),value:$slot,in:0...siblingCount)
                }
                Section("跳转位置") {
                    let id = retarget ? anchor.pageID : draft.item.pageID
                    if let number = note.pages.firstIndex(where:{ $0.id == id }) { Text(String(localized: "第 \(number+1) 页")) }
                    else { Text("章节分组") }
                    if !draft.isNew,let i = note.pages.firstIndex(where:{ $0.id == anchor.pageID }) {
                        Button { retarget.toggle() } label: {
                            Label(retarget ? String(localized: "恢复原跳转位置") : String(localized: "改为当前阅读位置（第 \(i+1) 页）"),systemImage:retarget ? "arrow.uturn.backward" : "scope")
                                .frame(maxWidth:.infinity,minHeight:44,alignment:.leading).contentShape(Rectangle())
                        }.accessibilityIdentifier("outline-retarget")
                         .accessibilityValue(retarget ? String(localized: "已指向第 \(i+1) 页") : String(localized: "待修改"))
                    }
                }
                if !draft.isNew { Button("删除章节",role:.destructive) { deleting = true } }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(draft.isNew ? String(localized: "添加章节") : String(localized: "编辑章节"))
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("保存") { save(delete:false) }.disabled(title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }
            }.disabled(saving).interactiveDismissDisabled(saving)
             .confirmationDialog("删除此章节及其子章节？",isPresented:$deleting,titleVisibility:.visible) {
                 Button("确认删除章节",role:.destructive) { save(delete:true) }
             }
             .onChange(of:parent) { _,_ in slot = siblingCount }
        }
    }

    private func save(delete:Bool) {
        guard !saving else { return }
        do {
            var value = draft.visible
            if draft.isNew { value.headings.append(draft.item) }
            guard let i = value.headings.firstIndex(where:{ $0.id == draft.id }) else { throw NoteError.invalid(String(localized: "章节已移除")) }
            if delete { value.headings.removeSubrange(value.subtree(at:i)) }
            else {
                value.headings[i].title = title.trimmingCharacters(in:.whitespacesAndNewlines)
                if retarget, let page = note.pages.first(where:{ $0.id == anchor.pageID }) {
                    value.headings[i].pageID = page.id; value.headings[i].point = anchor.point; value.headings[i].mapping = page.mapping
                }
                try value.move(draft.id,under:parent,at:slot)
            }
            saving = true
            Task {
                if !(await commit(value)) { error = String(localized: "保存未完成，请核对最新目录。") }
                saving = false
            }
        } catch { self.error = error.localizedDescription }
    }
}
