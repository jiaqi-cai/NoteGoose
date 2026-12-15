import Combine
import DocumentCore
import ExportEngine
import Persistence
import ImageEngine
import PDFEngine
import SearchEngine
import SwiftUI
import UniformTypeIdentifiers
import UIKit

@Observable final class LibrarySearchRows {
    struct Batch {
        var hits:[LibraryTextHit] = []
        var more = false
        var error:String?
    }
    struct Request:Equatable {
        let query:String
        let entries:[LibraryEntry]
        let revision:Int
    }
    var request:Request?
    var resume:LibraryModel.SearchOrigin?
    var pendingMatch:String?

    init(resume:LibraryModel.SearchOrigin? = nil) {
        self.resume = resume
        pendingMatch = resume?.matchID
    }

    var limits = [UUID:Int]()
    var revision = 0
    var printed = [UUID:Batch]()
    var handwritten = [UUID:Batch]()

    func loadMore(_ id:UUID) {
        limits[id,default:30] += 30
        revision += 1
    }
    func retry(_ id:UUID) {
        if printed[id]?.error != nil { printed[id] = nil }
        if handwritten[id]?.error != nil { handwritten[id] = nil }
        revision += 1
    }
}

private struct ResumeNotebookCard:View {
    let item:LibraryEntry
    @ObservedObject var library:LibraryModel
    let renderer:ThumbnailRenderer
    let onOpen:(UUID) -> Void
    @State private var page:NotePage?
    @State private var source:URL?
    @State private var number:Int?
    @State private var unavailable = false

    private var preview:some View {
        ZStack {
            RoundedRectangle(cornerRadius:8).fill(Color.primary.opacity(0.06))
            if let page {
                ThumbnailCell(page:page,url:source,store:library.store,renderer:renderer,live:true)
                    .padding(6).accessibilityHidden(true)
            } else { Image(systemName:"book.pages").font(.title2).foregroundStyle(.secondary) }
        }
    }

    var body:some View {
        Button {
            onOpen(item.id)
        } label: {
            VStack(alignment:.leading,spacing:4) {
                preview.frame(height:84)
                    .overlay(alignment: .topTrailing) {
                        if library.blockedReasons[item.id] != nil {
                            Image(systemName: "icloud.slash").font(.callout)
                                .padding(6).background(.regularMaterial, in: Circle()).padding(3)
                        }
                    }
                Text(item.title).font(.subheadline.weight(.medium)).lineLimit(2)
                if unavailable { Image(systemName:"exclamationmark.triangle").accessibilityLabel("无法读取页面预览") }
            }.contentShape(Rectangle())
        }.accessibilityLabel(item.title)
         .accessibilityIdentifier("open-tab-"+item.id.uuidString)
         .accessibilityValue(library.blockedReasons[item.id] != nil ? String(localized: "此笔记的同步已暂停") : number.map { String(localized: "第 \($0) 页，共 \(item.pageCount) 页") } ?? "")
         .task(id:item.id) {
             page = nil; source = nil; number = nil; unavailable = false
             do {
                 guard let (book,index) = try await library.resumePreview(item.id),!Task.isCancelled else { return }
                 let selected = book.pages[index]
                 source = book.hash(for:selected).flatMap { library.store?.asset($0) }
                 page = selected; number = index+1
             } catch { if !Task.isCancelled { unavailable = true } }
         }
    }
}


private struct NotebookWindowButton:View {
    let document:UUID
    let afterOpen:() -> Void
    @EnvironmentObject private var library:LibraryModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supported

    var body:some View {
        if supported {
            Button {
                let selectedLibrary = library.selectedLibraryID
                Task {
                    do {
                        guard let store = library.store else { return }
                        let book = try await store.notebook(document)
                        let saved = try await library.readingAnchor(for:document)
                        guard library.selectedLibraryID == selectedLibrary,let first = book.pages.first else { return }
                        let anchor = saved.flatMap { pos in book.pages.contains(where:{ $0.id == pos.pageID }) ? pos : nil }
                            ?? ReadingPosition(pageID:first.id,point:Point(first.mapping.width/2,0),alignment:Point(0.5,0),zoom:1)
                        openWindow(id:"notebook-view",value:NotebookWindowRequest(requestID:UUID(),
                            library:selectedLibrary,document:document,page:anchor.pageID,point:anchor.point,alignment:anchor.alignment,zoom:anchor.zoom))
                        afterOpen()
                    } catch { library.message = error.localizedDescription }
                }
            } label: {
                Label("在新窗口打开",systemImage:"plus.rectangle.on.rectangle")
            }.accessibilityIdentifier("new-window-"+document.uuidString).help("在新窗口打开")
        }
    }
}


struct WorkspaceNotebookPicker:View {
    @EnvironmentObject private var library:LibraryModel
    let close:() -> Void
    let history:(() -> Void)?
    @State private var query = ""
    @State private var renderer = ThumbnailRenderer()

