// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import Foundation
import PDFEngine
import Persistence

extension LibraryModel {
    func legacyHighlightGlyphs(_ stroke:Stroke,on page:NotePage,in note:Notebook,text:String) async throws -> [HighlightGlyph]? {
        let boxes = ([stroke.outline] + (stroke.additionalContours ?? [])).compactMap { ring -> PageBox? in
            guard ring.count == 4 else { return nil }
            return PageBox(x:ring[0].x,y:ring[0].y,width:ring[2].x-ring[0].x,height:ring[2].y-ring[0].y)
        }
        guard let hash = note.hash(for:page), let index = page.sourceIndex else { return nil }
        return try await passageReader?.highlightGlyphs(hash:hash,index:index,mapping:page.mapping,text:text,boxes:boxes)
    }

    func erase(on id:UUID,trail:[Point],wholeIDs:[UUID]?,radius:Double) async -> Bool {
        let previous = queuedErase?.write, token = UUID(), document = active?.id
        let write = Task { @MainActor in
            _ = await previous?.value
            guard active?.id == document else { return false }
            return await commitErase(on:id,trail:trail,wholeIDs:wholeIDs,radius:radius)
        }
        queuedErase = (token, write)
        let result = await write.value
        if queuedErase?.token == token { queuedErase = nil }
        return result
    }

    private func commitErase(on id:UUID,trail:[Point],wholeIDs:[UUID]?,radius:Double) async -> Bool {
        guard let note = active, let page = note.pages.first(where:{ $0.id == id }), let store, !trail.isEmpty else { return false }
        do {
            let strokes = try await store.strokes(on:id)
            var wholeIDs = wholeIDs
            if let ids = wholeIDs, !Set(ids).isSubset(of:Set(strokes.map(\.id))) {
                // A previous queued cut may already have replaced the preview's parent with fragments.
                let represented = Set(ids)
                wholeIDs = strokes.compactMap { stroke in
                    if represented.contains(stroke.id) { return stroke.id }
                    guard stroke.fragmentOf != nil else { return nil }
                    let target = StrokeHitTarget(stroke)
                    var previous = trail[0]
                    return trail.contains { point in
                        defer { previous = point }
                        return target.hits(from:previous,to:point,radius:radius)
                    } ? stroke.id : nil
                }
                if wholeIDs?.isEmpty == true { return true }
            }
            let selected = wholeIDs.map(Set.init)
            let marks = strokes.filter { $0.highlightedText != nil && selected?.contains($0.id) != false }
            var legacy = [UUID:[HighlightGlyph]]()
            for stroke in marks where stroke.highlightGlyphs == nil {
                let target = StrokeHitTarget(stroke)
                var previous = trail[0]
                guard trail.contains(where:{ point in
                    defer { previous = point }
                    return target.hits(from:previous,to:point,radius:0)
                }), let text = stroke.highlightedText else { continue }
                guard let glyphs = try await legacyHighlightGlyphs(stroke,on:page,in:note,text:text)
                else { throw NoteError.invalid(String(localized: "无法从原 PDF 核对这处旧高亮的字框，高亮已保留")) }
                legacy[stroke.id] = glyphs
            }
            guard active?.id == note.id, active?.pages.contains(page) == true else { return false }
            if marks.isEmpty, let ids = wholeIDs { return await editPages(.eraseStrokes(page:id,ids:ids)) }
            return await editPages(.partialErase(page:id,trail:trail,wholeIDs:wholeIDs,legacyGlyphs:legacy.isEmpty ? nil : legacy,radius:radius))
        } catch { message = error.localizedDescription; return false }
    }
}
