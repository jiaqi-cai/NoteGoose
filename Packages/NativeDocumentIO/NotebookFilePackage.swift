import CryptoKit
import Darwin
import DocumentCore
import Foundation
import NativeDocumentReader

package typealias NotebookFilePackage = NativeDocumentReader.NotebookFilePackage

extension NotebookFilePackage {
    private static let fm = FileManager.default

    // A matching manifest does not prove its files are still intact. Cache only a
    // successful digest, keyed by the content-addressed path and the file identity.
    private final class VerifiedObject {
        let info: stat
        init(_ info:stat) { self.info = info }
        func matches(_ other:stat) -> Bool {
            info.st_dev == other.st_dev && info.st_ino == other.st_ino && info.st_size == other.st_size &&
                info.st_mtimespec.tv_sec == other.st_mtimespec.tv_sec && info.st_mtimespec.tv_nsec == other.st_mtimespec.tv_nsec &&
                info.st_ctimespec.tv_sec == other.st_ctimespec.tv_sec && info.st_ctimespec.tv_nsec == other.st_ctimespec.tv_nsec
        }
    }
    private static let verifiedObjects: NSCache<NSString,VerifiedObject> = {
        let cache = NSCache<NSString,VerifiedObject>()
        cache.countLimit = 8192
        return cache
    }()

