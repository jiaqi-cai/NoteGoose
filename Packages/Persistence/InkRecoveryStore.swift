// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Darwin
import Foundation
import NativeDocumentIO

/// Checksummed, individually verifiable files outside SQLite. Permanently
/// isolated copies and the replayable emergency log use separate directories.
struct InkRecoveryStore {
    let directory: URL

    init(root: URL, folder: String = "InkRecovery") {
        directory = root.appendingPathComponent(folder, isDirectory: true)
    }

    private func exists() throws -> Bool {
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileWriteInvalidFileName) }
        return true
    }

    private func file(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".ink")
    }

    func files() throws -> [URL] {
        guard try exists() else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    }

    func ids() throws -> [UUID] {
        try files().compactMap { url in
            guard url.pathExtension == "ink" else { return nil }
            return UUID(uuidString: url.deletingPathExtension().lastPathComponent)
        }
    }

    func read(_ id: UUID, at url: URL? = nil) throws -> PendingInk {
        let fd = Darwin.open((url ?? file(id)).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? source.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let bytes = try source.readToEnd(), bytes.count > SHA256.Digest.byteCount else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let payload = bytes.dropFirst(SHA256.Digest.byteCount)
        guard bytes.prefix(SHA256.Digest.byteCount).elementsEqual(SHA256.hash(data: payload)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let item = try PropertyListDecoder().decode(PendingInk.self, from: payload)
        guard item.stroke.id == id else { throw CocoaError(.fileReadCorruptFile) }
        return item
    }

    func save(_ item: PendingInk, at url: URL? = nil) throws {
        if try !exists() {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try NativePackage.syncDirectory(directory.deletingLastPathComponent())
        }
        let id = item.stroke.id, target = url ?? file(id)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let payload = try encoder.encode(item)
        let bytes = Data(SHA256.hash(data: payload)) + payload
        try bytes.write(to: target, options: .atomic)
        let handle = try FileHandle(forReadingFrom: target)
        defer { try? handle.close() }
        try handle.synchronize()
        try NativePackage.syncDirectory(directory)
        let verified = try read(id, at: target)
        guard verified.document == item.document, verified.page == item.page,
              verified.stroke == item.stroke, verified.stamp == item.stamp else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }
}
