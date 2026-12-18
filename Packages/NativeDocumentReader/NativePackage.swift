import DocumentCore
import Foundation

/// A length-delimited, uncompressed document stream. External bytes never determine a filesystem path.
package enum NativePackage {
    package enum Kind: String, Codable { case page, pdf, image, audio }
    package struct Entry: Codable, Equatable {
        package let kind: Kind
        package let key, sha256: String
        package let size: Int

        package init(kind: Kind, key: String, sha256: String, size: Int) {
            self.kind = kind
            self.key = key
            self.sha256 = sha256
            self.size = size
        }
    }
    /// A per-page merge clock stored beside the page objects. It is not a page
    /// or media entry, so readers that only need the visible document ignore it.
    package struct ClockEntry: Codable, Equatable {
        package let sha256: String
        package let size: Int

        package init(sha256: String, size: Int) {
            self.sha256 = sha256
            self.size = size
        }
    }
    package struct Manifest: Codable {
        package var version: Int
        package let document: Notebook
        package var revision: Int
        package var entries: [Entry]
        package var audio: [DocumentAudio]? = nil
        package var tags: [String]? = nil
        package var cues: [AudioCue]? = nil
        package var fileWriter: UUID? = nil
        package var readingPosition: ReadingPosition? = nil
        // Only working packages carry optional merge clocks. `pageInkClocks`
        // points at immutable objects; `inkClock` is the v0.2 single-blob form.
        package var pageInkClocks: [String: ClockEntry]? = nil
        package var inkClock: Data? = nil
        // v16 page-structure archive. It is an immutable object beside the page
        // and media records. Older readers reject v16 rather than silently
        // dropping the archive.
        package var pageStructure: ClockEntry? = nil

        // Opaque top-level metadata is preserved on updates to this working
        // package only. It is never interpreted as an entry, URL or file path.
        package var extraFields: Data?
        enum CodingKeys: String, CodingKey {
            case version, document, revision, entries, audio, tags, cues, fileWriter, readingPosition
            case pageInkClocks, inkClock, pageStructure
        }

        package func supportsColors(of page:CommittedPage) -> Bool {
            version >= NativePackage.customColorVersion || !NativePackage.hasCustomColors(page)
        }

        package init(version: Int, document: Notebook, revision: Int, entries: [Entry],
                     audio: [DocumentAudio]?, tags: [String]?, cues: [AudioCue]?) {
            self.version = version
            self.document = document
            self.revision = revision
            self.entries = entries
            self.audio = audio
            self.tags = tags
            self.cues = cues
        }
    }

    package static let invalid = NoteError.invalid("原生笔记包的格式、记录长度或校验和无效")
    package static let magic = Data("NOTEGOOSE\u{1}".utf8)
    package static let maxManifest = 16*1024*1024
    package static let maxPage = 128*1024*1024
    package static let customColorVersion = 13
    // v14 introduced per-page references. The writer uses v15 for wrapped
    // registers with hybrid timestamps, but old bare registers remain valid.
    private static let minimumPageClockVersion = 14
    package static let pageClockVersion = 15
    package static let pageStructureVersion = 16
    package static let audioClockPage = UUID(uuidString:"00000000-0000-0000-0000-00000000A0D0")!

    // Per-run text RGBA predates custom object colors and has its own version gate.
    package static func hasCustomColors(_ page:CommittedPage) -> Bool {
        page.strokes.contains { $0.inkColor?.isCustom == true } ||
        page.textBoxes.contains { $0.inkColor?.isCustom == true } ||
        page.shapes.contains { $0.color.isCustom }
    }

    package static func validHash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private struct Envelope: Decodable {
        private struct Key: CodingKey {
            let stringValue: String
            let intValue: Int? = nil
            init?(intValue: Int) { return nil }
            init?(stringValue: String) { self.stringValue = stringValue }
        }
        let manifest: Manifest
        let additional: Set<String>
        init(from decoder: Decoder) throws {
            manifest = try Manifest(from: decoder)
            let keys = try decoder.container(keyedBy: Key.self).allKeys
            additional = Set(keys.map(\.stringValue).filter { Manifest.CodingKeys(rawValue: $0) == nil })
        }
    }

    package static func validateManifest(_ data:Data) throws -> (Manifest,UInt64) {
        guard !data.isEmpty,data.count <= maxManifest else { throw invalid }
        let decoded = try PropertyListDecoder().decode(Envelope.self, from: data)
        var manifest = decoded.manifest
        let size = try validateManifest(manifest)
        // Ordinary publications never need to materialize an untyped plist.
        if !decoded.additional.isEmpty {
            guard let raw = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { throw invalid }
            let extra = raw.filter { decoded.additional.contains($0.key) }
            guard extra.count == decoded.additional.count else { throw invalid }
            manifest.extraFields = try PropertyListSerialization.data(fromPropertyList: extra, format: .binary, options: 0)
        }
        return (manifest, size)
    }

    package static func validateManifest(_ manifest:Manifest) throws -> UInt64 {
        guard (1...16).contains(manifest.version) else { throw NoteError.invalid("不支持此原生笔记包版本") }
        guard manifest.revision >= 0, manifest.revision < Int.max, !manifest.document.pages.isEmpty else { throw invalid }
        var bytes:UInt64 = 0
        var keys = Set<String>()
        for entry in manifest.entries {
            guard validHash(entry.sha256), entry.size > 0, UInt64(entry.size) <= UInt64.max-bytes,
                  keys.insert(entry.kind.rawValue+"/"+entry.key).inserted else { throw invalid }
            switch entry.kind {
            case .page: guard UUID(uuidString:entry.key)?.uuidString == entry.key, entry.size <= maxPage else { throw invalid }
            case .pdf, .image, .audio: guard entry.key == entry.sha256 else { throw invalid }
            }
            bytes += UInt64(entry.size)
        }
        if let clocks = manifest.pageInkClocks {
            guard manifest.version >= minimumPageClockVersion else { throw invalid }
            let pages = Set(manifest.document.pages.map { $0.id.uuidString })
            guard manifest.inkClock == nil, clocks.count <= pages.count + 1 else { throw invalid }
            var hashes = Set<String>()
            for (page, clock) in clocks {
                guard (pages.contains(page) || page == audioClockPage.uuidString),
                      validHash(clock.sha256), clock.size > 0,
                      clock.size <= maxPage, hashes.insert(clock.sha256).inserted else { throw invalid }
            }
        }
        if let structure = manifest.pageStructure {
            guard manifest.version >= pageStructureVersion,
                  validHash(structure.sha256), structure.size > 0,
                  structure.size <= maxPage else { throw invalid }
        }
        return bytes
    }
}