    private var entries:[LibraryEntry] {
        let recent = Dictionary(uniqueKeysWithValues:library.recentIDs.enumerated().map { ($0.element,$0.offset) })
        let folderNames = Dictionary(uniqueKeysWithValues:library.catalog.folders.map { ($0.id,$0.name) })
        return library.catalog.entries.filter { item in
            guard !item.trashed else { return false }
            return query.isEmpty || item.title.localizedCaseInsensitiveContains(query) ||
                item.folder.flatMap { folderNames[$0] }?.localizedCaseInsensitiveContains(query) == true
        }.sorted { a,b in
            if (a.id == library.active?.id) != (b.id == library.active?.id) { return a.id == library.active?.id }
            let openA = library.tabs.documents.contains(a.id), openB = library.tabs.documents.contains(b.id)
            if openA != openB { return openA }
            let left = recent[a.id] ?? Int.max, right = recent[b.id] ?? Int.max
            if left != right { return left < right }
            let comparison = a.title.localizedStandardCompare(b.title)
            return comparison == .orderedSame ? a.id.uuidString < b.id.uuidString : comparison == .orderedAscending
        }
    }

    var body: some View {
        VStack(spacing:8) {
            HStack {
                Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                TextField("笔记或文件夹名称",text:$query).textInputAutocapitalization(.never)
                    .autocorrectionDisabled().submitLabel(.search).accessibilityIdentifier("tab-notebook-search")
                EditorIcon(title:String(localized: "在本机新建笔记"),symbol:"square.and.pencil") {
                    close()
                    Task { await library.add(nil) }
                }
            }
            Divider()
            if entries.isEmpty {
                ContentUnavailableView(query.isEmpty ? String(localized: "没有其他笔记") : String(localized: "没有匹配的笔记"),
                                       systemImage:query.isEmpty ? "books.vertical" : "magnifyingglass")
            } else {
                ScrollView {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:100),spacing:10)],alignment:.leading,spacing:12) {
                        ForEach(entries) { item in
                            notebook(item)
                        }
                    }.padding(.horizontal,8)
                }
            }
        }.padding(8).frame(idealWidth:300,maxWidth:320,minHeight:180,idealHeight:320,maxHeight:340)
    }

    private func notebook(_ item:LibraryEntry) -> some View {
        let current = item.id == library.active?.id
        return VStack(alignment:.leading,spacing:0) {
            ResumeNotebookCard(item:item,library:library,renderer:renderer,
                onOpen:{ id in
                    close()
                    if !current { Task { await library.openEntry(id) } }
                })
                .buttonStyle(.plain)
            HStack(spacing:0) {
                NotebookWindowButton(document:item.id,afterOpen:close).labelStyle(.iconOnly).frame(minWidth:44,minHeight:44)
                Spacer(minLength:0)
                if library.tabs.documents.contains(item.id) {
                    if current,let history {
                        EditorIcon(title:String(localized: "版本历史"),symbol:"clock.arrow.circlepath",action:history)
                    }
                    EditorIcon(title:String(localized: "关闭标签\(item.title)"),symbol:"xmark") {
                        close()
                        Task { await library.closeTab(item.id) }
                    }
                }
            }
        }
        .padding(4)
        .overlay { if current { RoundedRectangle(cornerRadius:10).strokeBorder(Color.accentColor,lineWidth:2).allowsHitTesting(false) } }
        .accessibilityElement(children:.contain)
    }
}


private struct LibraryPageMatches: View {
    let entries: [LibraryEntry]
    let choose: (LibraryTextHit,LibrarySearchDestination) -> Void
    let query:String
    let hasNotebookMatches:Bool
    @State private var worker: LibrarySearch
    let rows:LibrarySearchRows
    @State private var status: String?
    @State private var chosen: LibraryTextHit?
    @State private var problem: String?

    init(store:NotebookStore,rows:LibrarySearchRows,entries:[LibraryEntry],query:String,hasNotebookMatches:Bool,
         choose:@escaping (LibraryTextHit,LibrarySearchDestination)->Void) {
        self.rows = rows
        self.entries = entries
        self.choose = choose
        _worker = State(initialValue:LibrarySearch(store:store))
        self.query = query
        self.hasNotebookMatches = hasNotebookMatches
    }
    private var request:LibrarySearchRows.Request {
        .init(query:query,entries:entries,revision:rows.revision)
    }

    @MainActor private func search(_ current:LibrarySearchRows.Request,ink:Bool) async {
        for entry in entries {
            guard !Task.isCancelled else { return }
            let limit = rows.limits[entry.id] ?? 30
            let previous = ink ? rows.handwritten[entry.id] : rows.printed[entry.id]
            if let previous, !previous.more || previous.hits.count >= limit { continue }
            var batch = LibrarySearchRows.Batch()
            do {
                let found:[LibraryTextHit]
                if ink {
                    found = try await worker.findHandwriting(in:entry.id,query:current.query,limit:limit+1)
                } else {
                    found = try await worker.find(in:entry.id,query:current.query,limit:limit+1)
                }
                batch.hits = Array(found.prefix(limit))
                batch.more = found.count > limit
            } catch {
                batch.hits = previous?.hits ?? []
                batch.error = (ink ? String(localized: "手写笔记：") : String(localized: "正文：")) + error.localizedDescription
            }
            guard !Task.isCancelled,request == current else { return }
            if ink { rows.handwritten[entry.id] = batch } else { rows.printed[entry.id] = batch }
        }
    }

