import Darwin
import DocumentCore
import Foundation

public struct FolderBackupStatus: Equatable, Sendable {
    public let folder:String
    public let lastFile:String?
    public let completed:Date?
    public let failure:String?
}

/// A schedule belongs to one local library. Restoring an archive never grants permission to its former destination.
public struct FolderBackup: Sendable {
    private struct Job:Codable {
        let id:UUID
        let filename:String
        var digest:String?
    }
    private struct State:Codable {
        var bookmark:Data
        var folder:String
        var lastFile:String?
        var completed:Date?
        var failure:String?
        var pending:Job?
    }
    private let store:NotebookStore
    private let directory:URL
    private var stateURL:URL { directory.appendingPathComponent("schedule.plist") }
    public init(store:NotebookStore) {
        self.store = store
        directory = store.root.appendingPathComponent("FolderBackup",isDirectory:true)
    }

    /// A directory lease spans the snapshot and coordinated external write, including suspension points.
    private final class Lease {
        let descriptor:Int32
        init?(_ directory:URL) throws {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            let handle = Darwin.open(directory.path,O_RDONLY)
            guard handle >= 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
            guard flock(handle,LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                Darwin.close(handle)
                if code == EWOULDBLOCK { return nil }
                throw POSIXError(POSIXErrorCode(rawValue:code) ?? .EIO)
            }
            descriptor = handle
        }
        deinit { Darwin.close(descriptor) }
    }

    private func read() throws -> State? {
        guard FileManager.default.fileExists(atPath:stateURL.path) else { return nil }
        return try PropertyListDecoder().decode(State.self,from:Data(contentsOf:stateURL))
    }
    private func save(_ state:State) throws { try PropertyListEncoder().encode(state).write(to:stateURL,options:.atomic) }
    public func status() throws -> FolderBackupStatus? {
        try read().map { FolderBackupStatus(folder:$0.folder,lastFile:$0.lastFile,completed:$0.completed,failure:$0.failure) }
    }

    public func configure(_ folder:URL) throws {
        guard let lease = try Lease(directory) else { throw NoteError.invalid("资料库备份正在进行") }
        defer { withExtendedLifetime(lease) {} }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        guard try folder.resourceValues(forKeys:[.isDirectoryKey]).isDirectory == true else { throw NoteError.invalid("请选择备份文件夹") }
        let bytes = try folder.bookmarkData(options:.minimalBookmark,includingResourceValuesForKeys:nil,relativeTo:nil)
        // A user may explicitly replace a missing or corrupt bookmark.
        try save(State(bookmark:bytes,folder:folder.lastPathComponent))
        try cleanStaging()
    }

    public func disable() throws {
        guard let lease = try Lease(directory) else { throw NoteError.invalid("资料库备份正在进行") }
        defer { withExtendedLifetime(lease) {} }
        if FileManager.default.fileExists(atPath:stateURL.path) { try FileManager.default.removeItem(at:stateURL) }
        try cleanStaging()
    }

    private var staging:URL { directory.appendingPathComponent("Prepared",isDirectory:true) }
    private func cleanStaging() throws {
        if FileManager.default.fileExists(atPath:staging.path) { try FileManager.default.removeItem(at:staging) }
    }

