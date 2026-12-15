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

struct ObjectLinkPanel: View {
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

struct PageObjectTarget: Identifiable {
    let page: UUID
    let refs: [LayerRef]
    var id: UUID { page }
}

struct ElementShelf: View {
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

struct ElementThumbnail: View {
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