    private static func verify(_ entry:NativePackage.Entry, in directory:String) throws {
        try Task.checkCancellation()
        let path = directory + "/" + entry.sha256
        func attributes() throws -> stat {
            var info = stat()
            guard lstat(path,&info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_size == entry.size else { throw NativePackage.invalid }
            return info
        }
        let info = try attributes()
        if verifiedObjects.object(forKey:path as NSString)?.matches(info) == true { return }
        let input = try FileHandle(forReadingFrom:URL(fileURLWithPath:path))
        defer { try? input.close() }
        try NativePackage.transfer(entry.size,from:input,to:nil,hash:entry.sha256)
        let checked = VerifiedObject(info)
        guard checked.matches(try attributes()) else { throw NativePackage.invalid }
        verifiedObjects.setObject(checked,forKey:path as NSString)
    }

    package static func verifyObjects(_ state:State, in folder:URL) throws {
        let path = try objects(folder).path
        for entry in state.manifest.entries { try verify(entry,in:path) }
    }

    /// Only the coordinated writer can retire objects, after updating its private binding.
    /// Never recursively delete a directory that appeared in place of an old object.
    package static func retire(_ entries:[NativePackage.Entry], after current:State, in folder:URL) {
        guard !entries.isEmpty, (try? verifiedDigest(folder)) == current.digest,
              let path = try? objects(folder).path else { return }
        let referenced = Set(current.manifest.entries.map(\.sha256))
        for entry in entries {
            guard !Task.isCancelled else { return }
            guard NativePackage.validHash(entry.sha256), entry.size > 0, !referenced.contains(entry.sha256),
                  (try? verify(entry,in:path)) != nil else { continue }
            _ = unlink(path + "/" + entry.sha256)
        }
    }

    /// Copy a single verified publication. Staging is a new private directory owned by the caller.
    package static func copyPublication(_ state:State, from source:URL, to staging:URL) throws {
        let input = try objects(source), output = staging.appendingPathComponent("Objects")
        let record = source.appendingPathComponent(index)
        let bytes = try NativePackage.validateManifest(state.manifest)
        let (required, overflow) = try bytes.addingReportingOverflow(UInt64(size(record)))
        guard !overflow, try verifiedDigest(source) == state.digest else { throw NativePackage.invalid }
        try NativePackage.checkStagingSpace(required,in:staging)
        try fm.createDirectory(at:output,withIntermediateDirectories:false)
        var copied = Set<String>()
        for entry in state.manifest.entries where copied.insert(entry.sha256).inserted {
            try Task.checkCancellation()
            try copy(entry,from:input.appendingPathComponent(entry.sha256),to:output.appendingPathComponent(entry.sha256))
        }
        try NativePackage.syncDirectory(output)
        let (contents,digest) = try verifiedRecord(source)
        guard digest == state.digest else { throw NativePackage.invalid }
        try NativePackage.publish(to:staging.appendingPathComponent(index)) { out in
            try out.write(contentsOf:digest)
            try out.write(contentsOf:contents)
        }
        guard try verifiedDigest(staging) == state.digest else { throw NativePackage.invalid }
    }

    private static func copy(_ entry: NativePackage.Entry, from source: URL, to destination: URL) throws {
        // Flush the object directory once per publication after installing all
        // the individually synchronized immutable objects.
        try NativePackage.publish(to:destination,syncParent:false) { out in
            try copy(entry,from:source,to:out)
        }
    }

    private static func copy(_ entry: NativePackage.Entry, from source: URL, to output: FileHandle) throws {
        guard try size(source) == entry.size else { throw NativePackage.invalid }
        let input = try FileHandle(forReadingFrom:source)
        defer { try? input.close() }
        try NativePackage.transfer(entry.size,from:input,to:output,hash:entry.sha256)
        guard (try input.read(upToCount:1))?.isEmpty != false else { throw NativePackage.invalid }
    }

    package static func unpack(_ folder: URL, into scratch: URL) throws -> NativePackage.Manifest {
        try Task.checkCancellation()
        let manifest = try read(folder).manifest, blobs = try objects(folder)
        let bytes = try NativePackage.validateManifest(manifest)
        return try NativePackage.stage(manifest,bytes:bytes,in:scratch) { entry,output in
            try copy(entry,from:blobs.appendingPathComponent(entry.sha256),to:output)
        }
    }

    private static func publish(_ manifest: NativePackage.Manifest, at folder: URL, replacing previous: State?) throws -> State {
        _ = try NativePackage.validateManifest(manifest)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let bytes = try encoder.encode(manifest)
        guard !bytes.isEmpty, bytes.count <= NativePackage.maxManifest else { throw NativePackage.invalid }
        let digest = Data(SHA256.hash(data:bytes))
        try NativePackage.syncDirectory(objects(folder))
        // Validate as late as possible, after writing and flushing the new
        // manifest, while the caller still holds the file coordinator grant.
        let verify: (() throws -> Void)? = previous.map { expected in
            {
                guard try verifiedDigest(folder) == expected.digest else {
                    throw NoteError.invalid("文件中的版本已改变，本机编辑仍保留。请从「文件」重开以查看外部版本。")
                }
            }
        }
        try NativePackage.publish(to:folder.appendingPathComponent(index),replacing:verify) { out in
            try out.write(contentsOf:digest)
            try out.write(contentsOf:bytes)
        }
        // A subsequent save still verifies the bytes on disk and every referenced
        // object, but need not decode thousands of unchanged page descriptors.
        return cacheValidated(manifest,digest:digest,cost:bytes.count)
    }

    package static func write(_ snapshot: DocumentSnapshot, at folder: URL, replacing old: State?, writer: UUID,
                              position: ReadingPosition?, pdf: (String)->URL, image: (String)->URL, audio: @escaping (String)->URL,
                              pageInkClocks:[String:Data]? = nil) throws -> State {
        if old == nil {
            guard !fm.fileExists(atPath:folder.appendingPathComponent(index).path) else { throw NativePackage.invalid }
            try fm.createDirectory(at:folder.appendingPathComponent("Objects"),withIntermediateDirectories:true)
        }
        let blobs = try objects(folder)
        if let old { try verifyObjects(old,in:folder) }
        return try NativePackage.withRecords(snapshot,pdf:pdf,image:image,audio:audio) { bytes,entries,files in
            var manifest = try NativePackage.validateManifest(bytes).0
            if let pageInkClocks, !pageInkClocks.isEmpty {
                manifest.pageInkClocks = try writeClocks(pageInkClocks,in:blobs)
                manifest.inkClock = nil
                manifest.version = max(manifest.version,NativePackage.pageClockVersion)
            } else {
                manifest.pageInkClocks = nil
                manifest.inkClock = nil
            }
            manifest.fileWriter = writer; manifest.readingPosition = position
            for (entry,file) in zip(entries,files) {
                let target = blobs.appendingPathComponent(entry.sha256)
                if fm.fileExists(atPath:target.path) {
                    try verify(entry,in:blobs.path)
                    continue
                }
                try copy(entry,from:file,to:target)
            }
            return try publish(manifest,at:folder,replacing:old)
        }
    }

    /// Write one immutable clock object per page. The manifest only points at
    /// their hashes, so its 16 MiB limit no longer grows with every stroke.
    private static func writeClocks(_ clocks:[String:Data], in blobs:URL) throws -> [String:NativePackage.ClockEntry] {
        var refs = [String:NativePackage.ClockEntry]()
        for (page,data) in clocks {
            guard UUID(uuidString:page)?.uuidString == page, !data.isEmpty, data.count <= NativePackage.maxPage else {
                throw NativePackage.invalid
            }
            let hash = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
            let entry = NativePackage.ClockEntry(sha256:hash,size:data.count)
            let target = blobs.appendingPathComponent(hash)
            if fm.fileExists(atPath:target.path) {
                guard try size(target) == entry.size else { throw NativePackage.invalid }
            } else {
                try NativePackage.publish(to:target,syncParent:false) { try $0.write(contentsOf:data) }
            }
            refs[page] = entry
        }
        return refs
    }

    /// Clock objects are merge metadata, not visible document content. Missing
    /// or corrupt clocks must not make an otherwise readable notebook fail to
    /// open; callers treat nil as "no verified merge history".
    package static func readClocks(_ manifest:NativePackage.Manifest, in folder:URL) throws -> [String:Data]? {
        guard let refs = manifest.pageInkClocks else { return nil }
        let blobs = try objects(folder)
        var result = [String:Data]()
        for (page,entry) in refs {
            let target = blobs.appendingPathComponent(entry.sha256)
            guard try size(target) == entry.size else { throw NativePackage.invalid }
            let data = try Data(contentsOf:target)
            guard data.count == entry.size,
                  SHA256.hash(data:data).map({ String(format:"%02x",$0) }).joined() == entry.sha256 else {
                throw NativePackage.invalid
            }
            result[page] = data
        }
        return result
    }

    /// Only valid for ink transactions, which cannot introduce a new media
    /// resource or change page structure. Also handles a reading-anchor-only save.
    package static func update(_ previous: State, at folder: URL, pages: [CommittedPage], revision: Int,
                               cues: [AudioCue]?, writer: UUID, position: ReadingPosition?,
                               pageInkClocks:[String:Data]? = nil, inkClock:Data? = nil,
                               imageSource:((String)->URL)? = nil,
                               audio:[DocumentAudio]? = nil, audioSource:((String)->URL)? = nil) throws -> State {
        let blobs = try objects(folder), encoder = PropertyListEncoder()
        try verifyObjects(previous,in:folder)
        encoder.outputFormat = .binary
        var manifest = previous.manifest
        for page in pages {
            guard let i = manifest.entries.firstIndex(where:{ $0.kind == .page && $0.key == page.page.id.uuidString }) else { throw NativePackage.invalid }
            // A new stroke may be the first custom color. Never downgrade on a
            // partial update because unchanged pages can still require v13.
            if !manifest.supportsColors(of:page) { manifest.version = NativePackage.customColorVersion }
            let data = try encoder.encode(page)
            guard data.count <= NativePackage.maxPage else { throw NativePackage.invalid }
            let hash = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
            let target = blobs.appendingPathComponent(hash)
            let entry = NativePackage.Entry(kind:.page,key:page.page.id.uuidString,sha256:hash,size:data.count)
            if fm.fileExists(atPath:target.path) { try verify(entry,in:blobs.path) }
            else {
                try NativePackage.publish(to:target,syncParent:false) { try $0.write(contentsOf:data) }
            }
            manifest.entries[i] = entry
        }
        if let imageSource {
            var known = Set(manifest.entries.filter { $0.kind == .image }.map(\.sha256))
            for page in pages {
                for image in page.images {
                    let hash = image.resource.hash
                    guard !known.contains(hash) else { continue }
                    let source = imageSource(hash)
                    guard let size = try? source.resourceValues(forKeys:[.fileSizeKey]).fileSize, size > 0 else {
                        throw NativePackage.invalid
                    }
                    let entry = NativePackage.Entry(kind:.image,key:hash,sha256:hash,size:size)
                    let target = blobs.appendingPathComponent(hash)
                    try copy(entry,from:source,to:target)
                    manifest.entries.append(entry)
                    known.insert(hash)
                }
            }
        }
        if let audio {
            manifest.audio = audio.isEmpty ? nil : audio
            let live = Set(audio.map(\.resource.hash))
            manifest.entries.removeAll { $0.kind == .audio && !live.contains($0.sha256) }
            var known = Set(manifest.entries.filter { $0.kind == .audio }.map(\.sha256))
            for clip in audio where !known.contains(clip.resource.hash) {
                guard let audioSource else { throw NativePackage.invalid }
                let source = audioSource(clip.resource.hash)
                guard let size = try? source.resourceValues(forKeys:[.fileSizeKey]).fileSize, size > 0 else {
                    throw NativePackage.invalid
                }
                let entry = NativePackage.Entry(kind:.audio,key:clip.resource.hash,sha256:clip.resource.hash,size:size)
                try copy(entry,from:source,to:blobs.appendingPathComponent(clip.resource.hash))
                manifest.entries.append(entry)
                known.insert(clip.resource.hash)
            }
        }
        if let pageInkClocks {
            manifest.pageInkClocks = pageInkClocks.isEmpty ? nil : try writeClocks(pageInkClocks,in:blobs)
            manifest.inkClock = nil
            if !pageInkClocks.isEmpty { manifest.version = max(manifest.version,NativePackage.pageClockVersion) }
        } else if !pages.isEmpty || inkClock != nil {
            manifest.pageInkClocks = nil
            manifest.inkClock = inkClock
        }
        manifest.revision = revision; manifest.cues = cues; manifest.fileWriter = writer; manifest.readingPosition = position
        return try publish(manifest,at:folder,replacing:previous)
    }
}
