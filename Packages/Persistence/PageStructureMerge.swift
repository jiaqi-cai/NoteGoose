// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import Foundation

// Causal history and concurrent candidates for the v16 pageStructure archive.
struct SyncDot: Codable, Hashable, Comparable {
    var replica: String
    var seq: Int
    static func < (lhs: SyncDot, rhs: SyncDot) -> Bool {
        lhs.replica == rhs.replica ? lhs.seq < rhs.seq : lhs.replica < rhs.replica
    }
}

struct SyncVersionVector: Codable, Equatable {
    var values: [String: Int]
    init(_ values: [String: Int] = [:]) { self.values = values }
    subscript(_ replica: String) -> Int {
        get { values[replica] ?? 0 }
        set { values[replica] = newValue }
    }
    mutating func bump(_ replica: String) -> Int {
        let next = self[replica] + 1
        self[replica] = next
        return next
    }
    func contains(_ dot: SyncDot) -> Bool { self[dot.replica] >= dot.seq }
    static func joined(_ a: SyncVersionVector, _ b: SyncVersionVector) -> SyncVersionVector {
        var result = a
        for (replica, seq) in b.values { result[replica] = max(result[replica], seq) }
        return result
    }
}

struct SyncCandidate<Value: Codable & Equatable>: Codable, Equatable {
    var dot: SyncDot
    var value: Value
}

struct SyncRegister<Value: Codable & Equatable>: Codable, Equatable {
    var candidates: [SyncCandidate<Value>]
    var context: SyncVersionVector

    init(candidates: [SyncCandidate<Value>] = [], context: SyncVersionVector = SyncVersionVector()) {
        self.candidates = candidates
        self.context = context
    }

    var display: Value? {
        candidates.max { $0.dot < $1.dot }?.value
    }

    mutating func write(_ value: Value, dot: SyncDot, context: SyncVersionVector) {
        candidates = [SyncCandidate(dot: dot, value: value)]
        self.context = context
    }

    func merged(with other: SyncRegister<Value>) -> SyncRegister<Value> {
        var result: [SyncCandidate<Value>] = []
        func append(_ candidate: SyncCandidate<Value>, from otherSide: Bool) {
            if let existing = result.first(where: { $0.dot == candidate.dot }) {
                if existing.value != candidate.value,
                   Self.stableKey(candidate.value) < Self.stableKey(existing.value) {
                    result.removeAll { $0.dot == candidate.dot }
                    result.append(candidate)
                }
                return
            }
            if otherSide {
                if context.contains(candidate.dot) && !candidates.contains(where: { $0.dot == candidate.dot }) { return }
            } else {
                if other.context.contains(candidate.dot) && !other.candidates.contains(where: { $0.dot == candidate.dot }) { return }
            }
            result.append(candidate)
        }
        for candidate in candidates { append(candidate, from: false) }
        for candidate in other.candidates { append(candidate, from: true) }
        return SyncRegister(candidates: result.sorted { $0.dot < $1.dot },
                            context: SyncVersionVector.joined(context, other.context))
    }

    private static func stableKey(_ value: Value) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? String(describing: value)
    }
}

enum SyncVisibility: String, Codable {
    case live
    case deleted
}

struct SyncOrderKey: Codable, Equatable, Comparable {
    var fraction: [Int]
    var path: [String]

    init(fraction: [Int], path: [String] = []) {
        self.fraction = fraction
        self.path = path
    }

    static func < (lhs: SyncOrderKey, rhs: SyncOrderKey) -> Bool {
        let shared = min(lhs.fraction.count, rhs.fraction.count)
        for i in 0..<shared where lhs.fraction[i] != rhs.fraction[i] {
            return lhs.fraction[i] < rhs.fraction[i]
        }
        if lhs.fraction.count != rhs.fraction.count {
            return lhs.fraction.count < rhs.fraction.count
        }
        let sharedPath = min(lhs.path.count, rhs.path.count)
        for i in 0..<sharedPath where lhs.path[i] != rhs.path[i] {
            return lhs.path[i] < rhs.path[i]
        }
        return lhs.path.count < rhs.path.count
    }

