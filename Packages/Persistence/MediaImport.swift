// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Darwin
import DocumentCore
import Foundation
import ImageEngine

/// Each import holds a shared lock on the private staging directory, never
/// the SQLite writer. Process termination releases the lock automatically.
struct ImportWorkspace {
    let directory: URL
    private let lock: FileHandle

    init(library: URL) throws {
        let staging = library.appendingPathComponent("ImportStaging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        lock = try Self.open(staging)
        Self.purgeIfIdle(staging, using: lock)
        guard flock(lock.fileDescriptor, LOCK_SH) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        directory = staging.appendingPathComponent(UUID().uuidString + ".import", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
        try? lock.close()
    }

    static func purgeAbandoned(in library: URL) {
        let staging = library.appendingPathComponent("ImportStaging", isDirectory: true)
        guard let lock = try? open(staging) else { return }
        defer { try? lock.close() }
        purgeIfIdle(staging, using: lock)
    }

    private static func open(_ folder: URL) throws -> FileHandle {
        let fd = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func purgeIfIdle(_ staging: URL, using lock: FileHandle) {
        let fm = FileManager.default
        guard flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0,
              let entries = try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.pathExtension == "import" {
            var info = stat()
            guard UUID(uuidString: entry.deletingPathExtension().lastPathComponent) != nil,
                  lstat(entry.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            try? fm.removeItem(at: entry)
        }
    }
}

/// A digest computed before acquiring the SQLite writer lock is valid only
/// while the file has the same identity, length, modification and change times.
struct ImportFileStamp: Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let size, modified, changed: Int64

    static func read(_ url: URL) throws -> Self? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw NoteError.invalid("资源校验失败") }
        func nanos(_ value: timespec) -> Int64 {
            Int64(value.tv_sec) &* 1_000_000_000 &+ Int64(value.tv_nsec)
        }
        return Self(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                    modified: nanos(info.st_mtimespec), changed: nanos(info.st_ctimespec))
    }

    static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private struct MediaImport: Sendable {
    let note: Notebook
    let image: PageImage?
    let hash: String
    let staged, destination: URL
    let stamp: ImportFileStamp

    init(note: Notebook, image: PageImage? = nil, hash: String, staged: URL, destination: URL) throws {
        guard let stamp = try ImportFileStamp.read(staged) else { throw NoteError.invalid("资源校验失败") }
        self.note = note
        self.image = image
        self.hash = hash
        self.staged = staged
        self.destination = destination
        self.stamp = stamp
    }
}

extension NotebookStore {
    public nonisolated func importPDF(_ url: URL, folder: UUID? = nil, delivery: Delivery? = nil,
                                      inspect: @Sendable (URL) throws -> [NotePage]) async throws -> Notebook {
        try Task.checkCancellation()
        if let delivery, let prior = try await delivered(delivery) { return prior }
        let workspace = try ImportWorkspace(library: root)
        defer { workspace.remove() }
        let staged = workspace.directory.appendingPathComponent("source.pdf")
        try Self.readSelectedFile(url) { source in
            guard try ImportFileStamp.read(source) != nil else { throw NoteError.invalid("请选择 PDF 文件") }
            try FileManager.default.copyItem(at: source, to: staged)
        }
        try Task.checkCancellation()
        guard let stamp = try ImportFileStamp.read(staged) else { throw NoteError.invalid("资源校验失败") }
        let pages = try inspect(staged)
        try Task.checkCancellation()
        guard !pages.isEmpty else { throw NoteError.invalid("文档没有页面") }
        let hash = try ImportFileStamp.digest(staged)
        if let delivery, delivery.hash != hash { throw NoteError.invalid("分享 PDF 原件校验失败") }
        let title = delivery?.title ?? url.deletingPathExtension().lastPathComponent
        let note = Notebook(title: title, sourceHash: hash, pages: pages)
        let media = try MediaImport(note: note, hash: hash, staged: staged, destination: asset(hash))
        guard media.stamp == stamp else { throw NoteError.invalid("资源校验失败") }
        return try await installMedia(media, folder: folder, delivery: delivery)
    }

    public nonisolated func importImage(_ file: URL, folder: UUID? = nil, delivery: Delivery? = nil) async throws -> Notebook {
        try Task.checkCancellation()
        if let delivery, let prior = try await delivered(delivery) { return prior }
        let source = try ImageSource.fromProvider(file)
        try Task.checkCancellation()
        let resource = source.resource
        if let delivery, delivery.hash != resource.hash { throw NoteError.invalid("分享图片原件校验失败") }
        _ = try source.decoded(longestSide: 160)
        let width = Double(resource.pixelWidth), height = Double(resource.pixelHeight)
        let scale = min(1, 842 / max(width, height))
        let frame = PageBox(width: width * scale, height: height * scale)
        let page = NotePage(mapping: try PageMapping(crop: frame), sourceIndex: nil)
        let note = Notebook(title: delivery?.title ?? file.deletingPathExtension().lastPathComponent,
                            sourceHash: nil, pages: [page])
        let workspace = try ImportWorkspace(library: root)
        defer { workspace.remove() }
        let staged = workspace.directory.appendingPathComponent("source")
        try source.data.write(to: staged, options: .withoutOverwriting)
        let media = try MediaImport(note: note, image: PageImage(resource: resource, frame: frame),
                                    hash: resource.hash, staged: staged, destination: imageURL(resource.hash))
        return try await installMedia(media, folder: folder, delivery: delivery)
    }

    private nonisolated func installMedia(_ media: MediaImport, folder: UUID?, delivery: Delivery?) async throws -> Notebook {
        // Two windows can prepare the same bytes at once. Recheck an existing
        // asset outside the transaction if another importer won the race.
        while true {
            try Task.checkCancellation()
            let existing = try ImportFileStamp.read(media.destination)
            if existing != nil, try ImportFileStamp.digest(media.destination) != media.hash {
                throw NoteError.invalid("资源校验失败")
            }
            if let result = try await commitMedia(media, existing: existing, folder: folder, delivery: delivery) {
                return result
            }
        }
    }

    private func commitMedia(_ media: MediaImport, existing: ImportFileStamp?,
                             folder: UUID?, delivery: Delivery?) throws -> Notebook? {
        var installed: ImportFileStamp?
        do {
            return try db.transaction {
                try Task.checkCancellation()
                if let prior = try delivered(delivery) { return prior }
                guard try ImportFileStamp.read(media.destination) == existing else { return nil }
                guard try ImportFileStamp.read(media.staged) == media.stamp else {
                    throw NoteError.invalid("资源校验失败")
                }
                let note = media.note
                try insert(note, folder: folder)
                if let image = media.image {
                    let r = image.resource
                    try db.run("INSERT OR IGNORE INTO image_resources(hash,width,height) VALUES(?,?,?)",
                               [.text(r.hash), .int(Int64(r.pixelWidth)), .int(Int64(r.pixelHeight))])
                    let page = note.pages[0].id
                    try insertVerifiedImage(image, on: page)
                    try setLayerSlots([LayerRef(.image, image.id)], on: page)
                }
                try recordDelivery(delivery, for: note)
                try Task.checkCancellation()
                if existing == nil {
                    // Both paths live under this library. A same-volume rename
                    // installs the complete private file without a second copy.
                    guard renamex_np(media.staged.path, media.destination.path, UInt32(RENAME_EXCL)) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    installed = try ImportFileStamp.read(media.destination)
                    guard installed?.inode == media.stamp.inode else { throw NoteError.invalid("资源校验失败") }
                }
                return note
            }
        } catch {
            // A deferred constraint can reject COMMIT after rename. Never
            // remove a replacement or an asset adopted by a concurrent writer.
            if let installed, installed.inode == media.stamp.inode {
                try? db.transaction {
                    guard try ImportFileStamp.read(media.destination) == installed,
                          try !Self.vaultResources(in: db).contains(where: {
                              $0.0 == (media.image == nil ? .pdf : .image) && $0.1 == media.hash
                          }) else { return }
                    try FileManager.default.removeItem(at: media.destination)
                }
            }
            throw error
        }
    }
}
