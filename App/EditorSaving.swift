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
import InkSaving

struct ReaderSceneCallbacks: ViewModifier {
    let viewport: ViewportHandle
    @ObservedObject var library: LibraryModel

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if library.inkStorageFull { StorageWarning().padding() }
            }
            // The reader is presented over the Files root. Its SwiftUI host
            // may retain the same scenePhase while the actual window backgrounds.
            .onReceive(NotificationCenter.default.publisher(for:UIScene.didEnterBackgroundNotification)) { notification in
                guard let scene = notification.object as? UIWindowScene, scene === viewport.view?.viewIfLoaded?.window?.windowScene else { return }
                viewport.view?.background()
                // A lecture recording is allowed to continue when this window
                // leaves the foreground. Closing the notebook still calls
                // AudioCapture.finish() through finishCurrentInput().
                library.audioPlayback.pause()
                library.saveOnBackground()
            }
            .onReceive(NotificationCenter.default.publisher(for:UIScene.didActivateNotification)) { notification in
                guard let scene = notification.object as? UIWindowScene, scene === viewport.view?.viewIfLoaded?.window?.windowScene else { return }
                viewport.view?.foreground()
                library.reconcileForeground()
            }
    }
}

private struct StorageWarning: View {
    var body: some View {
        VStack(spacing: 3) {
            Label("存储空间不足，清理后会自动保存", systemImage: "exclamationmark.triangle")
                .font(.callout.weight(.semibold))
            Text("清理前请不要关闭 App").font(.caption)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
        .allowsHitTesting(false)
    }
}

extension SaveStatus {
    func label(saved count: Int) -> String {
        switch self {
        case .storageFull: String(localized: "存储空间不足，清理后会自动保存")
        case .memoryOnly: String(localized: "部分笔迹仅在内存中，请保持 App 打开")
        case .syncBlocked: String(localized: "此笔记的同步已暂停")
        case .journaled: String(localized: "本机日志待处理，正在重试")
        case .quarantined(let n): n == 1 ? String(localized: "资料库有 1 笔待恢复") : String(localized: "资料库有 \(n) 笔待恢复")
        case .unsaved(let n): String(localized: "正在保存 \(n) 笔")
        case .pendingSync: String(localized: "已保存到本机，正在同步")
        case .saved: String(localized: "已保存 \(count) 笔")
        }
    }
}

/// No presentation on a timer or an error. Keep the detail host mounted
/// during retry so a successful retry won't close an open share sheet.
struct SaveStatusButton: View {
    @ObservedObject var library: LibraryModel
    let document: UUID
    @State private var showing = false

    var body: some View {
        let status = library.saveStatus(for: document)
        ZStack {
            if status.needsAttention {
                Button { showing = true } label: {
                    Label(status == .storageFull ? String(localized: "保存与同步") : status.label(saved: 0),
                          systemImage: status == .syncBlocked ? "icloud.slash" : "exclamationmark.triangle")
                        .font(.footnote.weight(.medium)).multilineTextAlignment(.center)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.regularMaterial, in: Capsule())
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain).accessibilityIdentifier("save-attention")
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .sheet(isPresented: $showing) { SaveStatusPanel(library: library, document: document) }
    }
}
