import CryptoKit
import Darwin
import DocumentCore
import Foundation
import NativeDocumentReader

package typealias NativePackage = NativeDocumentReader.NativePackage

extension NativePackage {
    package static func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        return dir
    }

    static func writer(_ url: URL) throws -> FileHandle {
        let fd = Darwin.open(url.path,O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        return FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    }

    // Directory metadata and the file's data are separate writes. Some
    // provider filesystems do not implement fsync on directory descriptors.
    package static func syncDirectory(_ directory:URL) throws {
        let fd = Darwin.open(directory.path,O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        defer { _ = Darwin.close(fd) }
        while Darwin.fsync(fd) != 0 {
            let error = errno
            if error == EINTR { continue }
            if error == EINVAL || error == ENOTSUP { return }
            throw POSIXError(POSIXErrorCode(rawValue:error) ?? .EIO)
        }
    }

    // Stage on the destination volume, flush and close before making the name
    // visible. Only a manifest replacement is allowed to overwrite anything.
    static func publish(to url:URL, syncParent:Bool = true, replacing verify:(() throws -> Void)? = nil,
                        write:(FileHandle)throws->Void) throws {
        try Task.checkCancellation()
        let directory = url.deletingLastPathComponent()
        let temp = directory.appendingPathComponent("."+UUID().uuidString)
        let out = try writer(temp)
        var moved = false
        defer {
            try? out.close()
            if !moved { _ = unlink(temp.path) }
        }
        try write(out)
        try out.synchronize()
        try out.close()
        try Task.checkCancellation()
        if let verify {
            try verify()
            guard Darwin.rename(temp.path,url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        } else {
            try FileManager.default.moveItem(at:temp,to:url)
        }
        moved = true
        if syncParent { try syncDirectory(directory) }
    }

    /// Read and verify one record. Supply an output to copy the verified stream as it is read.
    static func transfer(_ size: Int, from input: FileHandle, to output: FileHandle?, hash: String,progress:Progress? = nil) throws {
        var remaining = size, digest = SHA256()
        while remaining > 0 {
            try Task.checkCancellation()
            if progress?.isCancelled == true { throw CancellationError() }
            guard let data = try input.read(upToCount:min(remaining,1024*1024)), !data.isEmpty else { throw invalid }
            digest.update(data:data)
            try output?.write(contentsOf:data)
            remaining -= data.count
            if let progress { progress.completedUnitCount += Int64(data.count) }
        }
        guard digest.finalize().map({ String(format:"%02x",$0) }).joined() == hash else { throw invalid }
    }

    package static func write(_ snapshot: DocumentSnapshot, pdf: (String)->URL, image: (String)->URL, audio: ((String)->URL)? = nil, to url: URL) throws {
        try withRecords(snapshot,pdf:pdf,image:image,audio:audio) { manifest,entries,files in
            try assemble(manifest:manifest,entries:entries,files:files,to:url)
        }
    }

    /// The page files live through this callback. Binary originals stay in their immutable vault.
    package static func withRecords<T>(_ snapshot: DocumentSnapshot, pdf:(String)->URL,image:(String)->URL,audio:((String)->URL)?,
                                       _ consume:(Data,[Entry],[URL]) throws -> T) throws -> T {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at:directory) }
        var entries = [Entry](), files = [URL]()
        func include(_ file: URL, kind: Kind, key: String, hash: String) throws {
            guard let size = try file.resourceValues(forKeys:[.fileSizeKey]).fileSize, size > 0 else { throw invalid }
            guard kind != .page || size <= maxPage else { throw NoteError.invalid("单页笔记数据超过 128 MiB") }
            guard validHash(hash) else { throw invalid }
            entries.append(Entry(kind:kind,key:key,sha256:hash,size:size))
            files.append(file)
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        for (index,page) in snapshot.pages.enumerated() {
            try Task.checkCancellation()
            let file = directory.appendingPathComponent(String(index))
            let data = try encoder.encode(page)
            try data.write(to:file)
            let hash = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
            try include(file,kind:.page,key:page.page.id.uuidString,hash:hash)
        }
        var pdfs = Set(snapshot.document.pages.compactMap(snapshot.document.hash(for:)))
        if let primary = snapshot.document.sourceHash { pdfs.insert(primary) }
        for hash in pdfs.sorted() {
            guard validHash(hash) else { throw invalid }
            try include(pdf(hash),kind:.pdf,key:hash,hash:hash)
        }
        for hash in Set(snapshot.pages.flatMap { $0.images.map(\.resource.hash) }).sorted() {
            guard validHash(hash) else { throw invalid }
            try include(image(hash),kind:.image,key:hash,hash:hash)
        }
        for hash in Set(snapshot.audio.map { $0.resource.hash }).sorted() {
            guard validHash(hash), let audio else { throw invalid }
            try include(audio(hash),kind:.audio,key:hash,hash:hash)
        }
        let version: Int
        if snapshot.pages.contains(where:hasCustomColors) { version = customColorVersion }
        else if snapshot.pages.contains(where:{ $0.textBoxes.contains(where:{ $0.layoutVersion == 4 }) }) { version = 12 }
        else if snapshot.pages.contains(where:{ $0.textBoxes.contains(where:{ $0.styleRuns != nil }) }) { version = 11 }
        else if snapshot.document.contents != nil || snapshot.document.coverPageID != nil { version = 10 }
        else if snapshot.document.pages.contains(where:{ $0.retainedCrop != nil }) { version = 9 }
        else if snapshot.pages.contains(where:{ $0.page.bookmarks?.isEmpty == false }) { version = 8 }
        else if !snapshot.tags.isEmpty { version = 7 }
        else if !snapshot.audio.isEmpty { version = 6 }
        else if snapshot.pages.contains(where:{ !$0.objectLinks.isEmpty }) { version = 5 }
        else if snapshot.document.pages.contains(where:{ $0.originalMapping != nil }) { version = 4 }
        else if snapshot.pages.contains(where:{ $0.lockedRefs?.isEmpty == false }) { version = 3 }
        else { version = snapshot.pages.contains(where:{ $0.hasRotatedObjects }) ? 2 : 1 }
        let manifest = try encoder.encode(Manifest(version:version,document:snapshot.document,revision:snapshot.revision,entries:entries,
            audio:snapshot.audio.isEmpty ? nil : snapshot.audio,tags:snapshot.tags.isEmpty ? nil : snapshot.tags,cues:snapshot.cues.isEmpty ? nil : snapshot.cues))
        guard manifest.count <= maxManifest else { throw invalid }
        return try consume(manifest,entries,files)
    }

    package static func assemble(manifest:Data,entries:[Entry],files:[URL],to url:URL) throws {
        guard entries.count == files.count, !files.isEmpty, manifest.count <= maxManifest else { throw invalid }
        try publish(to:url) { out in
            try out.write(contentsOf:magic)
            var length = UInt64(manifest.count).bigEndian
            try withUnsafeBytes(of:&length) { try out.write(contentsOf:$0) }
            try out.write(contentsOf:Data(SHA256.hash(data:manifest)))
            try out.write(contentsOf:manifest)
            for (entry,file) in zip(entries,files) {
                let input = try FileHandle(forReadingFrom:file)
                defer { try? input.close() }
                try transfer(entry.size,from:input,to:out,hash:entry.sha256)
                guard (try input.read(upToCount:1))?.isEmpty != false else { throw invalid }
            }
        }
    }

    package static func checkStagingSpace(_ bytes: UInt64, in directory: URL) throws {
        try Task.checkCancellation()
        let capacity = try directory.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
        if let capacity, capacity >= 0, UInt64(capacity) < bytes {
            throw NoteError.invalid("可用空间不足，无法暂存并校验原生笔记包")
        }
    }

    /// Each record gets its own numbered file, including repeated object hashes.
    /// Only remove files this operation exclusively created, even on a late digest failure.
    static func stage(_ manifest: Manifest, bytes: UInt64, in directory: URL,
                      copy: (Entry, FileHandle) throws -> Void, finish: () throws -> Void = {}) throws -> Manifest {
        try checkStagingSpace(bytes,in:directory)
        var created = 0
        do {
            for (index,entry) in manifest.entries.enumerated() {
                try Task.checkCancellation()
                let url = directory.appendingPathComponent(String(index))
                let file = try writer(url)
                created += 1
                defer { try? file.close() }
                try copy(entry,file)
                try file.close()
            }
            try finish()
            try Task.checkCancellation()
            return manifest
        } catch {
            for i in 0..<created { _ = unlink(directory.appendingPathComponent(String(i)).path) }
            throw error
        }
    }

    package static func unpack(_ url: URL, in directory: URL) throws -> Manifest {
        try Task.checkCancellation()
        if try url.resourceValues(forKeys:[.isDirectoryKey]).isDirectory == true {
            return try NotebookFilePackage.unpack(url,into:directory)
        }
        let input = try FileHandle(forReadingFrom:url)
        defer { try? input.close() }
        let total = try input.seekToEnd()
        try input.seek(toOffset:0)
        guard try input.read(upToCount:magic.count) == magic,
              let header = try input.read(upToCount:8), header.count == 8 else { throw invalid }
        let length = header.reduce(UInt64(0)) { $0<<8 | UInt64($1) }
        guard length > 0, length <= maxManifest, let hash = try input.read(upToCount:32),
              let data = try input.read(upToCount:Int(length)), data.count == length,
              Data(SHA256.hash(data:data)) == hash else { throw invalid }
        let (manifest,bodySize) = try validateManifest(data)
        guard manifest.pageStructure == nil else {
            throw NoteError.invalid("单文件交换格式暂不支持页面结构归档，请使用工作文稿目录")
        }
        let start = try input.offset()
        guard start <= total, bodySize == total-start else { throw invalid }
        return try stage(manifest,bytes:bodySize,in:directory) { entry,file in
            try transfer(entry.size,from:input,to:file,hash:entry.sha256)
        } finish: {
            guard (try input.read(upToCount:1))?.isEmpty != false else { throw invalid }
        }
    }
}
