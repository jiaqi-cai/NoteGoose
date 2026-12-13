import DocumentCore
import Persistence
import PDFEngine
import SwiftUI

struct NotebookVersionHistory:View {
    @ObservedObject var library:LibraryModel
    let document:UUID
    let title:String
    let open:(UUID)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var versions = [NotebookVersion]()
    @State private var name = ""
    @State private var naming = false
    @State private var deletion:NotebookVersion?
    @State private var comparing:NotebookVersion?
    @State private var loading = true
    @State private var failure:String?

    private func refresh() async {
        defer { loading = false }
        do {
            guard let store = library.store else { throw NoteError.invalid(String(localized: "资料库尚未打开")) }
            versions = try await store.versions(of:document)
        } catch { failure = error.localizedDescription }
    }

    var body:some View {
        NavigationStack {
            List {
                if let failure { Text(failure).foregroundStyle(.red) }
                Section {
                    ForEach(versions) { version in
                        HStack(spacing:14) {
                            Button { comparing = version } label: {
                                HStack(spacing:12) {
                                    Image(systemName:"rectangle.split.2x1").foregroundStyle(.secondary)
                                    VStack(alignment:.leading,spacing:4) {
                                        Text(version.label).font(.headline)
                                        Text("\(version.created.formatted(date:.abbreviated,time:.shortened)) · 共 \(version.pageCount) 页").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }.frame(minHeight:44).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel(String(localized: "对照版本 ")+version.label)
                            Button("恢复副本") {
                                Task {
                                    do { let id = try await library.recoverVersion(version,document:document); open(id) }
                                    catch { failure = error.localizedDescription }
                                }
                            }.notebookAction().accessibilityLabel(String(localized: "恢复副本 ")+version.label)
                        }.swipeActions {
                            Button("删除版本",systemImage:"trash",role:.destructive) { deletion = version }
                        }
                    }
                } header: {
                    Text(title)
                } footer: {
                    Text("恢复的副本会保存在本机资料库，原文件保持不变。")
                }
                if versions.isEmpty && !loading {
                    ContentUnavailableView("还没有保存的版本",systemImage:"clock.arrow.circlepath",description:Text("在一轮修改前保存当前版本，之后可以找回当时的页面和笔迹。"))
                }
            }
            .overlay { if loading || library.working { ProgressView() } }
            .navigationTitle("版本历史").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) { Button("保存当前版本") { name = ""; naming = true } }
            }
            .disabled(library.working)
            .interactiveDismissDisabled(library.working)
            .alert("保存当前版本",isPresented:$naming) {
                TextField("版本名称",text:$name)
                Button("取消",role:.cancel) {}
                Button("保存") {
                    Task {
                        do { try await library.saveVersion(document:document,name:name); failure = nil; await refresh() }
                        catch { failure = error.localizedDescription }
                    }
                }.disabled(name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
            .alert("删除此历史版本？",isPresented:Binding(get:{ deletion != nil },set:{ if !$0 { deletion = nil } }),presenting:deletion) { selected in
                Button("取消",role:.cancel) {}
                Button("删除版本",role:.destructive) {
                    Task {
                        do {
                            guard let store = library.store else { throw NoteError.invalid(String(localized: "资料库尚未打开")) }
                            try await store.deleteVersion(selected.id,of:document); failure = nil; await refresh()
                        } catch { failure = error.localizedDescription }
                    }
                }
            }
            .sheet(item:$comparing) { version in
                if let store = library.store {
                    VersionComparisonView(versionID:version.id,label:version.label,document:document,store:store)
                }
            }
            .task { await refresh() }
        }
    }
}

struct VersionComparisonView:View {
    let versionID:UUID
    let label:String
    let document:UUID
    let store:NotebookStore
    @Environment(\.dismiss) private var dismiss
    @State private var comparison:VersionComparison?
    @State private var selected = 0
    @State private var showChanges = true
    @State private var error:String?
    @State private var renderer = ThumbnailRenderer()

    var body:some View {
        NavigationStack {
            VStack(spacing:16) {
                if let comparison {
                    if comparison.metadataChanged { Text("笔记信息或录音有变化").font(.subheadline) }
                    if comparison.changes.isEmpty {
                        ContentUnavailableView("页面内容与顺序一致",systemImage:"checkmark.rectangle.stack")
                    } else {
                        let change = comparison.changes[selected]
                        HStack(alignment:.top,spacing:12) {
                            sheet(comparison.saved,index:change.before,title:label,marks:change.objects,previous:true)
                            sheet(comparison.current,index:change.after,title:String(localized: "当前笔记"),marks:change.objects,previous:false)
                        }.id(change.id)
                        if !change.objects.isEmpty {
                            Toggle("标出对象变化（\(change.objects.count)）",isOn:$showChanges)
                                .fixedSize(horizontal:false,vertical:true).frame(maxWidth:300)
                        }
                        let label = change.before == nil ? String(localized: "新增页") : change.after == nil ? String(localized: "移除页") :
                            change.moved ? (change.edited ? String(localized: "换序并编辑") : String(localized: "页面换序")) : String(localized: "页面已编辑")
                        HStack {
                            Button { selected -= 1 } label: { Image(systemName:"chevron.left").frame(width:44,height:44) }
                                .accessibilityLabel("上一处变化").disabled(selected == 0)
                            Text(label+" · "+String(selected+1)+" / "+String(comparison.changes.count)).monospacedDigit()
                            Button { selected += 1 } label: { Image(systemName:"chevron.right").frame(width:44,height:44) }
                                .accessibilityLabel("下一处变化").disabled(selected == comparison.changes.count-1)
                        }
                    }
                } else if let error { Text(error).foregroundStyle(.red) }
                else { ProgressView(String(localized: "读取版本")) }
            }.padding().navigationTitle("版本对照").navigationBarTitleDisplayMode(.inline)
             .toolbar { Button("完成对照") { dismiss() } }
             .task {
                 do { let value = try await store.compareVersion(versionID,of:document); try Task.checkCancellation(); comparison = value }
                 catch { if !Task.isCancelled { self.error = error.localizedDescription } }
             }
        }
    }

    private func sheet(_ snapshot:DocumentSnapshot,index:Int?,title:String,marks:[VersionComparison.ObjectChange],previous:Bool) -> some View {
        VStack(spacing:8) {
            Text(title).font(.headline)
            if let index {
                let row = snapshot.pages[index]
                VersionSheetPreview(row:row,url:snapshot.document.hash(for:row.page).map(store.asset),store:store,renderer:renderer,marks:showChanges ? marks : [],previous:previous)
                Text("第 \(index+1) 页 · \(row.strokes.count) 笔").font(.caption)
            } else {
                ContentUnavailableView("此版本无此页",systemImage:"rectangle.dashed")
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}

private struct VersionSheetPreview:View {
    let row:CommittedPage
    let url:URL?
    let store:NotebookStore
    let renderer:ThumbnailRenderer
    let marks:[VersionComparison.ObjectChange]
    let previous:Bool
    @State private var image:CGImage?
    @State private var error:String?

    var body:some View {
        Group {
            if let image {
                Image(decorative:image,scale:1).resizable().aspectRatio(contentMode:.fit)
                    .overlay {
                        Canvas { context,size in
                            let sx = size.width/row.page.mapping.width, sy = size.height/row.page.mapping.height
                            for mark in marks {
                                guard let bounds = previous ? mark.before : mark.after else { continue }
                                let rect = CGRect(x:bounds.x*sx,y:bounds.y*sy,width:bounds.width*sx,height:bounds.height*sy).insetBy(dx:-2,dy:-2)
                                let path = Path(roundedRect:rect,cornerRadius:3)
                                context.stroke(path,with:.color(.white.opacity(0.9)),lineWidth:3.5)
                                let removed = mark.after == nil
                                let color:Color = removed ? .red : (mark.before == nil ? .green : .blue)
                                context.stroke(path,with:.color(color),style:StrokeStyle(lineWidth:2,dash:removed ? [3,2] : []))
                            }
                        }.clipped().allowsHitTesting(false).accessibilityHidden(true)
                    }
            }
            else if let error { Text(error).font(.caption) }
            else { ProgressView() }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
         .task {
             do {
                 let rendered = try await renderer.image(page:row.page,url:url,strokes:row.strokes,textBoxes:row.textBoxes,
                     images:row.images,imageURLs:store.imageURLs(row.images),shapes:row.shapes,layerOrder:row.layerOrder,longestSide:512)
                 try Task.checkCancellation(); image = rendered
             } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
         }
    }
}