    var body: some View {
        LazyVStack(alignment:.leading,spacing:12) {
            if let status { HStack { ProgressView(); Text(status).foregroundStyle(.secondary) } }
            if rows.request?.query == query && rows.request?.entries == entries {
                if status == nil && rows.printed.count == entries.count && rows.handwritten.count == entries.count &&
                    !rows.printed.values.contains(where:{ !$0.hits.isEmpty || $0.error != nil }) &&
                    !rows.handwritten.values.contains(where:{ !$0.hits.isEmpty || $0.error != nil }) && !hasNotebookMatches {
                    ContentUnavailableView("没有找到匹配项",systemImage:"magnifyingglass")
                }
                if let problem { Text(problem).foregroundStyle(.red) }
                ForEach(entries) { entry in
                    let body = rows.printed[entry.id] ?? LibrarySearchRows.Batch()
                    let ink = rows.handwritten[entry.id] ?? LibrarySearchRows.Batch()
                    if !body.hits.isEmpty || !ink.hits.isEmpty || body.error != nil || ink.error != nil {
                        let matches = (body.hits + ink.hits).sorted { $0.number < $1.number }
                        Text(entry.title).font(.headline).accessibilityAddTraits(.isHeader)
                        ForEach(matches) { hit in
                            Button { chosen = hit } label: {
                                VStack(alignment:.leading,spacing:4) {
                                    HStack {
                                        if hit.id == rows.resume?.matchID {
                                            Image(systemName:"checkmark").accessibilityLabel("上次查看")
                                        }
                                        Text(String(localized: "第 \(hit.number) 页 · \(hit.label)"))
                                    }.font(.caption).foregroundStyle(.secondary)
                                    Text(hit.excerpt).lineLimit(2)
                                }.padding(.horizontal,12).padding(.vertical,6)
                                 .frame(maxWidth:.infinity,minHeight:48,alignment:.leading)
                                 .background(.background,in:RoundedRectangle(cornerRadius:10))
                                 .contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(chosen != nil)
                             .id(hit.id)
                             .accessibilityIdentifier("library-match-"+hit.id)
                             .accessibilityHint(String(localized: "打开\(entry.title)"))
                        }
                        if body.more || ink.more {
                            let limit = rows.limits[entry.id] ?? 30
                            let loading = (body.more && body.hits.count < limit) || (ink.more && ink.hits.count < limit)
                            Button(loading ? String(localized: "正在加载") : String(localized: "显示更多匹配")) { rows.loadMore(entry.id) }
                                .frame(minHeight:44)
                                .disabled(loading)
                                .accessibilityHint(entry.title)
                        }
                        if let error = body.error ?? ink.error {
                            Text(error).foregroundStyle(.secondary)
                            Button("重新搜索") { rows.retry(entry.id) }
                        }
                    }
                }
            }
        }
        .scrollTargetLayout()
        .task(id:request) {
            let current = request
            let newSearch = rows.request?.query != current.query || rows.request?.entries != current.entries
            if newSearch {
                rows.printed = [:]; rows.handwritten = [:]
                rows.limits = rows.resume?.term == current.query ? rows.resume?.limits ?? [:] : [:]
            }
            rows.request = current
            chosen = nil; problem = nil; status = nil
            guard !current.query.isEmpty else { return }
            if rows.printed.count < entries.count || rows.handwritten.count < entries.count { status = String(localized: "查找中") }
            do {
                if newSearch { try await Task.sleep(for:.milliseconds(180)) }
                async let body:Void = search(current,ink:false)
                async let ink:Void = search(current,ink:true)
                _ = await (body,ink)
                try Task.checkCancellation()
                status = nil
            } catch { if !Task.isCancelled { problem = error.localizedDescription; status = nil } }
        }
        .task(id:chosen?.id) {
            guard let chosen else { return }
            do {
                let destination = try await worker.locate(chosen,query:request.query)
                try Task.checkCancellation()
                choose(chosen,destination)
                self.chosen = nil
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription; self.chosen = nil }
            }
        }
    }
}


struct NotebookSplitDraft:Identifiable {
    let note:Notebook
    let pages:[UUID]
    let folder:UUID?
    var id:UUID { note.id }
}

struct NotebookSplitForm:View {
    @EnvironmentObject private var library:LibraryModel
    @Environment(\.dismiss) private var dismiss
    let draft:NotebookSplitDraft
    @State private var first:String
    @State private var second:String
    init(draft:NotebookSplitDraft) {
        self.draft = draft
        _first = State(initialValue:draft.note.title+String(localized: " 选页"))
        _second = State(initialValue:draft.note.title+String(localized: " 余页"))
    }
    var body:some View {
        NavigationStack {
            Form {
                Section(String(localized: "所选 \(draft.pages.count) 页")) { TextField("所选页笔记本名称",text:$first) }
                Section(String(localized: "其余 \(draft.note.pages.count-draft.pages.count) 页")) { TextField("其余页笔记本名称",text:$second) }
            }.navigationTitle(String(localized: "拆分为两本新笔记"))
             .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button(String(localized: "创建两本笔记")) {
                        let request = NotebookComposition.split(source:draft.note.id,selected:draft.pages,
                            selectedTitle:first,remainderTitle:second)
                        Task { if await library.compose(request,folder:draft.folder) { dismiss() } }
                    }.disabled(first.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ||
                        second.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }
             }.disabled(library.working)
        }
    }
}