    var canonical: String {
        fraction.map(String.init).joined() + "/" + path.joined(separator: "/")
    }

    static func between(_ left: SyncOrderKey?, _ right: SyncOrderKey?, id: String) -> SyncOrderKey {
        switch (left, right) {
        case (nil, nil): return SyncOrderKey(fraction: [5], path: [id])
        case (nil, let right?): return SyncOrderKey(fraction: betweenFraction([0], right.fraction), path: [id])
        case (let left?, nil): return SyncOrderKey(fraction: left.fraction + [5], path: [id])
        case (let left?, let right?):
            if left.fraction != right.fraction {
                return SyncOrderKey(fraction: betweenFraction(left.fraction, right.fraction), path: [id])
            }
            return SyncOrderKey(fraction: left.fraction, path: pathBetween(left.path, right.path, id: id))
        }
    }

    private static func pathBetween(_ left: [String], _ right: [String], id: String) -> [String] {
        var index = 0
        while index < left.count && index < right.count && left[index] == right[index] { index += 1 }
        if index == left.count {
            if index == right.count { return left + [id] }
            if right[index] > "" { return left + ["", id] }
            if index + 1 < right.count {
                return left + [""] + pathBetween([], Array(right[(index + 1)...]), id: id)
            }
            return left + ["", id]
        }
        return left + [id]
    }

    private static func betweenFraction(_ a: [Int], _ b: [Int]) -> [Int] {
        var index = 0
        while index < a.count && index < b.count && a[index] == b[index] { index += 1 }
        if index == a.count {
            let next = b[index]
            if next > 1 { return a + [next / 2] }
            if next == 1 { return a + [0, 5] }
            return a + [0] + betweenEmptyPrefix(Array(b[(index + 1)...]))
        }
        let da = a[index], db = b[index]
        if db - da >= 2 { return Array(a[0..<index]) + [(da + db) / 2] }
        return a + [5]
    }

    private static func betweenEmptyPrefix(_ rest: [Int]) -> [Int] {
        if rest.isEmpty { return [5] }
        let next = rest[0]
        if next > 1 { return [next / 2] }
        if next == 1 { return [0, 5] }
        return [0] + betweenEmptyPrefix(Array(rest.dropFirst()))
    }
}

struct SyncPageState: Codable, Equatable {
    var visibility: SyncRegister<SyncVisibility>
    var geometry: SyncRegister<NotePage>
    var content: SyncRegister<String>
    var order: SyncRegister<SyncOrderKey>
    var receivedContent: SyncRegister<String>

    init(visibility: SyncRegister<SyncVisibility> = SyncRegister(),
         geometry: SyncRegister<NotePage> = SyncRegister(),
         content: SyncRegister<String> = SyncRegister(),
         order: SyncRegister<SyncOrderKey> = SyncRegister(),
         receivedContent: SyncRegister<String> = SyncRegister()) {
        self.visibility = visibility
        self.geometry = geometry
        self.content = content
        self.order = order
        self.receivedContent = receivedContent
    }

    var isLive: Bool { visibility.candidates.contains { $0.value == .live } }
    var hasDeleteHistory: Bool { visibility.candidates.contains { $0.value == .deleted } }

    func merged(with other: SyncPageState) -> SyncPageState {
        SyncPageState(visibility: visibility.merged(with: other.visibility),
                      geometry: geometry.merged(with: other.geometry),
                      content: content.merged(with: other.content),
                      order: order.merged(with: other.order),
                      receivedContent: receivedContent.merged(with: other.receivedContent))
    }
}

struct SyncDocumentState: Codable, Equatable {
    var document: UUID
    var clock: SyncVersionVector
    var pages: [String: SyncPageState]
    var tombstones: [String: StructureTombstone]
    var metadata: DocumentMetadataClocks? = nil

