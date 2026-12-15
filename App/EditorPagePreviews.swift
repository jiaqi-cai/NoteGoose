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