    /// Returns the filename only after publication. Another window can service the same schedule.
    @discardableResult public func runIfDue(now:Date = Date(),force:Bool = false) async throws -> String? {
        guard FileManager.default.fileExists(atPath:stateURL.path),let lease = try Lease(directory) else { return nil }
        defer { withExtendedLifetime(lease) {} }
        guard var state = try read() else { return nil }
        if state.pending == nil,!force,let last = state.completed,now.timeIntervalSince(last) < 86400 { return nil }
        do {
            var stale = false
            let folder = try URL(resolvingBookmarkData:state.bookmark,options:.withoutUI,relativeTo:nil,bookmarkDataIsStale:&stale)
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            guard try folder.resourceValues(forKeys:[.isDirectoryKey]).isDirectory == true else { throw NoteError.invalid("备份文件夹不可访问，请重新选择") }
            if stale { state.bookmark = try folder.bookmarkData(options:.minimalBookmark,includingResourceValuesForKeys:nil,relativeTo:nil) }
            state.folder = folder.lastPathComponent
            var job:Job
            if let pending = state.pending { job = pending }
            else {
                let id = UUID()
                let day = now.formatted(Date.ISO8601FormatStyle(timeZone:.current).year().month().day())
                job = Job(id:id,filename:"NoteGoose-"+day+"-"+id.uuidString.prefix(8) + NotebookFileKind.backup.suffix)
                state.pending = job
                try save(state)
                try cleanStaging()
            }
            try FileManager.default.createDirectory(at:staging,withIntermediateDirectories:true)
            let archive = staging.appendingPathComponent(job.id.uuidString + NotebookFileKind.backup.suffix)
            guard (job.filename as NSString).lastPathComponent == job.filename,NotebookFileKind.resolve((job.filename as NSString).pathExtension) == .backup else {
                throw NoteError.invalid("备份任务的文件名损坏")
            }
            let target = folder.appendingPathComponent(job.filename)
            let recovered:Bool
            if let expected = job.digest {
                // The last move may already have succeeded. Check the destination
                // before relying on (or discarding) a private staging file.
                recovered = try Self.publish(archive,to:target,hash:expected,retrying:true)
                if !recovered {
                    job.digest = nil; state.pending = job
                    try save(state)
                }
            } else { recovered = false }
            if !recovered {
                if FileManager.default.fileExists(atPath:archive.path) { try FileManager.default.removeItem(at:archive) }
                try await store.exportLibraryBackup(to:archive)
                let digest = try NotebookStore.hash(archive)
                job.digest = digest; state.pending = job
                try save(state)
                _ = try Self.publish(archive,to:target,hash:digest,retrying:false)
            }
            state.completed = now; state.pending = nil; state.failure = nil; state.lastFile = job.filename
            try save(state)
            try? cleanStaging()
            prune(in:folder,keeping:job.filename)
            return job.filename
        } catch {
            state.failure = error.localizedDescription
            try save(state)
            throw error
        }
    }

    /// Keep a bounded history. Only app-created names are candidates, and the
    /// just-published file is never removed. A pruning failure never turns a
    /// successful backup into a failure.
    private static let retention = 7
    private func prune(in folder:URL, keeping current:String) {
        let fm = FileManager.default
        let keys:Set<URLResourceKey> = [.isRegularFileKey,.isSymbolicLinkKey,.contentModificationDateKey]
        guard let files = try? fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:Array(keys),options:[.skipsHiddenFiles]) else { return }
        let pattern = try? NSRegularExpression(pattern:#"^NoteGoose-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9A-Fa-f]{8}\.ngbackup$"#)
        let candidates = files.compactMap { url -> (URL,Date)? in
            guard url.lastPathComponent != current,
                  let pattern, pattern.firstMatch(in:url.lastPathComponent,
                                                  range:NSRange(url.lastPathComponent.startIndex...,in:url.lastPathComponent)) != nil,
                  NotebookFileKind.resolve(url.pathExtension) == .backup,
                  let values = try? url.resourceValues(forKeys:keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return (url, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        for (url,_) in candidates.dropFirst(max(0,Self.retention-1)) {
            var error:NSError?
            NSFileCoordinator().coordinate(writingItemAt:url,options:.forDeleting,error:&error) { target in
                try? fm.removeItem(at:target)
            }
            _ = error
        }
    }

    /// False only for a pending job whose unpublished archive must be prepared again.
    private static func publish(_ archive:URL,to target:URL,hash:String,retrying:Bool) throws -> Bool {
        let files = FileManager.default
        var coordinatorError:NSError?, result:Result<Bool,Error>?
        NSFileCoordinator().coordinate(writingItemAt:target,options:[],error:&coordinatorError) { destination in
            result = Result {
                if files.fileExists(atPath:destination.path) {
                    guard try NotebookStore.hash(destination) == hash else { throw NoteError.invalid("目标文件夹已有同名的其他备份") }
                    return true
                }
                if retrying {
                    // An unreadable archive may be temporarily protected. Leave
                    // the verified job intact on I/O errors instead of deleting it.
                    guard files.fileExists(atPath:archive.path),try NotebookStore.hash(archive) == hash else { return false }
                }
                let temp = try files.url(for:.itemReplacementDirectory,in:.userDomainMask,appropriateFor:destination,create:true)
                defer { try? files.removeItem(at:temp) }
                let copy = temp.appendingPathComponent(destination.lastPathComponent)
                try files.copyItem(at:archive,to:copy)
                guard try NotebookStore.hash(copy) == hash else { throw NoteError.invalid("写入备份文件夹后校验失败") }
                try files.moveItem(at:copy,to:destination)
                return true
            }
        }
        if let coordinatorError { throw coordinatorError }
        guard let result else { throw NoteError.invalid("系统文件提供者未完成备份") }
        return try result.get()
    }
}
