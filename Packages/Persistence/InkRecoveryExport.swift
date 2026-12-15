// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import Foundation
import NativeDocumentIO
import NativeDocumentReader

/// A standalone, editable notebook containing only ink from one source.
/// Does not require the original library to accept writes or publish files.
public enum InkRecoveryExport {
    public struct Result: Sendable {
        public let written: Int
        public let skipped: Int
    }

    public static func write(_ items: [PendingInk], document: UUID, title: String, to url: URL) throws -> Result {
        var pages = [NotePage]()
        var groups = [[Stroke]]()
        var lastPage = [UUID: Int]()
        var seen = [UUID: [PendingInk]]()
        var families = [UUID: UUID]()
        var written = 0
        var skipped = 0
        for item in items where item.document == document {
            try Task.checkCancellation()
            guard seen[item.stroke.id]?.contains(item) != true else { continue }
            let captured = item.page
            let page = NotePage(mapping: captured.mapping, sourceIndex: nil,
                                originalMapping: captured.originalMapping, retainedCrop: captured.retainedCrop)
            // Independent copies may enter the same library before or after
            // the original save retries. They must never claim its IDs.
            let source = item.stroke
            let parent = source.fragmentOf.map { key -> UUID in
                if let mapped = families[key] { return mapped }
                let id = UUID()
                families[key] = id
                return id
            }
            let stroke = Stroke(raw: source.raw, center: source.center, outline: source.outline,
                                brush: source.brush, fragmentOf: parent, additionalContours: source.additionalContours)
                .withPlacement(of: source).recolored(source.inkColor ?? .graphite)
            do {
                let book = Notebook(title: title, sourceHash: nil, pages: [page])
                var validator = try DocumentValidation(book, images: [:])
                try validator.validate(.ink(stroke), on: page)
            } catch {
                // A rejected row can be malformed. Leave it in quarantine,
                // while making the other readable strokes available.
                skipped += 1
                continue
            }
            seen[source.id, default: []].append(item)
            written += 1
            let index: Int
            if let prior = lastPage[captured.id], pages[prior].mapping == page.mapping,
               pages[prior].physicalMapping == page.physicalMapping,
               pages[prior].retainedCrop == page.retainedCrop {
                index = prior
            } else {
                index = pages.count
                pages.append(page)
                groups.append([])
                lastPage[captured.id] = index
            }
            groups[index].append(stroke)
        }
        guard !pages.isEmpty else { throw NoteError.invalid(String(localized: "没有可导出的笔迹")) }
        let notebook = Notebook(title: title, sourceHash: nil, pages: pages)
        let records = zip(pages, groups).map { CommittedPage(page: $0, strokes: $1) }
        let snapshot = DocumentSnapshot(document: notebook, revision: 0, pages: records, audio: [], cues: [])
        var validation = try DocumentValidation(notebook, images: [:])
        for row in records { try validation.validate(row) }
        try NativePackage.write(snapshot, pdf: { _ in url }, image: { _ in url }, to: url)
        return Result(written: written, skipped: skipped)
    }
}
