import CoreGraphics
import CryptoKit
import DocumentCore
import Foundation
import PDFKit

public struct PDFPermissions: Equatable, Sendable {
    public let encrypted: Bool
    public let copy, printDocument, change, assemble, annotate: Bool
    public var editable: Bool { change && assemble && annotate }
    public var exportVisual: Bool { copy && printDocument }
    public static let unrestricted = PDFPermissions(encrypted:false,copy:true,printDocument:true,change:true,assemble:true,annotate:true)

    public func combined(with other: Self) -> Self {
        Self(encrypted:encrypted || other.encrypted,copy:copy && other.copy,printDocument:printDocument && other.printDocument,
             change:change && other.change,assemble:assemble && other.assemble,annotate:annotate && other.annotate)
    }
}

/// One lifetime per library window. Closing a session also invalidates a
/// password check still running on a worker thread for that window.
public final class PDFPasswordSession: @unchecked Sendable {
    fileprivate let id = UUID()
    fileprivate var closed = false // guarded by PDFProtection.lock
    public init() {}
    public func close() { PDFProtection.release(self) }
    deinit { close() }
}

public final class PDFPasswordRequest: LocalizedError, Identifiable, @unchecked Sendable {
    public let id = UUID()
    public let digest: String
    private let lock = NSLock()
    private let document: PDFDocument
    fileprivate init(_ document: PDFDocument, digest: String) {
        self.document = document
        self.digest = digest
    }
    public var errorDescription: String? { String(localized: "加密 PDF 需要密码") }
    public func submit(_ password: String, in session: PDFPasswordSession) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !password.utf8.contains(0), document.unlock(withPassword:password), !document.isLocked else { return false }
        return PDFProtection.remember(password,for:digest,in:session)
    }
}

public enum PDFProtection {
    private static let lock = NSLock()
    private struct Entry {
        let value: String
        var owners: Set<UUID>
    }
    private static var passwords = [String:Entry]()
    fileprivate static func remember(_ password: String, for hash: String, in session: PDFPasswordSession) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !session.closed else { return false }
        var owners = passwords[hash]?.owners ?? []
        owners.insert(session.id)
        passwords[hash] = Entry(value:password,owners:owners)
        return true
    }

    fileprivate static func release(_ session: PDFPasswordSession) {
        lock.lock()
        defer { lock.unlock() }
        guard !session.closed else { return }
        session.closed = true
        for hash in Array(passwords.keys) {
            passwords[hash]?.owners.remove(session.id)
            if passwords[hash]?.owners.isEmpty == true { passwords.removeValue(forKey:hash) }
        }
    }

    private static func password(_ hash:String, session:PDFPasswordSession? = nil) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let session {
            guard !session.closed else { return nil }
            passwords[hash]?.owners.insert(session.id)
        }
        return passwords[hash]?.value
    }
    private static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom:url)
        defer { try? file.close() }
        var hash = SHA256()
        while let bytes = try file.read(upToCount:1024*1024), !bytes.isEmpty { hash.update(data:bytes) }
        return hash.finalize().map { String(format:"%02x",$0) }.joined()
    }

    public static func semanticDocument(_ url: URL, session: PDFPasswordSession? = nil) throws -> PDFDocument {
        guard let document = PDFDocument(url:url) else { throw NoteError.invalid("无法解析 PDF 原件") }
        if document.isLocked {
            let hash = try digest(url)
            guard let pass = password(hash,session:session), document.unlock(withPassword:pass), !document.isLocked else {
                throw PDFPasswordRequest(document,digest:hash)
            }
        }
        return document
    }

    static func unlock(_ pdf: CGPDFDocument, at url: URL) throws {
        guard pdf.isEncrypted && !pdf.isUnlocked else { return }
        let hash = try digest(url)
        if let pass = password(hash), pass.withCString({ pdf.unlockWithPassword($0) }) { return }
        // The challenge retains the original PDFKit document even if an import transaction removes its staging URL.
        guard let document = PDFDocument(url:url), document.isLocked else { throw NoteError.invalid("Core Graphics 无法打开此加密原件") }
        throw PDFPasswordRequest(document,digest:hash)
    }

    public static func permissions(_ url: URL, session: PDFPasswordSession? = nil) throws -> PDFPermissions {
        guard let pdf = CGPDFDocument(url as CFURL) else { throw NoteError.invalid("无法读取 PDF 权限") }
        guard pdf.isEncrypted else { return .unrestricted }
        let doc = try semanticDocument(url,session:session)
        return PDFPermissions(encrypted:true,copy:doc.allowsCopying,printDocument:doc.allowsPrinting,
                              change:doc.allowsDocumentChanges,assemble:doc.allowsDocumentAssembly,annotate:doc.allowsCommenting)
    }
}
