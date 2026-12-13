import CryptoKit
import DocumentCore
import Foundation

/// A working .notegoose package uses exactly the page and media records of the
/// exchange stream. The checksummed manifest is its sole publication point.
package enum NotebookFilePackage {
    package struct State {
        package let manifest: NativePackage.Manifest
        package let digest: Data
    }
    package static let index = "Manifest.ng"

    package static func objects(_ folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("Objects",isDirectory:true)
        let attributes = try url.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard attributes.isDirectory == true, attributes.isSymbolicLink != true else { throw NativePackage.invalid }
        return url
    }

    package static func size(_ file: URL) throws -> Int {
        let attributes = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true, let size = attributes.fileSize else { throw NativePackage.invalid }
        return size
    }

    private final class ValidatedManifest {
        let value: NativePackage.Manifest
        init(_ value: NativePackage.Manifest) { self.value = value }
    }
    private static let decoded: NSCache<NSData,ValidatedManifest> = {
        let cache = NSCache<NSData,ValidatedManifest>()
        cache.countLimit = 12
        cache.totalCostLimit = 4*1024*1024
        return cache
    }()

    package static func verifiedRecord(_ folder:URL) throws -> (Data,Data) {
        let file = folder.appendingPathComponent(index)
        guard try (33...NativePackage.maxManifest+32).contains(size(file)) else { throw NativePackage.invalid }
        let record = try Data(contentsOf:file), bytes = record.dropFirst(32)
        let digest = Data(SHA256.hash(data:bytes))
        guard record.prefix(32) == digest else { throw NativePackage.invalid }
        return (bytes,digest)
    }

    package static func verifiedDigest(_ folder:URL) throws -> Data {
        try verifiedRecord(folder).1
    }

    package static func read(_ folder: URL) throws -> State {
        let (bytes,digest) = try verifiedRecord(folder)
        if let known = decoded.object(forKey:digest as NSData) {
            return State(manifest:known.value,digest:digest)
        }
        let manifest = try NativePackage.validateManifest(Data(bytes)).0
        return cacheValidated(manifest,digest:digest,cost:bytes.count)
    }

    package static func cacheValidated(_ manifest: NativePackage.Manifest, digest: Data, cost: Int) -> State {
        decoded.setObject(ValidatedManifest(manifest),forKey:digest as NSData,cost:cost)
        return State(manifest:manifest,digest:digest)
    }

    package enum Cover {
        case page(CommittedPage, URL?, [String:URL])
        case oversized(PageMapping)
    }

    /// Check the selected object's bytes without allocating a decoded page in the extension.
    private static func verifyLargeCover(_ record:NativePackage.Entry, at file:URL) throws {
        let input = try FileHandle(forReadingFrom:file)
        defer { try? input.close() }
        var digest = SHA256(), remaining = record.size
        while remaining > 0 {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount:min(remaining,128*1024)), !chunk.isEmpty else {
                throw NativePackage.invalid
            }
            if remaining == record.size, !chunk.starts(with:"bplist00".utf8) { throw NativePackage.invalid }
            digest.update(data:chunk)
            remaining -= chunk.count
        }
        guard (try input.read(upToCount:1))?.isEmpty != false,
              digest.finalize().map({ String(format:"%02x",$0) }).joined() == record.sha256 else { throw NativePackage.invalid }
    }

    /// Quick Look reads only the chosen page and referenced objects, never the full archive.
    package static func cover(in folder:URL) throws -> Cover {
        let manifest = try read(folder).manifest, blobs = try objects(folder)
        guard let page = manifest.document.coverPage,
              let record = manifest.entries.first(where:{ $0.kind == .page && $0.key == page.id.uuidString }),
              page.mapping.width.isFinite, page.mapping.height.isFinite,
              page.mapping.width > 0, page.mapping.height > 0 else { throw NativePackage.invalid }
        func file(_ entry:NativePackage.Entry) throws -> URL {
            let url = blobs.appendingPathComponent(entry.sha256)
            guard try size(url) == entry.size else { throw NativePackage.invalid }
            return url
        }
        var pdf:URL?
        if let index = page.sourceIndex {
            guard index >= 0, index < Int.max, let hash = manifest.document.hash(for:page),
                  let item = manifest.entries.first(where:{ $0.kind == .pdf && $0.key == hash }) else { throw NativePackage.invalid }
            pdf = try file(item)
        }
        let url = try file(record)
        if record.size > 8 * 1024 * 1024 {
            try verifyLargeCover(record,at:url)
            return .oversized(page.mapping)
        }
        let data = try Data(contentsOf:url,options:.mappedIfSafe)
        guard SHA256.hash(data:data).map({ String(format:"%02x",$0) }).joined() == record.sha256 else { throw NativePackage.invalid }
        let content = try PropertyListDecoder().decode(CommittedPage.self,from:data)
        guard content.page == page, manifest.supportsColors(of:content) else { throw NativePackage.invalid }
        let hashes = Set(content.images.map { $0.resource.hash })
        var images = [String:URL]()
        for item in manifest.entries where item.kind == .image && hashes.contains(item.key) {
            images[item.key] = try file(item)
        }
        guard images.count == hashes.count else { throw NativePackage.invalid }
        return .page(content,pdf,images)
    }
}
