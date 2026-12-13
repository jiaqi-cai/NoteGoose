import DocumentCore
import Foundation
import ZipArchive

public enum ZipExtract {
    /// The project's ng_unzip validates paths and extracts stored or deflated
    /// records using zlib. The caller owns and removes the private destination.
    public static func extract(_ archive: URL, to destination: URL, progress: Progress? = nil) throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let parent = destination.deletingLastPathComponent()
        let reported = (try? parent.resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? 0
        let capacity = reported > 0 ? reported : 8 * 1024 * 1024 * 1024
        let reserve: Int64 = 768 * 1024 * 1024
        let available = capacity - reserve
        guard available > 64 * 1024 * 1024 else { throw NoteError.invalid("可用存储空间不足，无法解压 ZIP") }
        let limit = max(0, min(16 * 1024 * 1024 * 1024, available))

        let access = archive.startAccessingSecurityScopedResource()
        defer { if access { archive.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var outcome: Result<Void,Error>?
        NSFileCoordinator().coordinate(readingItemAt:archive,options:[],error:&coordinationError) { readable in
            outcome = Result {
                var error: UnsafeMutablePointer<CChar>?
                let result = readable.path.withCString { zip in
                    destination.path.withCString { dir in
                        // A coordinated read can run outside the caller's Swift task.
                        let state = progress.map { Unmanaged.passUnretained($0).toOpaque() }
                        return ng_unzip_cancellable(zip, dir, UInt64(limit), { opaque in
                            let stopped = opaque.map { Unmanaged<Progress>.fromOpaque($0).takeUnretainedValue().isCancelled }
                            return Task.isCancelled || stopped == true ? 1 : 0
                        }, state, &error)
                    }
                }
                defer { free(error) }
                if Task.isCancelled || progress?.isCancelled == true { throw CancellationError() }
                guard result == 0 else {
                    throw NoteError.invalid(error.map { String(cString: $0) } ?? "ZIP 解压失败")
                }
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw NoteError.invalid("文件提供者未返回可读取的 ZIP") }
        try outcome.get()
    }
}
