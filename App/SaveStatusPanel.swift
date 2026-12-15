// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import InkSaving
import OSLog
import PDFEngine
import SwiftUI

struct SaveStatusPanel: View {
    private static let log = Logger(subsystem: "io.github.jiaqi-cai.NoteGoose", category: "Recovery")
    @ObservedObject var library: LibraryModel
    let document: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var share: LibraryModel.ShareItem?
    @State private var history = false
    @State private var challenge: PDFPasswordRequest?
    @State private var requestedBook: UUID?
    @State private var available = Set<UUID>()
    @State private var busy = false
    @State private var notice: String?

    private struct Book: Identifiable {
        let id: UUID
        let title: String
    }

    @State private var titles = [UUID: String]()

    private func books(_ ids: Set<UUID>) -> [Book] {
        // The Files browser catalog may omit a linked notebook, even one
        // that is currently being edited. Do not hide it from recovery.
        let index = Dictionary(library.catalog.entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return ids.compactMap { id -> Book? in
            guard index[id]?.trashed != true else { return nil }
            let active = library.active.flatMap { $0.id == id ? $0.title : nil }
            return Book(id: id, title: active ?? index[id]?.title ?? titles[id] ?? String(localized: "未命名笔记"))
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private var blocked: [Book] {
        books(Set(library.blockedReasons.keys.filter { document == nil || document == $0 }))
    }

    private var recoveryBooks: [Book] { books(available) }

    private struct RecoveryState: Equatable {
        let quarantine: Int
        let full: Bool
        let health: InkSaveQueue.Health
        let blocked: Set<UUID>
    }

    var body: some View {
        NavigationStack {
            List {
                if let notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
                if library.inkStorageFull || library.inkHealth != .healthy || library.quarantinedInk > 0 {
                    recoverySection
                }
                if library.inkCapturePaused {
                    Text("书写已暂停，保存后自动恢复")
                }
                ForEach(blocked) { entry in
                    Section(entry.title) {
                        Label("可在本机继续书写，同步已暂停", systemImage: "icloud.slash")
                        if let reason = library.blockedReasons[entry.id] {
                            Text(Bundle.main.localizedString(forKey: reason,
                                value: String(localized: "暂时无法安全合并这份笔记。"), table: nil))
                                .font(.callout)
                        }
                        if let copy = library.conflictCopies[entry.id],
                           library.catalog.entries.contains(where: { $0.id == copy && !$0.trashed }) {
                            Button("打开冲突副本", systemImage: "doc.on.doc") {
                                dismiss()
                                Task { await library.openEntry(copy) }
                            }
                            .disabled(library.working)
                        }
                        Button("重试同步", systemImage: "arrow.clockwise") {
                            notice = nil
                            Task { await library.retryWorkingFile(entry.id) }
                        }
                        .disabled(library.pendingFiles.contains(entry.id))
                    }
                }
                if !library.saveStatus(for: document).needsAttention {
                    Label("当前没有需要处理的保存问题", systemImage: "checkmark.circle")
                }
                Section {
                    Button("备份当前资料库", systemImage: "externaldrive.badge.plus") {
                        perform {
                            share = await library.createLibraryBackup(fromReader: document != nil)
                            if share == nil { notice = library.message ?? String(localized: "当前笔迹尚未保存") }
                        }
                    }
                    .disabled(library.unsaved > 0 || library.working)
                    if let document, document == library.active?.id, library.permissions.copy {
                        Button("版本历史", systemImage: "clock.arrow.circlepath") { history = true }
                    }
                } footer: {
                    Text("备份只包含已经写入资料库的内容。")
                }
            }
            .disabled(busy)
            .overlay { if busy { ProgressView() } }
            .navigationTitle("保存与同步")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() }.disabled(busy) }
            }
            .interactiveDismissDisabled(busy)
            .task(id: RecoveryState(quarantine: library.quarantinedInk, full: library.inkStorageFull,
                                     health: library.inkHealth, blocked: Set(library.blockedReasons.keys))) {
                await loadRecoveryBooks()
            }
            .sheet(item: $share) { item in Activity(urls: item.urls, temporaryDirectory: item.temporaryDirectory) }
            .sheet(item: $challenge, onDismiss: resumeExport) { request in
                PDFPasswordPanel(request: request, session: library.passwordSession) { accepted in
                    if !accepted { requestedBook = nil }
                    challenge = nil
                }
                .interactiveDismissDisabled()
            }
            .sheet(isPresented: $history) {
                if let document, let note = library.active, note.id == document {
                    NotebookVersionHistory(library: library, document: document, title: note.title) { id in
                        history = false
                        dismiss()
                        Task { await library.openEntry(id) }
                    }
                }
            }
        }
    }

    @ViewBuilder private var recoverySection: some View {
        Section("恢复笔迹") {
            if library.inkStorageFull {
                Text("存储空间不足，清理后会自动保存")
                Text("清理前请不要关闭 App")
            } else if library.inkHealth == .degraded(.memoryOnly) {
                Text("部分笔迹仅在内存中，请保持 App 打开")
            } else if library.inkHealth == .degraded(.journaled) {
                Text("本机日志待处理，正在重试")
            }
            if library.quarantinedInk > 0 {
                Text(SaveStatus.quarantined(library.quarantinedInk).label(saved: 0))
                Text("隔离区保留了异常记录。只能导出其中仍可读取的笔迹。")
            }
            ForEach(recoveryBooks) { entry in
                Button {
                    export(entry.id)
                } label: {
                    Label(String(localized: "导出《\(entry.title)》的待恢复笔迹"), systemImage: "square.and.arrow.up")
                }
                .disabled(entry.id == library.active?.id && !library.permissions.copy)
            }
            Text("恢复文件只包含笔迹和空白页面，不含原始 PDF、图片和录音。导出不会更改原笔记或清除日志。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("重试写入", systemImage: "arrow.clockwise") {
                perform {
                    await library.inkSession?.queue.replay()
                    await loadRecoveryBooks()
                }
            }
        }
    }

    private func resumeExport() {
        guard let id = requestedBook else { return }
        requestedBook = nil
        export(id)
    }

    private func export(_ id: UUID) {
        perform {
            do {
                let (item, partial) = try await library.exportRecovery(id)
                if partial { notice = String(localized: "仅能导出部分笔迹，请保留原资料库。") }
                share = item
            } catch let request as PDFPasswordRequest {
                requestedBook = id
                challenge = request
            }
        }
    }

    private func loadRecoveryBooks() async {
        guard let queue = library.inkSession?.queue else { return }
        let counts = await queue.recoveryDocuments()
        guard !Task.isCancelled, library.inkSession?.queue === queue else { return }
        available = Set(counts.keys)
        guard let store = library.store else { return }
        let missing = available.union(library.blockedReasons.keys).subtracting(library.catalog.entries.map(\.id))
        for id in missing {
            guard !Task.isCancelled, library.store === store else { return }
            do {
                guard let entry = try await store.catalogEntry(forOpenedFile: id), library.store === store else { continue }
                if entry.trashed { available.remove(id) }
                else { titles[id] = entry.title }
            } catch {
                // Fall back to the generic label. Export checks permissions again.
                Self.log.error("Cannot read recovery title, code=\((error as NSError).code)")
            }
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        notice = nil
        Task { @MainActor in
            defer { busy = false }
            do { try await action() }
            catch is CancellationError {}
            catch { notice = error.localizedDescription }
        }
    }
}
