// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import ExportEngine
import Foundation
import PDFEngine
import Persistence

extension LibraryModel {
    func exportNative() async {
        guard await readerViewport?.finishInlineText() != false else { return }
        guard let active, let store, !working else { return }
        working = true
        defer { working = false }
        readerViewport?.finishInput()
        if unsaved > 0 { await flush() }
        guard unsaved == 0 else { return }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
            let url = dir.appendingPathComponent(exportTitle(active) + NotebookFileKind.exchange.suffix)
            try await store.exportNative(active.id,to:url)
            share = ShareItem(url:url,temporaryDirectory:dir)
        } catch { message = error.localizedDescription }
    }

    private func exportTitle(_ note:Notebook) -> String {
        let title = catalog.entries.first { $0.id == note.id }?.title ?? note.title
        return NotebookBatchExport.filenameStem(title)
    }

    enum OutputFormat {
        case ink, pdf, png
        var filename: String {
            switch self { case .ink: return "Handwriting.json"; case .pdf: return "Notes.pdf"; case .png: return "Page.png" }
        }
    }
    func export(_ format: OutputFormat, pages: [UUID]? = nil,editableAnnotations:Bool = false) async {
        guard await readerViewport?.finishInlineText() != false else { return }
        guard let active, let store, !working else { return }
        working = true; defer { working = false }
        readerViewport?.finishInput()
        if unsaved > 0 { await flush() }
        guard unsaved == 0 else { return }
        do {
            let selected = readerViewport?.position?.pageID ?? active.pages[index].id
            let snapshot = try await store.snapshot(active.id,pages:format == .pdf ? pages : (format == .png ? pages ?? [selected] : [selected]))
            if format != .ink {
                guard try await checkOriginals(active) else { return }
            }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(format == .pdf ? exportTitle(active)+".pdf" : format.filename)
            let source = active.sourceHash.map(store.asset)
            var handedOff = false
            defer { if !handedOff { try? FileManager.default.removeItem(at:folder) } }
            let files = try await Task.detached { () throws -> [URL] in
                if format == .ink {
                    guard let page = snapshot.pages.first(where: { $0.page.id == selected }) else {
                        throw NoteError.invalid(String(localized: "导出选页已不存在"))
                    }
                    let recording = InkRecording(page: page.page, strokes: page.strokes)
                    try JSONEncoder().encode(recording).write(to: url, options: .atomic)
                } else {
                    var assets = [String:URL]()
                    for hash in Set(snapshot.document.pages.compactMap(snapshot.document.hash(for:))) {
                        assets[hash] = store.asset(hash)
                    }
                    let imageURLs = store.imageURLs(snapshot.pages.flatMap(\.images))
                    if format == .png {
                        if pages != nil {
                            return try PagePNG.writeSelection(snapshot,original:source,in:folder,numbering:active.pages.map(\.id),assets:assets,imageURLs:imageURLs)
                        }
                        try PagePNG.write(snapshot,original:source,to:url,assets:assets,imageURLs:imageURLs)
                    } else {
                        try VectorPDF.write(snapshot,original:source,to:url,assets:assets,imageURLs:imageURLs,editable:editableAnnotations ? .objects : .none)
                        if let pages,try PDFSource.open(url).numberOfPages != pages.count {
                            throw NoteError.invalid(String(localized: "生成的 PDF 页数与所选范围不符，已停止分享"))
                        }
                    }
                }
                return [url]
            }.value
            guard let first = files.first else { throw NoteError.invalid(String(localized: "请选择导出页面")) }
            share = ShareItem(url:first,additionalURLs:Array(files.dropFirst()),temporaryDirectory:folder)
            handedOff = true
        } catch { message = error.localizedDescription }
    }
}

extension LibraryModel {
    /// Recovery must work even when normal flush and snapshot operations
    /// cannot finish. Recheck copying rights before creating a share file.
    func exportRecovery(_ document: UUID) async throws -> (ShareItem, Bool) {
        guard let queue = inkSession?.queue, let store else {
            throw NoteError.invalid(String(localized: "资料库尚未打开"))
        }
        let recovery = await queue.recoveryInk(for: document)
        guard !recovery.items.isEmpty else { throw NoteError.invalid(String(localized: "没有可导出的笔迹")) }
        let title: String
        if let active, active.id == document {
            guard permissions.copy else { throw NoteError.invalid(String(localized: "原件权限禁止复制或重新组合页面")) }
            title = active.title
        } else {
            guard try await store.catalogEntry(forOpenedFile: document)?.trashed == false else {
                throw NoteError.invalid(String(localized: "笔记本当前不可用"))
            }
            let book = try await store.notebook(document)
            guard try await readSourcePermissions(book, store: store).copy else {
                throw NoteError.invalid(String(localized: "原件权限禁止复制或重新组合页面"))
            }
            title = book.title
        }
        guard self.store === store, inkSession?.queue === queue else { throw CancellationError() }
        let label = String(localized: "恢复笔迹")
        return try await Task.detached(priority: .userInitiated) {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            do {
                let name = title + " · " + label
                let url = dir.appendingPathComponent(NotebookBatchExport.filenameStem(name) + NotebookFileKind.exchange.suffix)
                let report = try InkRecoveryExport.write(recovery.items, document: document, title: name, to: url)
                return (ShareItem(url: url, temporaryDirectory: dir), recovery.isPartial || report.skipped > 0)
            } catch {
                try? FileManager.default.removeItem(at: dir)
                throw error
            }
        }.value
    }
}