/// Lightweight content search supplement for the system document browser.
/// It never becomes a second file manager: results are bound to real document
/// IDs and open the corresponding working file at the matching page.
struct NotebookSearchView: View {
    @EnvironmentObject private var library: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var query:String
    @State private var rows:LibrarySearchRows
    @State private var position = ScrollPosition(idType:String.self)

    init(resume:LibraryModel.SearchOrigin? = nil) {
        _query = State(initialValue:resume?.term ?? "")
        _rows = State(initialValue:LibrarySearchRows(resume:resume))
    }

    private var hasPendingMatch:Bool {
        guard let id = rows.pendingMatch else { return false }
        return rows.printed.values.contains { $0.hits.contains { $0.id == id } }
            || rows.handwritten.values.contains { $0.hits.contains { $0.id == id } }
    }
    @FocusState private var searchFocused:Bool
    @State private var opening = false
    @State private var problem: String?

    private var term:String { query.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var entries:[LibraryEntry] { library.catalog.entries.filter { !$0.trashed } }
    private var titleMatches:[LibraryEntry] {
        guard !term.isEmpty else { return [] }
        return entries.filter { $0.title.localizedCaseInsensitiveContains(term) }
    }

    private func open(_ id:UUID,search:LibraryModel.SearchSelection? = nil) {
        guard !opening else { return }
        opening = true; problem = nil
        Task {
            await library.openEntry(id,at:search?.destination.page,search:search)
            if library.active?.id != id {
                opening = false
                problem = library.message ?? String(localized: "无法打开这篇笔记")
            } else { dismiss() }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if term.isEmpty {
                    ContentUnavailableView("搜索笔记正文与手写",systemImage:"magnifyingglass",
                        description:Text("输入标题、正文或手写中的词语。"))
                } else if let store = library.store {
                    ScrollView {
                        VStack(alignment:.leading,spacing:14) {
                            if !titleMatches.isEmpty {
                                Text("笔记").font(.headline)
                                ForEach(titleMatches) { item in
                                    Button { open(item.id) } label: {
                                        HStack {
                                            Image(systemName:"book.closed").foregroundStyle(.secondary)
                                            VStack(alignment:.leading,spacing:3) {
                                                Text(item.title).font(.body.weight(.medium)).lineLimit(2)
                                                Text(String(localized: "共 \(item.pageCount) 页")).font(.caption).foregroundStyle(.secondary)
                                            }
                                            Spacer(minLength:0)
                                            Image(systemName:"chevron.forward").font(.caption).foregroundStyle(.tertiary)
                                        }.padding(12).frame(maxWidth:.infinity,minHeight:56,alignment:.leading)
                                         .background(.background,in:RoundedRectangle(cornerRadius:12))
                                         .contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                     .accessibilityIdentifier("search-title-"+item.id.uuidString)
                                }
                            }
                            LibraryPageMatches(store:store,rows:rows,entries:entries,query:term,
                                               hasNotebookMatches:!titleMatches.isEmpty) { hit,destination in
                                let origin = LibraryModel.SearchOrigin(term:term,matchID:hit.id,limits:rows.limits)
                                open(hit.document,search:.init(destination:destination,origin:origin))
                            }
                            if let problem { Text(problem).foregroundStyle(.red) }
                        }.padding(16)
                    }
                    .scrollPosition($position)
                    .onChange(of:hasPendingMatch,initial:true) { _,found in
                        guard found,let id = rows.pendingMatch else { return }
                        position.scrollTo(id:id,anchor:.center)
                        rows.pendingMatch = nil
                    }
                } else { ProgressView(String(localized: "正在读取索引")) }
            }
            .navigationTitle("搜索笔记")
            .searchable(text:$query,placement:.navigationBarDrawer(displayMode:.always),prompt:String(localized: "标题、正文或手写"))
            .searchFocused($searchFocused)
            .onAppear { searchFocused = rows.resume == nil }
            .onChange(of:term) { _,_ in
                rows.pendingMatch = nil
                rows.resume = nil
                position.scrollTo(edge:.top)
                problem = nil
            }
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
            }
            .interactiveDismissDisabled(opening)
        }
    }
}

