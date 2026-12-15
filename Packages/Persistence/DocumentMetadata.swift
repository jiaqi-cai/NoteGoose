// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import DocumentCore
import Foundation
import NativeDocumentReader

/// Only the two fields that are not covered by page registers. The title
/// follows the Files name. A missing checkpoint denotes a pre-upgrade link.
struct DocumentMetadata: Codable, Equatable {
    let cover: UUID?
    let outline: NotebookContents?

    init(_ note: Notebook) {
        cover = note.coverPageID
        outline = note.contents
    }
}

/// A page move or pen stroke must not count as a new cover or outline.
/// Each clock captures the causal context of the last edit to that field.
struct DocumentMetadataClocks: Codable, Equatable {
    var cover = SyncVersionVector()
    var outline = SyncVersionVector()
    // Strictly older files have no field clocks. Recognize their original
    // value without archiving a second copy of a possibly large outline.
    var initialCover: Data?
    var initialOutline: Data?

    static func outlineFingerprint(_ contents: NotebookContents?) throws -> Data {
        // JSON sortedKeys leaves the iteration order of Set values unspecified.
        struct Canonical: Encodable {
            let headings: [NotebookHeading]
            let sources: [String]
            let sourcePages: [String: [Int]]?
        }
        return try fingerprint(contents.map {
            Canonical(headings: $0.headings, sources: $0.sources.sorted(),
                      sourcePages: $0.sourcePages?.mapValues { $0.sorted() })
        })
    }

    static func fingerprint<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(value)))
    }

    static func join(_ lhs: Self?, _ rhs: Self?) -> Self? {
        guard let lhs else { return rhs }
        guard let rhs else { return lhs }
        func common(_ a: Data?, _ b: Data?, _ x: SyncVersionVector, _ y: SyncVersionVector) -> Data? {
            if x.values.isEmpty { return b }
            if y.values.isEmpty { return a }
            return a == b ? a : nil
        }
        return Self(cover: .joined(lhs.cover, rhs.cover), outline: .joined(lhs.outline, rhs.outline),
                    initialCover: common(lhs.initialCover, rhs.initialCover, lhs.cover, rhs.cover),
                    initialOutline: common(lhs.initialOutline, rhs.initialOutline, lhs.outline, rhs.outline))
    }
}

extension SyncDocumentState {
    mutating func noteMetadataChanges(from before: Notebook, to after: Notebook) throws {
        guard before.coverPageID != after.coverPageID || before.contents != after.contents else { return }
        var fields = metadata ?? DocumentMetadataClocks()
        if before.coverPageID != after.coverPageID {
            if fields.cover.values.isEmpty { fields.initialCover = try DocumentMetadataClocks.fingerprint(before.coverPageID) }
            fields.cover = clock
        }
        if before.contents != after.contents {
            if fields.outline.values.isEmpty { fields.initialOutline = try DocumentMetadataClocks.outlineFingerprint(before.contents) }
            fields.outline = clock
        }
        metadata = fields
    }
}

extension SyncVersionVector {
    func includes(_ other: Self) -> Bool {
        other.values.allSatisfy { self[$0.key] >= $0.value }
    }
}

