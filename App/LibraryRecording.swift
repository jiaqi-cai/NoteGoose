// SPDX-License-Identifier: MPL-2.0
import AudioEngine
import AVFoundation
import DocumentCore
import Persistence
import UIKit

extension LibraryModel {
    func beginRecording(in document:UUID,on page:UUID) async throws {
        guard permissions.editable, active?.id == document, let store else { throw NoteError.invalid(String(localized: "笔记本不可编辑")) }
        guard !AudioCapture.microphoneInUse else { throw NoteError.invalid(String(localized: "已有窗口正在录音")) }
        guard await AVAudioApplication.requestRecordPermission() else { throw NoteError.invalid(String(localized: "麦克风权限已关闭，可在系统设置中允许本应用使用麦克风")) }
        guard active?.id == document, UIApplication.shared.applicationState == .active else { throw NoteError.invalid(String(localized: "请回到这本笔记后开始录音")) }
        let draft = try await store.startRecordingDraft(document:document,page:page)
        do {
            guard active?.id == document, UIApplication.shared.applicationState == .active else { throw CancellationError() }
            audioPlayback.stop()
            try audioCapture.start(draft,file:store.recordingURL(draft.id))
        } catch {
            try await store.discardDraft(draft)
            throw error
        }
    }

    func saveRecording(_ draft:RecordingDraft,on page:UUID) async throws {
        guard let store,active?.id == draft.document else { throw NoteError.invalid(String(localized: "请打开录音所在的笔记")) }
        if audioCapture.draft?.id == draft.id { readerViewport?.finishInput(); audioCapture.finish() }
        guard !AudioCapture.inUse(draft.id) else { throw NoteError.invalid(String(localized: "该录音正在另一个窗口采集中")) }
        let file = store.recordingURL(draft.id)
        let prepared = try await Task.detached { try PreparedAudio(recovering:draft,from:file) }.value
        guard active?.id == draft.document, await editPages(.attachAudio(page:page,clip:prepared.clip),audio:prepared) else {
            throw NoteError.invalid(message ?? String(localized: "录音仍在草稿中，可稍后保存"))
        }
        try await store.removeDraftFile(draft.id)
    }
}