    var legacyTransferDot: SyncDot { SyncDot(replica: "!transfer:\(document.uuidString)", seq: 1) }

    init(document: UUID, clock: SyncVersionVector = SyncVersionVector(),
         pages: [String: SyncPageState] = [:], tombstones: [String: StructureTombstone] = [:]) {
        self.document = document
        self.clock = clock
        self.pages = pages
        self.tombstones = tombstones
    }

    func merged(with other: SyncDocumentState) -> SyncDocumentState {
        var result = self
        result.clock = SyncVersionVector.joined(clock, other.clock)
        for (key, page) in other.pages {
            result.pages[key] = result.pages[key]?.merged(with: page) ?? page
        }
        for (key, tombstone) in other.tombstones {
            if let current = result.tombstones[key], current.precedes(tombstone) == false { continue }
            result.tombstones[key] = tombstone
        }
        result.metadata = DocumentMetadataClocks.join(metadata, other.metadata)
        return result
    }

    func mergingForPublication(with other: SyncDocumentState) throws -> SyncDocumentState {
        guard document == other.document else { throw SyncBlockedError("页面同步历史所属文稿不一致") }
        // A synthetic baseline cannot establish concurrency with a real
        // deletion. An observed deletion, on the other hand, wins normally.
        let repaired = legacyTransferDot
        if clock.contains(repaired) || other.clock.contains(repaired) {
            for (key, page) in pages {
                guard let peer = other.pages[key] else { continue }
                if page.hasDeleteHistory && !page.visibility.context.contains(repaired) &&
                    peer.visibility.candidates.contains(where: { $0.dot == repaired }) ||
                    peer.hasDeleteHistory && !peer.visibility.context.contains(repaired) &&
                    page.visibility.candidates.contains(where: { $0.dot == repaired }) {
                    throw SyncBlockedError("旧版搬页记录与删除历史冲突，已保留两端文稿", preservesBranch: true)
                }
            }
        }
        for (key, incoming) in other.tombstones {
            guard let current = tombstones[key], current != incoming else { continue }
            // Two independent deletions can have different recovery payloads.
            // v16 stores just one copy per page. Keep both original branches
            // intact until a choice can be made without discarding resources.
            if !current.deletedAtClock.isLater(than: incoming.deletedAtClock),
               !incoming.deletedAtClock.isLater(than: current.deletedAtClock),
               current.recovery != incoming.recovery || Set(current.resources) != Set(incoming.resources) {
                throw SyncBlockedError("同一页的删除恢复记录存在冲突，已保留两端文稿", preservesBranch: true)
            }
        }
        return merged(with: other)
    }

    var validationProblems: [String] {
        var problems = [String]()
        if clock.values.isEmpty { problems.append("empty-clock") }
        for (key, page) in pages where page.visibility.candidates.isEmpty {
            problems.append("empty-visibility:\(key)")
        }
        for (key, page) in pages where page.geometry.candidates.isEmpty || page.content.candidates.isEmpty || page.order.candidates.isEmpty {
            problems.append("incomplete-page:\(key)")
        }
        return problems
    }
}

private extension StructureClock {
    func isLater(than other: StructureClock) -> Bool {
        other.values.allSatisfy { self[$0.key] >= $0.value } &&
            values.contains { $0.value > other[$0.key] }
    }
}

private extension StructureTombstone {
    // Lexicographic vector order extends causal order. Use local revision
    // only to break a tie between equivalent recovery copies.
    func precedes(_ other: StructureTombstone) -> Bool {
        let replicas = Set(deletedAtClock.values.keys).union(other.deletedAtClock.values.keys)
        for replica in replicas.sorted() {
            let a = deletedAtClock[replica], b = other.deletedAtClock[replica]
            if a != b { return a < b }
        }
        if deletedAtRevision != other.deletedAtRevision { return deletedAtRevision < other.deletedAtRevision }
        if order != other.order { return order < other.order }
        return contentHash < other.contentHash
    }
}