extension DocumentMetadata {
    /// Compare fields independently. Published revisions from different writers
    /// are not comparable. For v16 packages predating metadata clocks use the
    /// exact file checkpoint, and never silently pick a side of an unknown fork.
    static func reconcile(local: Notebook, remote: Notebook, peer: Notebook?,
                          localState: SyncDocumentState, remoteState: SyncDocumentState,
                          peerState: SyncDocumentState?, base: DocumentMetadata?,
                          diskUnchanged: Bool, localUnchanged: Bool) throws -> Self {
        let left = Self(local), right = Self(remote), third = peer.map(Self.init)
        func resolve<T: Equatable & Encodable>(_ field: KeyPath<Self, T>,
                                   _ clock: KeyPath<DocumentMetadataClocks, SyncVersionVector>,
                                   _ original: KeyPath<DocumentMetadataClocks, Data?>,
                                   hashOf: (T) throws -> Data) throws -> T {
            let mine = left[keyPath: field], theirs = right[keyPath: field]
            let a = (localState.metadata ?? .init())[keyPath: clock]
            let b = (remoteState.metadata ?? .init())[keyPath: clock]
            var candidates = [(mine, a), (theirs, b)]
            if let third, let peerState {
                candidates.append((third[keyPath: field], (peerState.metadata ?? .init())[keyPath: clock]))
            }
            if candidates.allSatisfy({ $0.0 == mine }) { return mine }
            if third == nil && diskUnchanged { return mine }
            let latest = candidates.filter { choice in
                !candidates.contains { other in
                    other.1 != choice.1 && other.1.includes(choice.1)
                }
            }
            if let winner = latest.first, latest.allSatisfy({ $0.0 == winner.0 }) {
                let histories = [localState, remoteState] + [peerState].compactMap { $0 }
                for (value, version) in candidates where version.values.isEmpty && value != winner.0 {
                    // A legacy writer can change a field without advancing its
                    // clock. Empty does not prove "older" when the value differs.
                    let hash = try hashOf(value)
                    guard histories.allSatisfy({ history in
                        guard let fields = history.metadata, !fields[keyPath: clock].values.isEmpty else { return true }
                        return fields[keyPath: original] == hash
                    }) else {
                        throw SyncBlockedError("封面或目录存在无法自动合并的修改，已保留两端文稿", preservesBranch: true)
                    }
                }
                return winner.0
            }
            if candidates.allSatisfy({ $0.1.values.isEmpty }) {
                if let base {
                    let edits = candidates.map { $0.0 }.filter { $0 != base[keyPath: field] }
                    if let first = edits.first, edits.allSatisfy({ $0 == first }) { return first }
                }
                if third == nil && localUnchanged { return theirs }
            }
            throw SyncBlockedError("封面或目录存在无法自动合并的修改，已保留两端文稿", preservesBranch: true)
        }
        return Self(cover: try resolve(\.cover, \.cover, \.initialCover, hashOf: DocumentMetadataClocks.fingerprint),
                    outline: try resolve(\.outline, \.outline, \.initialOutline, hashOf: DocumentMetadataClocks.outlineFingerprint))
    }

    private init(cover: UUID?, outline: NotebookContents?) {
        self.cover = cover
        self.outline = outline
    }
}

extension SyncPageState {
    /// Geometry and the objects it transforms must travel together. Never
    /// overlay ink from an older coordinate system onto a rotated sheet.
    func resolvedDescriptor(_ pages: [CommittedPage], unchangedDisk: Bool) throws -> NotePage {
        guard let first = pages.first?.page else { throw NativePackage.invalid }
        if unchangedDisk || pages.allSatisfy({ $0.page == first }) { return first }
        guard let chosen = geometry.display, pages.contains(where: { $0.page == chosen }),
              geometry.candidates.allSatisfy({ $0.value == chosen }) else {
            throw SyncBlockedError("页面几何不同且暂时无法安全合并，已保留本机与原文稿", preservesBranch: true)
        }
        return chosen
    }
}

extension SyncPageState {
    func transformedPage(_ descriptor: NotePage, branches: [(CommittedPage?, SyncPageState?)],
                         unchangedDisk: Bool) throws -> Int {
        if unchangedDisk, branches[0].0?.page == descriptor { return 0 }
        for (index, branch) in branches.enumerated() where branch.0?.page == descriptor {
            guard let winner = branch.1, winner.geometry.display == descriptor else { continue }
            // A geometry edit must have observed the content from the losing
            // coordinate system. Reject concurrent ink instead of dropping it.
            let observed = branches.allSatisfy { other in
                guard let row = other.0, row != branch.0 else { return true }
                guard let history = other.1, !history.content.candidates.isEmpty else { return false }
                return history.content.candidates.allSatisfy { winner.geometry.context.contains($0.dot) }
            }
            if observed { return index }
        }
        throw SyncBlockedError("页面几何不同且暂时无法安全合并，已保留本机与原文稿", preservesBranch: true)
    }
}
