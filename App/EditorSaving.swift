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