private struct LibrarySettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ReaderPreferences.fingerWriting) private var fingerWriting = false
    @AppStorage(ReaderPreferences.leftHanded) private var leftHanded = false
    @AppStorage(ReaderPreferences.partialEraser) private var partialEraser = false
    @AppStorage(ReaderPreferences.nightPaper) private var nightPaper = false
    @AppStorage private var singlePage:Bool
    @AppStorage private var axis:ReaderScrollAxis

    init(preferencePrefix:String) {
        let key = ReaderPreferences.readingKey(preferencePrefix)
        _singlePage = ReaderPreferences.singlePage(key)
        _axis = ReaderPreferences.scrollAxis(key)
    }

    var body: some View {
        NavigationStack {
            Form {
                DefaultPaperSection()
                Section("阅读与翻页") {
                    Picker(selection:$singlePage) {
                        Text("连续滚动").tag(false)
                        Text("分页阅读").tag(true)
                    } label: { Label("阅读方式",systemImage:"book") }
                    Picker(selection:$axis) {
                        Text("垂直滚动").tag(ReaderScrollAxis.vertical)
                        Text("水平滚动").tag(ReaderScrollAxis.horizontal)
                    } label: { Label("滚动方向",systemImage:axis == .vertical ? "arrow.up.and.down" : "arrow.left.and.right") }
                    Toggle(isOn:$nightPaper) { Label("只读时使用夜间纸色",systemImage:"moon") }
                        .accessibilityIdentifier("settings-night-paper")
                }
                Section {
                    Toggle(isOn:$leftHanded) { Label("左手书写",systemImage:"hand.raised") }
                        .accessibilityIdentifier("settings-left-handed")
                    Picker(selection:$partialEraser) {
                        Text("整笔橡皮").tag(false)
                        Text("局部橡皮").tag(true)
                    } label: { Label("橡皮类型",systemImage:"eraser") }
                    Toggle(isOn:$fingerWriting) { Label("单指书写",systemImage:"hand.draw") }
                        .accessibilityIdentifier("settings-finger-writing")
                } header: {
                    Text("书写")
                } footer: {
                    Text(fingerWriting ? String(localized:"单指书写，双指滚动") : String(localized:"Apple Pencil 书写，单指滚动"))
                }
                Section {
                    NavigationLink {
                        LibraryDataView()
                    } label: {
                        Label("备份与数据管理",systemImage:"externaldrive")
                    }
                    .accessibilityIdentifier("settings-library-data")
                } footer: {
                    VStack(spacing:3) {
                        Text(verbatim:"NoteGoose").font(.subheadline.weight(.semibold))
                        Text("Handwritten notes and document markup for iPad.")
                        Text("Your notes. Your way.").italic().padding(.top,3)
                    }
                    .frame(maxWidth:.infinity).padding(.top,12)
                    .multilineTextAlignment(.center)
                    .accessibilityElement(children:.combine)
                    .accessibilityIdentifier("settings-brand")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}

private struct LibraryDataView: View {
    @EnvironmentObject private var library: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var importingBackup = false
    @State private var report: String?
    @State private var backup: LibraryModel.ShareItem?

    private let backupType = UTType(exportedAs:"app.notegoose.library-backup",conformingTo:.data)

    var body: some View {
        Form {
            Section("独立备份") {
                Button {
                    Task { backup = await library.createLibraryBackup() }
                } label: {
                    Label("备份当前资料库",systemImage:"externaldrive.badge.plus")
                }.disabled(library.working || library.store == nil)
                Button {
                    importingBackup = true
                } label: {
                    Label("从备份恢复为独立资料库",systemImage:"arrow.counterclockwise")
                }.disabled(library.working)
                Text("备份包含当前资料库中打开过的笔记，包括外部笔记在本机保存的版本。恢复时会创建独立资料库。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let status = library.folderBackup {
                Section("自动备份") {
                    Text(status.folder)
                    if let last = status.lastFile {
                        Text("最近备份：\(last)")
                    }
                    Text("成功备份后只保留最近 7 份，旧备份会自动删除。手动放入备份文件夹的其他文件不受影响。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !library.restoredLibraries.isEmpty {
                Section("恢复库") {
                    Button("原资料库") { switchTo(nil) }
                        .disabled(library.selectedLibraryID == nil || library.working)
                    ForEach(library.restoredLibraries) { item in
                        Button(item.title) { switchTo(item.id) }
                            .disabled(library.selectedLibraryID == item.id || library.working)
                    }
                    Text("切换资料库只改变本机恢复根目录，不复制或移动系统文件浏览器中的文稿。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                Button {
                    Task {
                        await library.indexLocalFiles()
                        report = library.message ?? String(localized: "已从本机文稿重建索引")
                    }
                } label: {
                    Label("从本机文稿重建笔记索引",systemImage:"arrow.clockwise")
                }.disabled(library.working || library.store == nil)
            } footer: {
                Text("如果搜索遗漏了笔记，可以重建索引。文稿内容不会改变。")
            }
            if let progress = library.archiveProgress {
                Section("进行中") {
                    ProgressView(progress)
                    Button("取消") { progress.cancel() }
                }
            }
            if let report {
                Section("结果") { Text(report).font(.callout) }
            }
            if let message = library.message {
                Section("提示") { Text(message).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("备份与数据管理")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(library.working && library.archiveProgress == nil)
        .fileImporter(isPresented:$importingBackup,allowedContentTypes:[backupType]) { result in
            switch result {
            case .success(let url):
                Task {
                    report = nil
                    let restored = await library.add(url)
                    report = library.message ?? (restored ? String(localized: "备份已恢复为独立资料库") : String(localized:"已取消"))
                }
            case .failure(let error): report = error.localizedDescription
            }
        }
        .sheet(item:$backup) { item in
            Activity(urls:item.urls,temporaryDirectory:item.temporaryDirectory)
        }
    }

    private func switchTo(_ id:UUID?) {
        Task { await library.switchLibrary(id); dismiss() }
    }
}


final class NotesDocumentBrowser: UIDocumentBrowserViewController {
    // The window owns the browser; the browser retains this scene’s SwiftUI controller
    // while Files is on screen. Neither the model nor its router owns the window.
    var workspaceController:UIViewController?
    var onAppear: (() -> Void)?
    private(set) var canPresentWorkspace = false
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        canPresentWorkspace = false
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        canPresentWorkspace = true
        onAppear?()
    }
}

@MainActor
final class NotebookBrowserHost: NSObject, ObservableObject, @preconcurrency UIDocumentBrowserViewControllerDelegate, UIDocumentPickerDelegate {

    private var folder: URL?
    private weak var window:UIWindow?
    private weak var browser:NotesDocumentBrowser?
    private weak var library:LibraryModel?
    private var subscriptions = Set<AnyCancellable>()
    // Initial load reconciles Files. Reconcile on activation only when this
    // scene actually left the foreground or lost active status in the interim.
    private var refreshOnActivation = false
    private var pending = false
    private var changingPresentation = false
    private var inbox:Task<Void,Never>?
    deinit { inbox?.cancel() }
    private var templates = [URL:URL]()
    private var revealRequested = false
    private var importKind: ImportKind?
    private weak var progressSheet:UIAlertController?

    private enum ImportKind {
        case files(URL?)
        case folder(URL?)
        case destinationFiles
        case destinationFolder
    }

    func connect(to window:UIWindow,library:LibraryModel) {
        guard self.window !== window || self.library !== library else { return }
        self.window = window; self.library = library
        library.presentingScene = window.windowScene
        refreshOnActivation = false
        subscriptions.removeAll()
        func watch<P:Publisher>(_ values:P) where P.Failure == Never {
            values.sink { [weak self] _ in self?.scheduleRoute() }.store(in:&subscriptions)
        }
        if let scene = window.windowScene {
            let center = NotificationCenter.default
            center.publisher(for:UIScene.didActivateNotification,object:scene).sink { [weak self] _ in
                self?.activate()
            }.store(in:&subscriptions)
            center.publisher(for:UIScene.willDeactivateNotification,object:scene).sink { [weak self] _ in
                self?.refreshOnActivation = true
            }.store(in:&subscriptions)
            center.publisher(for:UIScene.didEnterBackgroundNotification,object:scene).sink { [weak self] _ in
                self?.refreshOnActivation = true
                self?.inbox?.cancel(); self?.inbox = nil
                self?.library?.suspendInbox()
            }.store(in:&subscriptions)
            center.publisher(for:UIScene.didDisconnectNotification,object:scene).sink { [weak self] _ in
                self?.inbox?.cancel(); self?.inbox = nil
                self?.library?.disconnectWindow()
            }.store(in:&subscriptions)
            if scene.activationState == .foregroundActive { activate() }
        }
        watch(library.$readyForBrowsing.removeDuplicates())
        watch(library.$filesDirectory.removeDuplicates())
        watch(library.$openingFile.removeDuplicates())
        watch(library.$active.map { $0?.id }.removeDuplicates())
        watch(library.$recovery.map { $0 != nil }.removeDuplicates())
        watch(library.$passwordRequest.map { $0 != nil }.removeDuplicates())
        watch(library.$message.map { $0 != nil }.removeDuplicates())
    }

    // The Files root and the presented reader share the same scene lifetime.
    // SwiftUI view disappearance must not stop foreground file delivery.
    private func activate() {
        guard let library else { return }
        let refresh = refreshOnActivation
        refreshOnActivation = false
        if library.readyForBrowsing {
            Task { await library.updateFolderBackup(.automatic) }
            if refresh { Task { await library.refreshFileLibrary() } }
        }
        if inbox == nil { inbox = Task { [weak library] in await library?.watchDocumentInbox() } }
    }

    private func scheduleRoute() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            pending = false; route()
        }
    }

    private func changePresentation(_ change:(@escaping () -> Void) -> Void) {
        changingPresentation = true
        change { [weak self] in
            self?.changingPresentation = false
            self?.scheduleRoute()
        }
    }

    private func route() {
        guard !changingPresentation, let library, let window, let root = window.rootViewController else { return }
        // Files is this scene's real root from its first connection. An incoming
        // file request does not yet mean there is a document ready to display.
        let files:NotesDocumentBrowser
        if let browser { files = browser }
        else {
            files = makeBrowser()
            files.workspaceController = root
            browser = files
            window.rootViewController = files
        }
        // Files owns the current location and Favorites. Only jump to the
        // local library on an explicit Home action or library switch.
        let switchedLibrary = folder != nil && folder != library.filesDirectory
        folder = library.filesDirectory
        if switchedLibrary { revealHome(in:files) }
        let needsWorkspace = library.active != nil || library.recovery != nil ||
            library.message != nil || library.passwordRequest != nil
        guard let workspace = files.workspaceController else { return }
        if needsWorkspace {
            guard files.presentedViewController !== workspace else { return }
            if files.presentedViewController != nil {
                changePresentation { files.dismiss(animated:false,completion:$0) }
            } else if files.canPresentWorkspace, files.viewIfLoaded?.window === window {
                workspace.modalPresentationStyle = .overFullScreen
                // Over-full-screen presentation otherwise leaves status bar ownership with Files.
                workspace.modalPresentationCapturesStatusBarAppearance = true
                workspace.view.accessibilityViewIsModal = true
                changePresentation { files.present(workspace,animated:false,completion:$0) }
            }
        } else if files.presentedViewController === workspace {
            changePresentation { files.dismiss(animated:false,completion:$0) }
        } else if library.readyForBrowsing, !library.openingFile, files.presentedViewController == nil {
            window.windowScene?.title = String(localized: "资料库")
            if let origin = library.pendingSearchReturn, files.canPresentWorkspace, files.viewIfLoaded?.window === window {
                library.pendingSearchReturn = nil
                present(AnyView(NotebookSearchView(resume:origin).environmentObject(library)))
            }
        }
    }

    private func makeBrowser() -> NotesDocumentBrowser {
        let browser = NotesDocumentBrowser(forOpening:[
            UTType(exportedAs:"app.notegoose.working-document",conformingTo:.package),
            UTType(exportedAs:"app.notegoose.document",conformingTo:.data),
            .pdf,.png,.jpeg,.zip,UTType(exportedAs:"app.notegoose.library-backup",conformingTo:.data)])
        browser.delegate = self
        browser.allowsDocumentCreation = true
        browser.allowsPickingMultipleItems = false
        browser.shouldShowFileExtensions = true
        browser.localizedCreateDocumentActionTitle = String(localized: "新建笔记")
        let home = UIBarButtonItem(image:UIImage(systemName:"house"),primaryAction:UIAction { [weak self,weak browser] _ in
            guard let self,let browser else { return }
            self.revealHome(in:browser)
        })
        home.accessibilityLabel = String(localized: "主页")
        home.accessibilityIdentifier = "library-home"
        let find = UIBarButtonItem(image:UIImage(systemName:"book.pages"),
            primaryAction:UIAction { [weak self] _ in guard let self,let library else {return}; present(AnyView(NotebookSearchView().environmentObject(library))) })
        find.accessibilityIdentifier = "library-search"
        find.accessibilityLabel = String(localized: "搜索笔记")
        find.accessibilityHint = String(localized: "搜索笔记正文与手写")
        let settings = UIBarButtonItem(image:UIImage(systemName:"gearshape"),primaryAction:UIAction { [weak self] _ in
            guard let self,let library else { return }
            let view = LibrarySettingsView(preferencePrefix:library.layoutPreferencePrefix)
                .environmentObject(library)
                .defaultAppStorage(ReaderPreferences.store)
            present(AnyView(view))
        })
        settings.accessibilityLabel = String(localized:"设置")
        settings.accessibilityIdentifier = "library-settings"
        // The document browser can forward a tap without presenting an
        // attached UIMenu. Give the toolbar item an explicit action.
        let importItem = UIBarButtonItem(image:UIImage(systemName:"square.and.arrow.down"),style:.plain,
                                         target:self,action:#selector(showImportOptions(_:)))
        importItem.accessibilityIdentifier = "library-import"
        importItem.accessibilityLabel = String(localized: "导入文件或文件夹")
        library?.$importProgress.sink { [weak self] progress in
            guard let sheet = self?.progressSheet else { return }
            if let progress { sheet.title = Self.progressTitle(progress) }
            else { sheet.dismiss(animated:true) }
        }.store(in:&subscriptions)
        library?.$importProgress.map { $0 != nil }.removeDuplicates().sink { [weak importItem] busy in
            importItem?.image = UIImage(systemName:busy ? "arrow.down.circle.dotted" : "square.and.arrow.down")
            importItem?.accessibilityValue = busy ? String(localized: "正在导入") : nil
        }.store(in:&subscriptions)
        let regular = [find, home, settings, importItem]
        browser.additionalTrailingNavigationBarButtonItems = regular
        let status = UIBarButtonItem(image: UIImage(systemName: "exclamationmark.triangle"), primaryAction: UIAction { [weak self] _ in
            guard let self, let library else { return }
            present(AnyView(SaveStatusPanel(library: library, document: nil)))
        })
        status.accessibilityIdentifier = "library-save-attention"
        status.accessibilityLabel = String(localized: "保存与同步")
        if let library {
            Publishers.CombineLatest4(library.$inkStorageFull, library.$inkHealth, library.$quarantinedInk,
                                      library.$blockedReasons)
                .map { full, health, count, reasons in full || health != .healthy || count > 0 || !reasons.isEmpty }
                .removeDuplicates()
                .sink { [weak browser] needed in
                    browser?.additionalTrailingNavigationBarButtonItems = needed ? [status] + regular : regular
                }.store(in: &subscriptions)
        }

        browser.onAppear = { [weak self] in self?.scheduleRoute() }
        return browser
    }

    private func revealHome(in browser:UIDocumentBrowserViewController) {
        guard !revealRequested, let folder else { return }
        revealRequested = true
        let marker = folder.appendingPathComponent(".NoteGooseBrowse",isDirectory:true)
        try? FileManager.default.createDirectory(at:marker,withIntermediateDirectories:true)
        guard FileManager.default.fileExists(atPath:marker.path) else {
            revealRequested = false
            return
        }
        browser.revealDocument(at:marker,importIfNeeded:false) { [weak self] _,error in
            guard let self else { return }
            self.revealRequested = false
            guard self.folder == folder else { self.scheduleRoute(); return }
            if let error { self.library?.message = error.localizedDescription }
        }
    }

    private func present(_ view:AnyView?) {
        guard let view,let browser else { return }
        let controller = UIHostingController(rootView:view.tint(.primary))
        controller.modalPresentationStyle = .formSheet
        controller.preferredContentSize = CGSize(width:720,height:640)
        browser.present(controller,animated:true)
    }

    private static func progressTitle(_ progress:DocumentImportProgress) -> String {
        String(localized:"正在导入（\(progress.completed) / \(progress.total)）")
    }

    @objc private func showImportOptions(_ sender:UIBarButtonItem) {
        guard let browser, browser.presentedViewController == nil, let library else { return }
        let sheet = UIAlertController(title:nil,message:nil,preferredStyle:.actionSheet)
        sheet.popoverPresentationController?.sourceItem = sender
        if let progress = library.importProgress {
            progressSheet = sheet
            sheet.title = Self.progressTitle(progress)
            sheet.addAction(UIAlertAction(title:String(localized:"取消当前导入"),style:.destructive) { [weak library] _ in
                library?.cancelDocumentImport()
            })
            sheet.addAction(UIAlertAction(title:String(localized:"关闭"),style:.cancel))
        } else {
            sheet.title = String(localized:"导入副本")
            func option(_ title:String,_ kind:ImportKind) {
                sheet.addAction(UIAlertAction(title:title,style:.default) { [weak self] _ in self?.presentImport(kind) })
            }
            option(String(localized:"导入文件…"),.files(nil))
            option(String(localized:"导入文件夹…"),.folder(nil))
            option(String(localized:"导入文件到文件夹…"),.destinationFiles)
            option(String(localized:"导入文件夹到…"),.destinationFolder)
            sheet.addAction(UIAlertAction(title:String(localized:"取消"),style:.cancel))
        }
        browser.present(sheet,animated:true)
    }

    private func presentImport(_ kind:ImportKind) {
        guard let browser else { return }
        guard library?.filesDirectory != nil else {
            library?.message = String(localized: "资料库尚未就绪")
            return
        }
        importKind = kind
        let types:[UTType]
        if case .files = kind {
            types = [.pdf,.png,.jpeg,.zip,
                     UTType(exportedAs:"app.notegoose.working-document",conformingTo:.package),
                     UTType(exportedAs:"app.notegoose.document",conformingTo:.data)]
        } else { types = [.folder] }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes:types,asCopy:false)
        if case .files = kind { picker.allowsMultipleSelection = true }
        picker.delegate = self
        browser.present(picker,animated:true)
    }

    func documentPicker(_ controller:UIDocumentPickerViewController,didPickDocumentsAt urls:[URL]) {
        let kind = importKind
        importKind = nil
        guard let first = urls.first else { return }
        switch kind {
        case .destinationFiles:
            DispatchQueue.main.async { [weak self] in self?.presentImport(.files(first)) }
        case .destinationFolder:
            DispatchQueue.main.async { [weak self] in self?.presentImport(.folder(first)) }
        case .files(let destination),.folder(let destination):
            library?.receiveImportedFiles(urls,destination:destination)
        case nil:
            return
        }
    }

    func documentPickerWasCancelled(_ controller:UIDocumentPickerViewController) {
        importKind = nil
    }

    func documentBrowser(_ controller:UIDocumentBrowserViewController,didPickDocumentsAt urls:[URL]) {
        library?.openFiles(urls)
    }

    func documentBrowser(_ controller:UIDocumentBrowserViewController,
                         didRequestDocumentCreationWithHandler handler:@escaping (URL?,UIDocumentBrowserViewController.ImportMode)->Void) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        do {
            let file = try NotebookStore.blankWorkingFile(in:directory,paper:ReaderPreferences.defaultPaper)
            templates[file] = directory
            handler(file,.move)
        } catch {
            try? FileManager.default.removeItem(at:directory)
            handler(nil,.none); library?.message = error.localizedDescription
        }
    }

    func documentBrowser(_ controller:UIDocumentBrowserViewController,didImportDocumentAt sourceURL:URL,toDestinationURL destinationURL:URL) {
        cleanTemplate(sourceURL); library?.openFiles([destinationURL])
    }

    func documentBrowser(_ controller:UIDocumentBrowserViewController,failedToImportDocumentAt documentURL:URL,error:Error?) {
        cleanTemplate(documentURL)
        if let error { library?.message = error.localizedDescription }
    }

    private func cleanTemplate(_ file:URL) {
        if let directory = templates.removeValue(forKey:file) { try? FileManager.default.removeItem(at:directory) }
    }
}
