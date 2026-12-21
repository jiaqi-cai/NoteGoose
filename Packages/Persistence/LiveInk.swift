// SPDX-License-Identifier: MPL-2.0
import Foundation
import CryptoKit
import CSQLite
import DocumentCore
import NativeDocumentIO
import NativeDocumentReader
import OSLog

// One register per original stroke. A partial erasure replaces the complete
// family of fragments in that register. A whole erasure leaves a tombstone.
// The file revision is never used to choose between competing stroke values.
struct InkStamp: Codable, Equatable, Sendable {
    var position: Int
    var generation: Int
    var hash: Data
    var parent: Data?
    // Only a deliberate restore of an observed tombstone can supersede it.
    // Moving or recolouring a stale copy cannot advance this counter.
    var visibility: Int = 0
    // Hybrid logical time. Zero means a clock written before v15.
    var time: Int64 = 0

    func prefers(_ other:Self) -> Bool {
        if visibility != other.visibility { return visibility < other.visibility }
        if time != other.time { return time < other.time }
        if generation != other.generation { return generation < other.generation }
        if hash.isEmpty != other.hash.isEmpty { return other.hash.isEmpty }
        if hash != other.hash { return hash.lexicographicallyPrecedes(other.hash) }
        if position != other.position { return other.position < position }
        return (parent ?? Data()).lexicographicallyPrecedes(other.parent ?? Data())
    }

    func valid() -> Bool {
        (0...100_000_000).contains(visibility) && visibility <= generation && (visibility % 2 == 1) == hash.isEmpty &&
        (0...100_000_000).contains(position) && (0...100_000_000).contains(generation) && time >= 0 &&
        (hash.count == 32 || (hash.isEmpty && generation > 0)) &&
        (generation == 0 ? parent == nil : parent?.count == 32 || parent?.isEmpty == true)
    }
}

extension CommittedPage {
    /// Undo keeps slots for removed non-ink objects so they can return in
    /// place. Published pages and their layer clocks carry only ink slots and
    /// live non-ink objects; both sides must hash the same projection.
    var canonicalLayerOrder: [LayerRef] {
        let live = Set(images.map { LayerRef(.image,$0.id) } + shapes.map { LayerRef(.shape,$0.id) }
                       + textBoxes.map { LayerRef(.text,$0.id) })
        return layerOrder.filter { $0.kind == .ink || live.contains($0) }
    }

    var canonicalLockedRefs: [LayerRef] {
        let live = Set(images.map { LayerRef(.image,$0.id) } + shapes.map { LayerRef(.shape,$0.id) }
                       + textBoxes.map { LayerRef(.text,$0.id) })
        return (lockedRefs ?? []).filter { $0.kind == .ink || live.contains($0) }
    }
}

typealias PageClock = [UUID:InkStamp]
typealias InkClock = [UUID:PageClock]
typealias PageObjects = [String:InkStamp]
typealias ObjectClocks = [UUID:PageObjects]

// The v0.2 inline dictionary and v14 bare page registers predate hybrid time.
// Keep the modern decoder strict, including for the objects in a page archive.
private struct LegacyInkStamp: Decodable {
    let stamp: InkStamp
    private enum CodingKeys: String, CodingKey { case position, generation, hash, parent, visibility, time }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        stamp = InkStamp(position: try fields.decode(Int.self, forKey: .position),
                         generation: try fields.decode(Int.self, forKey: .generation),
                         hash: try fields.decode(Data.self, forKey: .hash),
                         parent: try fields.decodeIfPresent(Data.self, forKey: .parent),
                         visibility: try fields.decode(Int.self, forKey: .visibility),
                         time: fields.contains(.time) ? try fields.decode(Int64.self, forKey: .time) : 0)
    }
}

struct PageClocks: Codable {
    var strokes: PageClock
    var objects: PageObjects
}

struct DecodedClocks {
    var strokes: InkClock
    var objects: ObjectClocks
    var legacyPages: Set<UUID> = []
}

struct CloudVersion {
    let state:NotebookFilePackage.State
    let url:URL
    let rows:[UUID:CommittedPage]
    /// Per-page clock blobs, or nil when the file only has the v0.2 single blob.
    let clocks:[String:Data]?
    let structure: PageStructureArchive?
}

/// A decoded clock is split per page for publication. The private binding keeps
/// one compact envelope; only pages with merge history need a clock object.
struct ClockArchive {
    let pages:[String:Data]
    let binding:Data?
    let objects:ObjectClocks
}

private struct StructureMergePlan {
    let notebook: Notebook
    let mergedState: SyncDocumentState
    let replacements: [(CommittedPage, CommittedPage)]
    let insertions: [CommittedPage]
    let deletions: [UUID]
    let archive: ClockArchive
    let structureResources: [(kind: String, hash: String)]
    let changed: Set<UUID>
    let revision: Int
    let localRevision: Int
    let snapshot: PendingSnapshot
    let versions: [DocumentSnapshot]
}

private func rootID(_ stroke:Stroke) -> UUID { stroke.fragmentOf ?? stroke.id }

private struct InkValues {
    var clock:PageClock
    var groups:[UUID:[Stroke]]
    var rows:[Stroke] {
        groups.keys.sorted {
            let l = clock[$0]?.position ?? 0, r = clock[$1]?.position ?? 0
            return l != r ? l < r : $0.uuidString < $1.uuidString
        }.flatMap { groups[$0] ?? [] }
    }

    // Damage or an unsupported edit must fail closed. In particular, an absent
    // record is never a deletion. Only a tombstone can remove a known mark.
    mutating func join(_ next:Self, preserve:inout Bool) throws {
        for (id,other) in next.clock {
            if let here = clock[id] {
                if here == other { continue }
                if here.hash != other.hash {
                    guard here.generation != 0 || other.generation != 0 else { throw NativePackage.invalid }
                    if here.generation == other.generation ||
                        (here.prefers(other) && other.parent != here.hash) ||
                        (other.prefers(here) && here.parent != other.hash && other.generation > 0) {
                        preserve = true
                    }
                }
                if !here.prefers(other) { continue }
            }
            clock[id] = other
            groups[id] = next.groups[id]
        }
    }
}

extension NotebookStore {
    static func cloudPath(_ url:URL) -> String? {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard let start = path.firstIndex(where:{ $0 == "com~apple~CloudDocs" || $0 == "com.apple.CloudDocs" }),
              start+1 < path.count, url.pathExtension.lowercased() == "notegoose" else { return nil }
        #if os(iOS)
        let prefix = Array(path.prefix(start))
        guard prefix == ["/","private","var","mobile","Library","Mobile Documents"] ||
              prefix == ["/","var","mobile","Library","Mobile Documents"] else { return nil }
        #endif
        return path.dropFirst(start+1).joined(separator:"/").precomposedStringWithCanonicalMapping
    }

    private func fingerprint(_ family:[Stroke]) throws -> Data {
        guard let first = family.first else { return Data() }
        let key = rootID(first)
        if let cached = liveFingerprints[key], cached.0 == family { return cached.1 }
        let json = JSONEncoder()
        json.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        let bytes = try json.encode(family)
        let hash = Data(SHA256.hash(data:bytes))
        if liveFingerprintBytes + bytes.count > 8*1024*1024 {
            liveFingerprints.removeAll(); liveFingerprintBytes = 0
        }
        if bytes.count < 8*1024*1024 {
            liveFingerprints[key] = (family,hash)
            liveFingerprintBytes += bytes.count
        }
        return hash
    }

    private func values(_ strokes:[Stroke], prior:PageClock?, local:Bool, now: inout Int64) throws -> InkValues {
        var records = prior ?? [:]
        let groups = Dictionary(grouping:strokes,by:rootID)
        var next = (records.values.map(\.position).max() ?? -1) + 1
        var seen = Set<UUID>()
        for stroke in strokes {
            let id = rootID(stroke)
            guard seen.insert(id).inserted else { continue }
            let hash = try fingerprint(groups[id] ?? [])
            if let old = records[id] {
                if old.hash == hash { continue }
                guard local else { throw NativePackage.invalid }
                records[id] = InkStamp(position:old.position,generation:old.generation+1,hash:hash,parent:old.hash,
                                       visibility:old.visibility+(old.hash.isEmpty ? 1 : 0),time:try nextTime(&now))
            } else {
                guard local || prior == nil else { throw NativePackage.invalid }
                records[id] = InkStamp(position:next,generation:0,hash:hash,time:local ? try nextTime(&now) : 0)
                next += 1
            }
        }
        for (id,old) in records where groups[id] == nil && !old.hash.isEmpty {
            guard local else { throw NativePackage.invalid }
            records[id] = InkStamp(position:old.position,generation:old.generation+1,hash:Data(),parent:old.hash,
                                   visibility:old.visibility+1,time:try nextTime(&now))
        }
        guard records.values.allSatisfy({ $0.valid() }) else { throw NativePackage.invalid }
        let result = InkValues(clock:records,groups:groups)
        guard result.rows == strokes else { throw NativePackage.invalid }
        return result
    }

    /// Older initial publications carried no register for pre-existing ink.
    /// In that case a missing local family might be new on the other device,
    /// or it might be an erase that has not reached the file yet.
    private func recoverUnclockedDeletions(_ ink: inout InkValues, document: UUID, page: UUID,
                                           since revision: Int, incoming: [Stroke], peer: [Stroke],
                                           now: inout Int64) throws {
        var positions = [UUID: Int](), candidates = [UUID: UUID]()
        for mark in incoming + peer {
            let root = rootID(mark)
            if positions[root] == nil { positions[root] = positions.count }
            if ink.groups[root] == nil {
                candidates[mark.id] = root
                candidates[root] = root
            }
        }
        guard !candidates.isEmpty else { return }
        let removed = try removedInkFamilies(document: document, page: page, since: revision)
        // Slots survive erasure for undo. An existing slot proves we saw a
        // mark, but cannot by itself prove why it disappeared from this page.
        let uncertain = candidates.compactMap { removed.contains($0.value) ? nil : Value.text($0.key.uuidString) }
        for start in stride(from: 0, to: uncertain.count, by: 400) {
            let batch = Array(uncertain[start..<min(uncertain.count, start + 400)])
            let parameters = Array(repeating: "?", count: batch.count).joined(separator: ",")
            guard try db.query("SELECT 1 FROM stroke_order WHERE stroke IN (\(parameters)) LIMIT 1",
                               batch, read: { _ in true }).isEmpty else {
                throw SyncBlockedError("旧文稿缺少可核实的笔迹删除记录，已保留两端文稿", preservesBranch: true)
            }
        }
        let erased = Set(candidates.values).intersection(removed)
        guard !erased.isEmpty else { return }
        // Keep the original slots reserved so undo can restore the old paint
        // order. No prior clock is available to assert a parent fingerprint.
        let reserved = Set(erased.compactMap { positions[$0] })
        var position = 0
        for (id, _) in ink.clock.sorted(by: { $0.value.position < $1.value.position }) {
            while reserved.contains(position) { position += 1 }
            ink.clock[id]?.position = position
            position += 1
        }
        for id in erased {
            guard let slot = positions[id] else { throw NativePackage.invalid }
            ink.clock[id] = InkStamp(position: slot, generation: 1, hash: Data(), parent: Data(),
                                     visibility: 1, time: try nextTime(&now))
        }
    }

    // The two empty layer arrays are implicit before the first edit. Giving
    // them a fresh local timestamp could override a lock arriving from a peer.
    private static let emptyLayers: Data? = {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try? encoder.encode([LayerRef]())
    }()

    private func objectValues(_ objects:[String:Data], prior:PageObjects, local:Bool,
                              deleted:Set<String> = [], now: inout Int64) throws -> PageObjects {
        if prior.isEmpty, deleted.isEmpty, objects.count == 2, let empty = Self.emptyLayers,
           objects["order"] == empty, objects["locks"] == empty { return [:] }
        var records = prior
        for (key,data) in objects {
            let hash = Data(SHA256.hash(data:data))
            if let old = records[key] {
                if old.hash == hash { continue }
                if !local, key == "order" || key == "locks" {
                    // Earlier builds advanced the layer clock before removing
                    // undo-only non-ink slots from the published page. Treat
                    // the verified page value as a correction of that legacy
                    // register instead of rejecting the whole notebook.
                    records[key] = InkStamp(position:old.position,generation:old.generation,hash:hash,
                                            parent:old.parent,visibility:old.visibility,time:old.time)
                    continue
                }
                guard local else { throw NativePackage.invalid }
                records[key] = InkStamp(position:old.position,generation:old.generation+1,hash:hash,
                                        parent:old.hash,visibility:old.hash.isEmpty ? old.visibility+1 : old.visibility,
                                        time:try nextTime(&now))
            } else {
                guard local || prior.isEmpty else { throw NativePackage.invalid }
                records[key] = InkStamp(position:0,generation:0,hash:hash,
                                        time:local ? try nextTime(&now) : 0)
            }
        }
        for (key,old) in records where objects[key] == nil && !old.hash.isEmpty {
            guard local else { throw NativePackage.invalid }
            records[key] = InkStamp(position:old.position,generation:old.generation+1,hash:Data(),
                                    parent:old.hash,visibility:old.visibility+1,time:try nextTime(&now))
        }
        for key in deleted where objects[key] == nil && records[key] == nil {
            let old = records[key]
            records[key] = InkStamp(position:old?.position ?? 0,generation:(old?.generation ?? 0)+1,
                                    hash:Data(),parent:old?.hash ?? Data(),visibility:(old?.visibility ?? 0)+1,
                                    time:try nextTime(&now))
        }
        guard records.values.allSatisfy({ $0.valid() }) else { throw NativePackage.invalid }
        return records
    }

    private func joinObjects(_ next:PageObjects, into clock: inout PageObjects, preserve: inout Bool) throws {
        for (key,other) in next {
            if let here = clock[key] {
                if here == other { continue }
                if here.hash != other.hash {
                    if here.generation == other.generation ||
                        (here.prefers(other) && other.parent != here.hash) ||
                        (other.prefers(here) && here.parent != other.hash && other.generation > 0) {
                        preserve = true
                    }
                }
                if !here.prefers(other) { continue }
            }
            clock[key] = other
        }
    }

    private func objectKey(_ ref:LayerRef) -> String? {
        switch ref.kind {
        case .image: return "image:"+ref.id.uuidString
        case .shape: return "shape:"+ref.id.uuidString
        case .text: return "text:"+ref.id.uuidString
        case .ink: return nil
        }
    }

    private func locallyDeletedObjects(_ doc:UUID, page:UUID, since:Int) throws -> Set<String> {
        Set(try deletedObjects(document:doc,page:page,since:since).compactMap { objectKey($0) })
    }

    private func pageObjects(_ page:CommittedPage) throws -> [String:Data] {
        var objects = [String:Data]()
        for image in page.images { objects["image:"+image.id.uuidString] = try encoder.encode(image) }
        for shape in page.shapes { objects["shape:"+shape.id.uuidString] = try encoder.encode(shape) }
        for box in page.textBoxes { objects["text:"+box.id.uuidString] = try encoder.encode(box) }
        objects["order"] = try encoder.encode(page.canonicalLayerOrder)
        let locks = page.canonicalLockedRefs.sorted {
            $0.kind.rawValue == $1.kind.rawValue ? $0.id.uuidString < $1.id.uuidString : $0.kind.rawValue < $1.kind.rawValue
        }
        objects["locks"] = try encoder.encode(locks)
        return objects
    }

    private func audioObjects(_ clips:[DocumentAudio], _ cues:[AudioCue]) throws -> [String:Data] {
        var objects = [String:Data]()
        for clip in clips { objects["clip:"+clip.id.uuidString] = try encoder.encode(clip) }
        for cue in cues { objects["cue:"+cue.id.uuidString] = try encoder.encode(cue) }
        return objects
    }

    // Initial publications can contain audio without an audio clock. Include
    // those values before applying local deletions so older copies cannot
    // bring back a removed clip or cue.
    private func updatedAudioClock(from manifest: NativePackage.Manifest, prior: PageObjects?,
                                   clips: [DocumentAudio], cues: [AudioCue], now: inout Int64) throws -> PageObjects {
        let previous = try objectValues(audioObjects(manifest.audio ?? [], manifest.cues ?? []),
                                        prior: prior ?? [:], local: false, now: &now)
        return try objectValues(audioObjects(clips, cues), prior: previous, local: true, now: &now)
    }

    private func mergedAudio(_ content:[String:Data]) throws -> ([DocumentAudio],[AudioCue]) {
        var clips = [DocumentAudio](), cues = [AudioCue]()
        for (key,data) in content {
            if key.hasPrefix("clip:") { clips.append(try decoder.decode(DocumentAudio.self,from:data)) }
            else if key.hasPrefix("cue:") { cues.append(try decoder.decode(AudioCue.self,from:data)) }
            else { throw NativePackage.invalid }
        }
        let clipIDs = Set(clips.map(\.id))
        guard cues.allSatisfy({ clipIDs.contains($0.time.clip) }), Set(clips.map(\.id)).count == clips.count,
              Set(cues.map(\.id)).count == cues.count else { throw NativePackage.invalid }
        clips.sort { $0.id.uuidString < $1.id.uuidString }
        cues.sort { $0.id.uuidString < $1.id.uuidString }
        return (clips, cues)
    }

    private func installAudio(_ clips: [DocumentAudio], _ cues: [AudioCue], in id: UUID) throws {
        try db.run("DELETE FROM audio_cues WHERE clip IN (SELECT id FROM doc_audio WHERE doc=?)",[.text(id.uuidString)])
        try db.run("DELETE FROM doc_audio WHERE doc=?",[.text(id.uuidString)])
        for clip in clips {
            try db.run("INSERT OR IGNORE INTO audio_resources(hash) VALUES(?)",[.text(clip.resource.hash)])
            try db.run("INSERT INTO doc_audio(id,doc,hash,payload) VALUES(?,?,?,?)",
                       [.text(clip.id.uuidString),.text(id.uuidString),.text(clip.resource.hash),.blob(try encoder.encode(clip))])
        }
        for cue in cues {
            try db.run("INSERT INTO audio_cues(id,clip,offsetMS,payload) VALUES(?,?,?,?)",
                       [.text(cue.id.uuidString),.text(cue.time.clip.uuidString),.int(Int64(cue.time.offsetMS)),.blob(try encoder.encode(cue))])
        }
    }

    /// Copy only validated, immutable assets. Database rows that reference
    /// them are installed together with the page and its pending receipt.
    private func prepareResource(_ hash: String, at local: URL, sources: [URL]) throws {
        guard NativePackage.validHash(hash) else { throw NativePackage.invalid }
        let fm = FileManager.default
        if fm.fileExists(atPath: local.path) { return }
        try fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        for source in sources {
            let file = try NotebookFilePackage.objects(source).appendingPathComponent(hash)
            guard fm.fileExists(atPath: file.path) else { continue }
            let temp = local.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".import")
            defer { try? fm.removeItem(at: temp) }
            try fm.copyItem(at: file, to: temp)
            guard try Self.hash(temp) == hash else { throw NativePackage.invalid }
            try fm.moveItem(at: temp, to: local)
            return
        }
        throw NativePackage.invalid
    }

    private func mergeObjectMap(local:[String:Data], remote:[String:Data], peer:[String:Data]?,
                                prior:PageObjects, remoteClock:PageObjects, peerClock:PageObjects,
                                deleted:Set<String> = [], now: inout Int64) throws -> (content:[String:Data],clock:PageObjects,preserve:Bool) {
        var merged = try objectValues(local,prior:prior,local:true,deleted:deleted,now:&now)
        let remoteValues = try objectValues(remote,prior:remoteClock,local:false,now:&now)
        var preserve = false
        try joinObjects(remoteValues,into:&merged,preserve:&preserve)
        if let peer {
            let peerValues = try objectValues(peer,prior:peerClock,local:false,now:&now)
            try joinObjects(peerValues,into:&merged,preserve:&preserve)
        }
        var content = [String:Data]()
        var sources = [local,remote]
        if let peer { sources.append(peer) }
        for (key,stamp) in merged {
            if stamp.hash.isEmpty { continue }
            guard let data = sources.compactMap({ $0[key] }).first(where:{ Data(SHA256.hash(data:$0)) == stamp.hash }) else {
                throw NativePackage.invalid
            }
            content[key] = data
        }
        return (content,merged,preserve)
    }

    private func mergedPage(_ here:CommittedPage, strokes:[Stroke], objects:[String:Data], descriptor: NotePage? = nil) throws -> CommittedPage {
        var images = [PageImage](), shapes = [PageShape](), texts = [TextBox]()
        var order = here.layerOrder, locks = here.lockedRefs ?? []
        for (key,data) in objects {
            if key == "order" {
                order = try decoder.decode([LayerRef].self,from:data)
            } else if key == "locks" {
                locks = Set(try decoder.decode([LayerRef].self,from:data))
            } else if key.hasPrefix("image:") {
                images.append(try decoder.decode(PageImage.self,from:data))
            } else if key.hasPrefix("shape:") {
                shapes.append(try decoder.decode(PageShape.self,from:data))
            } else if key.hasPrefix("text:") {
                texts.append(try decoder.decode(TextBox.self,from:data))
            } else {
                throw NativePackage.invalid
            }
        }
        images.sort { $0.id.uuidString < $1.id.uuidString }
        shapes.sort { $0.id.uuidString < $1.id.uuidString }
        texts.sort { $0.id.uuidString < $1.id.uuidString }
        var live = Set(images.map { LayerRef(.image,$0.id) })
        live.formUnion(shapes.map { LayerRef(.shape,$0.id) })
        live.formUnion(texts.map { LayerRef(.text,$0.id) })
        order = order.filter { $0.kind == .ink || live.contains($0) }
        locks = locks.filter { $0.kind == .ink || live.contains($0) }
        return CommittedPage(page:descriptor ?? here.page,strokes:strokes,textBoxes:texts,images:images,shapes:shapes,
                             layerOrder:order,lockedRefs:locks)
    }

    static let clockMagic = Data("NGCLK2\u{0}".utf8)
    static let audioClockPage = NativePackage.audioClockPage

    private func nextTime(_ current: inout Int64) throws -> Int64 {
        guard current < Int64.max else { throw SyncBlockedError("笔迹同步时钟已达上限，已保留两端文稿") }
        let wall = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        current = max(wall, current + 1)
        return current
    }

    private func decodeClockPages(_ pages:[String:Data], note:Notebook, version:Int? = nil) throws -> DecodedClocks {
        var strokes = InkClock(), objects = ObjectClocks()
        var legacyPages = Set<UUID>()
        let ids = Set(note.pages.map(\.id)).union([Self.audioClockPage])
        for (key,data) in pages {
            guard let id = UUID(uuidString:key), ids.contains(id), !data.isEmpty,
                  data.count <= NativePackage.maxPage else { throw NativePackage.invalid }
            let page:PageClocks
            do {
                page = try decoder.decode(PageClocks.self,from:data)
            } catch DecodingError.typeMismatch(_, let context)
                where context.codingPath.isEmpty && (version == nil || version == 14) {
                // Private bindings have no manifest version. Only a bare array
                // can enter this path, never a malformed field in an archive.
                let legacy = try decoder.decode([UUID: LegacyInkStamp].self, from: data)
                page = PageClocks(strokes:legacy.mapValues(\.stamp),objects:[:])
                legacyPages.insert(id)
            }
            guard page.strokes.values.allSatisfy({ $0.valid() }),
                  page.objects.values.allSatisfy({ $0.valid() }) else { throw NativePackage.invalid }
            if !page.strokes.isEmpty { strokes[id] = page.strokes }
            if !page.objects.isEmpty { objects[id] = page.objects }
        }
        return DecodedClocks(strokes:strokes,objects:objects,legacyPages:legacyPages)
    }

    func bindingClockPages(_ bytes: Data?) throws -> [String: Data]? {
        guard let bytes, bytes.starts(with: Self.clockMagic) else { return nil }
        let body = Data(bytes.dropFirst(Self.clockMagic.count))
        guard body.count <= NativePackage.maxPage else { throw NativePackage.invalid }
        return try decoder.decode([String: Data].self, from: body)
    }

    func decodeClock(_ bytes:Data?, note:Notebook) throws -> DecodedClocks {
        guard let bytes else { return DecodedClocks(strokes:[:],objects:[:]) }
        if let pages = try bindingClockPages(bytes) { return try decodeClockPages(pages, note: note) }
        return try decodeInlineClock(bytes, note: note, legacy: true)
    }

    private func decodeInlineClock(_ bytes:Data, note:Notebook, legacy:Bool) throws -> DecodedClocks {
        guard bytes.count <= NativePackage.maxPage else { throw NativePackage.invalid }
        let clock: InkClock
        if legacy {
            let old = try decoder.decode([UUID: [UUID: LegacyInkStamp]].self, from: bytes)
            clock = old.mapValues { $0.mapValues(\.stamp) }
        } else {
            clock = try decoder.decode(InkClock.self,from:bytes)
        }
        guard Set(clock.keys).isSubset(of:Set(note.pages.map(\.id))),
              clock.values.allSatisfy({ $0.values.allSatisfy { $0.valid() } }) else { throw NativePackage.invalid }
        return DecodedClocks(strokes:clock,objects:[:])
    }

    // Older writers assigned distinct times even to untouched pages. Only
    // discard the original empty pair. A later return to an empty value, a
    // deleted object, or an erased stroke still carries merge history.
    private static func compactObjects(_ objects: ObjectClocks, ink: InkClock) -> ObjectClocks {
        let emptyHash = emptyLayers.map { Data(SHA256.hash(data: $0)) }
        return objects.filter { page, stamps in
            guard !stamps.isEmpty else { return false }
            guard page != audioClockPage, ink[page]?.isEmpty != false, stamps.count == 2,
                  let order = stamps["order"], let locks = stamps["locks"], let emptyHash else { return true }
            return [order, locks].contains {
                $0 != InkStamp(position: 0, generation: 0, hash: emptyHash, time: $0.time)
            }
        }
    }

    func encodeClock(_ clock:InkClock, objects:ObjectClocks = [:],
                     reusing blobs: [String: Data]? = nil, decoded: DecodedClocks? = nil) throws -> ClockArchive {
        let objects = Self.compactObjects(objects, ink: clock)
        var pages = [String:Data]()
        var pageIDs = Set(clock.keys).union(objects.keys)
        pageIDs.remove(Self.audioClockPage)
        for page in pageIDs {
            let archive = PageClocks(strokes:clock[page] ?? [:],objects:objects[page] ?? [:])
            guard !archive.strokes.isEmpty || !archive.objects.isEmpty else { continue }
            // UUID-keyed dictionaries encode as arrays. Retain the exact bytes
            // for equal clocks rather than changing a hash on every restart.
            if let data = blobs?[page.uuidString], let decoded, !decoded.legacyPages.contains(page),
               decoded.strokes[page] ?? [:] == archive.strokes,
               decoded.objects[page] ?? [:] == archive.objects {
                pages[page.uuidString] = data
                continue
            }
            let data = try encoder.encode(archive)
            guard data.count <= NativePackage.maxPage else { throw NativePackage.invalid }
            pages[page.uuidString] = data
        }
        if let audio = objects[Self.audioClockPage], !audio.isEmpty {
            let data = try encoder.encode(PageClocks(strokes:[:],objects:audio))
            guard data.count <= NativePackage.maxPage else { throw NativePackage.invalid }
            pages[Self.audioClockPage.uuidString] = data
        }
        guard !pages.isEmpty else { return ClockArchive(pages:[:],binding:nil,objects:objects) }
        let binding = Self.clockMagic + (try encoder.encode(pages))
        return ClockArchive(pages:pages,binding:binding,objects:objects)
    }

    /// Never turn a missing or damaged per-page clock into a legacy merge.
    private func decodeManifestClock(_ manifest: NativePackage.Manifest, clocks: [String: Data]?) throws -> DecodedClocks {
        if manifest.pageInkClocks != nil {
            guard let clocks else { throw NativePackage.invalid }
            return try decodeClockPages(clocks, note: manifest.document, version: manifest.version)
        }
        guard let inline = manifest.inkClock else { return DecodedClocks(strokes:[:],objects:[:]) }
        return try decodeInlineClock(inline, note: manifest.document, legacy: manifest.version < 14)
    }

    /// Only bind a history whose objects and registers have both been verified.
    func bindingClock(for manifest:NativePackage.Manifest, in folder:URL?) throws -> Data? {
        guard manifest.pageInkClocks != nil else {
            _ = try decodeManifestClock(manifest, clocks: nil)
            return manifest.inkClock
        }
        guard let folder, let clocks = try NotebookFilePackage.readClocks(manifest, in: folder) else {
            throw NativePackage.invalid
        }
        _ = try decodeManifestClock(manifest, clocks: clocks)
        return Self.clockMagic + (try encoder.encode(clocks))
    }

    // A system conflict may never become the current item. Inspect it under a
    // separate read coordination, then revalidate the current item under write
    // coordination. Never edit the conflict URL or synthesize another writer.
    func mergeCloudVersion(_ url:URL, into id:UUID) throws -> Set<UUID> {
        guard let binding = try link(id),let target = try externalWorkingFile(for:id),
              Self.cloudPath(target) != nil else { throw NativePackage.invalid }
        let version = try Self.readSelectedFile(url) { source -> CloudVersion in
            let state = try NotebookFilePackage.read(source)
            guard state.manifest.document.id == id, state.manifest.fileWriter != nil,
                  state.manifest.entries.allSatisfy({ $0.kind == .pdf || $0.kind == .page || $0.kind == .image || $0.kind == .audio }) else { throw NativePackage.invalid }
            try NotebookFilePackage.verifyObjects(state,in:source)
            let entries = state.manifest.entries.filter { $0.kind == .page }
            let note = state.manifest.document
            guard entries.map(\.key) == note.pages.map({ $0.id.uuidString }) else { throw NativePackage.invalid }
            let dir = try NotebookFilePackage.objects(source)
            var validator = try DocumentValidation(note,images:[:],requireImageResources:false)
            var rows = [UUID:CommittedPage]()
            for (page,entry) in zip(note.pages,entries) {
                let row = try readPage(entry,directory:dir)
                guard row.page == page,state.manifest.supportsColors(of:row),
                      state.manifest.version >= 2 || !row.hasRotatedObjects else { throw NativePackage.invalid }
                try validator.validate(row)
                rows[page.id] = row
            }
            guard try NotebookFilePackage.verifiedDigest(source) == state.digest else { throw NativePackage.invalid }
            let clocks = try NotebookFilePackage.readClocks(state.manifest,in:source)
            let structure = try Self.readStructure(state.manifest, in: source)
            return CloudVersion(state:state,url:source,rows:rows,clocks:clocks,structure:structure)
        }
        return try recordingSyncBlock(id, binding: binding) {
            guard let result = try reconcileCloud(id,at:target,binding:binding,peer:version) else { throw NativePackage.invalid }
            return result
        }
    }

    // Synthetic packages let tests exercise the full retry without creating
    // system versions or depending on an iCloud account.
    @TaskLocal static var additionalConflictVersions: [URL] = []

    func reconcileVersions(_ id:UUID, at url:URL, retrying binding: FileLink) throws -> Set<UUID> {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var pages = Set<UUID>()
        var incomplete = false
        let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at:url) ?? []
        var candidates: [(URL, NSFileVersion?)] = versions.map { ($0.url, $0) }
        candidates += Self.additionalConflictVersions.map { ($0, nil) }
        for (source, version) in candidates {
            guard source != url else { continue }
            if let version, !version.isConflict || version.isResolved { continue }
            // Unsupported branches stay visible to Files. Only acknowledge
            // a version after both the SQL commit and the binding succeeded.
            do {
                let merged = try mergeCloudVersion(source,into:id)
                pages.formUnion(merged)
                if let version, version.isConflict && !version.isResolved { version.isResolved = true }
            } catch let blocked as SyncBlockedError {
                throw blocked
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // An incompletely transferred conflict remains unresolved.
                if try hasPending(for: id) { throw error }
                incomplete = true
            }
        }
        if let reason = binding.blocked, Self.cloudPath(url) != nil {
            // A failed read is not evidence that a previous conflict is gone.
            // A later complete scan, including an empty one, can release it.
            guard !incomplete else { throw SyncBlockedError(reason) }
            try clearVersionPause(id, after: binding)
        }
        return pages
    }

    /// A populated first package must identify its original stroke families
    /// before another replica can observe them and publish a competing edit.
    func initialInkClock(_ snapshot: DocumentSnapshot) throws -> ClockArchive? {
        var clock = InkClock(), now: Int64 = 0
        for page in snapshot.pages where !page.strokes.isEmpty {
            try Task.checkCancellation()
            clock[page.page.id] = try values(page.strokes, prior: nil, local: true, now: &now).clock
        }
        return clock.isEmpty ? nil : try encodeClock(clock)
    }

    func clockForFullSave(_ snapshot:DocumentSnapshot, from old:NotebookFilePackage.State, link:FileLink) throws -> ClockArchive? {
        guard link.external == true, old.manifest.document.id == snapshot.document.id else { return nil }
        let bytes = link.inkClock ?? old.manifest.inkClock
        guard bytes != nil || old.manifest.audio?.isEmpty == false || !snapshot.audio.isEmpty else { return nil }
        let decoded = try decodeClock(bytes,note:old.manifest.document)
        var now = max(decoded.strokes.values.flatMap(\.values).map(\.time).max() ?? 0,
                      decoded.objects.values.flatMap(\.values).map(\.time).max() ?? 0)
        var strokes = InkClock(), objects = ObjectClocks()
        for page in snapshot.pages {
            let next = try values(page.strokes,prior:decoded.strokes[page.page.id] ?? [:],local:true,now:&now)
            if !next.clock.isEmpty { strokes[page.page.id] = next.clock }
            let nextObjects = try objectValues(try pageObjects(page),prior:decoded.objects[page.page.id] ?? [:],local:true,now:&now)
            if !nextObjects.isEmpty { objects[page.page.id] = nextObjects }
        }
        let key = Self.audioClockPage
        let audio = try updatedAudioClock(from: old.manifest, prior: decoded.objects[key],
                                          clips: snapshot.audio, cues: snapshot.cues, now: &now)
        if !audio.isEmpty { objects[key] = audio }
        return strokes.isEmpty && objects.isEmpty ? nil : try encodeClock(strokes,objects:objects)
    }

    /// Only the ink may differ between two branches. Images, audio, linked
    /// objects, text, shapes, layers and locks must be identical; they are then
    /// carried through unchanged while the stroke registers merge.
    static func sameNonInk(_ a:CommittedPage, _ b:CommittedPage) -> Bool {
        a.page == b.page && a.textBoxes == b.textBoxes && a.shapes == b.shapes &&
        a.images == b.images && a.canonicalLayerOrder == b.canonicalLayerOrder &&
        Set(a.canonicalLockedRefs) == Set(b.canonicalLockedRefs)
    }

    func sameAudio(_ note:Notebook, _ manifest:NativePackage.Manifest) throws -> Bool {
        let clips = try audioClips(in:note.id)
        let cues = try clips.flatMap { try audioCues(for:$0.id) }
        let stored = manifest.audio ?? [], storedCues = manifest.cues ?? []
        guard clips.count == stored.count, cues.count == storedCues.count else { return false }
        func ordered<T>(_ values:[T], _ id:(T)->UUID) -> [T] { values.sorted { id($0).uuidString < id($1).uuidString } }
        return ordered(clips,{ $0.id }) == ordered(stored,{ $0.id }) &&
               ordered(cues,{ $0.id }) == ordered(storedCues,{ $0.id })
    }

    private func syncStateNeedsStructure(_ local: SyncDocumentState, _ remote: SyncDocumentState) -> Bool {
        if local.tombstones != remote.tombstones { return true }
        let keys = Set(local.pages.keys).union(remote.pages.keys)
        for key in keys {
            let a = local.pages[key], b = remote.pages[key]
            if (a?.isLive ?? false) != (b?.isLive ?? false) { return true }
            if (a?.hasDeleteHistory ?? false) != (b?.hasDeleteHistory ?? false) { return true }
            if a?.geometry.display != b?.geometry.display { return true }
            if a?.order.display != b?.order.display { return true }
        }
        return false
    }

    static func readStructure(_ manifest: NativePackage.Manifest, in file: URL) throws -> PageStructureArchive? {
        guard let data = try NotebookFilePackage.readPageStructure(manifest, in: file) else { return nil }
        let archive = try PropertyListDecoder().decode(PageStructureArchive.self, from: data)
        guard archive.document == manifest.document.id, archive.format == 1,
              archive.pages.map(\.id) == manifest.document.pages.map(\.id),
              archive.state.map({ $0.document == archive.document }) ?? true else {
            throw NativePackage.invalid
        }
        return try archive.repairingLegacyTransfers()
    }

    func reconcileCloud(_ id:UUID, at url:URL, binding:FileLink, opening:Bool = false,
                        peer:CloudVersion? = nil, receiveOnly:Bool = false) throws -> Set<UUID>? {
        let pending = try hasPending(for: id)
        guard binding.external == true, binding.fileDocumentID == id,
              LocalDocuments.isOutsideDocuments(url), Self.cloudPath(url) != nil || pending else { return nil }
        if !pending, peer == nil, try revision(id) == binding.revision {
            let same = try Self.readSelectedFile(url) { actual in
                let state = try NotebookFilePackage.read(actual)
                guard state.digest == binding.digest, state.manifest.document.id == id else { return false }
                if opening { try NotebookFilePackage.verifyObjects(state,in:actual) }
                if opening {
                    // Rebind within the grant. A later coordinated writer can
                    // advance FileLink as soon as the read grant is released.
                    guard let current = try link(id), current.writer == binding.writer,
                          current.revision == binding.revision, current.digest == binding.digest,
                          try !hasPending(for: id) else { return false }
                    try bind(id,at:url,writer:binding.writer,digest:binding.digest,revision:binding.revision,
                             fileDocumentID:id,fileRevision:binding.fileRevision,retired:binding.retired,
                             external:true,inkClock:binding.inkClock,metadata:state.manifest.document,
                             publication:binding.publication,replacing:binding)
                }
                return true
            }
            if same { return [] }
        }
        return try Self.coordinatedWrite(url) { actual -> Set<UUID>? in
            guard var current = try link(id),current.external == true,current.fileDocumentID == id,
                  current.digest == binding.digest,current.revision == binding.revision,
                  current.writer == binding.writer,
                  ((try? current.url().standardizedFileURL.resolvingSymlinksInPath().path) ?? current.path) ==
                    actual.standardizedFileURL.resolvingSymlinksInPath().path else {
                throw NoteError.invalid("文稿在打开期间改变，请重新打开")
            }
            var disk = try NotebookFilePackage.read(actual)
            var old = try loadPending(for: id)
            var received = Set<UUID>()
            if let target = old {
                guard target.document == id, disk.manifest.document.id == id else { throw NativePackage.invalid }
                received = Set(target.changed)
                if disk.digest == target.targetDigest || disk.digest == target.baseDigest {
                    try finishPublication(target, at: url, actual: actual, binding: current, disk: disk)
                    guard let bound = try link(id) else { throw NativePackage.invalid }
                    current = bound
                    old = nil
                    if peer == nil, try receiveOnly || revision(id) == current.revision { return received }
                    // A save may already contain newer edits, or the caller may
                    // be delivering a separate NSFileVersion that still needs a merge.
                    disk = try NotebookFilePackage.read(actual)
                }
            }
            guard disk.manifest.document.id == id else { return nil }
            var baseline = current
            if let old {
                baseline.inkClock = try pendingClock(old, binding: current)
                baseline.metadata = try pendingMetadata(old)
                baseline.digest = old.targetDigest
                baseline.revision = old.targetRevision
            }
            let initialRevision = try revision(id)
            if receiveOnly, initialRevision != baseline.revision { return received }
            let note = try notebook(id)
            let remote = try Self.readStructure(disk.manifest, in: actual)
            var incoming = disk
            do {
                // Equal visible page arrays cannot prove that a v15 fork has
                // observed a deletion. Upgrade only the writer's own checkpoint.
                if disk.manifest.version >= NativePackage.pageClockVersion,
                   disk.digest != baseline.digest, remote?.state == nil {
                    throw SyncBlockedError("远端文稿缺少页面同步历史，已保留本机与原文稿", preservesBranch: true)
                }
                if let peer, peer.state.manifest.version >= NativePackage.pageClockVersion,
                   peer.state.digest != baseline.digest, peer.structure?.state == nil {
                    incoming = peer.state
                    throw SyncBlockedError("冲突版本缺少页面同步历史，已保留两端文稿", preservesBranch: true)
                }
                let local = try ensureMergeState(for: id, note: note, persist: false)
                let structural = note != disk.manifest.document ||
                    disk.manifest.entries.filter { $0.kind == .page }.map(\.key) != note.pages.map(\.id.uuidString) ||
                    remote?.state.map { syncStateNeedsStructure(local, $0) } == true ||
                    peer.map { $0.state.manifest.document != note } == true ||
                    peer?.structure?.state.map { syncStateNeedsStructure(local, $0) } == true
                guard try revision(id) == initialRevision else { throw NoteError.invalid("另一窗口已更新文稿，请重试") }
                let result: Set<UUID>?
                if let peer, disk.digest == baseline.digest { incoming = peer.state }
                if structural {
                    result = try reconcileStructureCloud(id, at: url, actual: actual, binding: baseline,
                        disk: disk, peer: peer, old: old, remote: remote, localRevision: initialRevision)
                } else {
                    var merged = local
                    if let other = remote?.state { merged = try merged.mergingForPublication(with: other) }
                    if let peer, let other = peer.structure?.state {
                        incoming = peer.state
                        merged = try merged.mergingForPublication(with: other)
                    }
                    result = try mergeCloud(id, at: actual, url: url, binding: baseline, disk: disk, peer: peer,
                                            old: old, remoteStructure: remote, mergedState: merged, local: initialRevision)
                }
                guard let result else {
                    // Never fall through to the older append-only protocol when
                    // it could acknowledge an unrelated generation or lose a peer.
                    if old != nil || peer != nil { throw SyncBlockedError("页面同步历史不足，已保留两端文稿") }
                    return nil
                }
                return received.union(result)
            } catch var blocked as SyncBlockedError where blocked.preservesBranch {
                // Carry the exact branch seen under the grant, never just a URL.
                if incoming.manifest.document.id == id, incoming.digest != baseline.digest {
                    blocked.incomingDigest = incoming.digest
                }
                throw blocked
            }
        }
    }

    private func reconcileStructureCloud(_ id: UUID, at url: URL, actual: URL, binding: FileLink,
                                         disk: NotebookFilePackage.State, peer: CloudVersion?,
                                         old: PendingTarget?, remote: PageStructureArchive?,
                                         localRevision: Int) throws -> Set<UUID>? {
        guard let plan = try prepareStructureMerge(id, at: actual, binding: binding, disk: disk,
                                                   peer: peer, remote: remote, localRevision: localRevision,
                                                   hasPendingTarget: old != nil) else { return nil }
        return try commitPublication(id, at: url, actual: actual, binding: binding, disk: disk,
            local: plan.localRevision, revision: plan.revision, clock: plan.archive.binding,
            changed: plan.changed, replacing: old, baseClock: remote?.state?.clock,
            targetClock: plan.mergedState.clock, resolvingConflict: peer != nil) { folder in
                try NotebookFilePackage.write(plan.snapshot.value, at: folder, replacing: nil, writer: binding.writer,
                    position: plan.snapshot.readingPosition, pdf: asset, image: imageURL, audio: audioURL,
                    pageInkClocks: plan.archive.pages, pageStructure: plan.snapshot.structureData,
                    extraResources: plan.structureResources, stagingAgainst: disk)
            } apply: {
                try applyStructureMergePlan(plan, id: id)
            }
    }

    private func readPage(_ entry:NativePackage.Entry, directory:URL) throws -> CommittedPage {
        let source = directory.appendingPathComponent(entry.sha256)
        guard entry.size <= NativePackage.maxPage, try NotebookFilePackage.size(source) == entry.size else { throw NativePackage.invalid }
        let input = try FileHandle(forReadingFrom:source)
        defer { try? input.close() }
        var data = Data()
        while data.count < entry.size {
            try Task.checkCancellation()
            guard let next = try input.read(upToCount:min(131072,entry.size-data.count)), !next.isEmpty else { throw NativePackage.invalid }
            data.append(next)
        }
        guard (try input.read(upToCount:1))?.isEmpty != false,
              SHA256.hash(data:data).map({ String(format:"%02x",$0) }).joined() == entry.sha256 else { throw NativePackage.invalid }
        return try decoder.decode(CommittedPage.self,from:data)
    }

    /// Capture only branches needing a recovery version. The caller checks the
    /// local revision and base digest again before committing any history rows.
    private func mergeVersions(_ id: UUID, file: URL, disk: NativePackage.Manifest, peer: CloudVersion?,
                               keepLocal: Bool, keepDisk: Bool, keepPeer: Bool) throws -> [DocumentSnapshot] {
        var versions = [DocumentSnapshot]()
        if keepLocal { versions.append(try snapshot(id)) }
        func capture(_ manifest: NativePackage.Manifest, pages: [CommittedPage]) throws {
            guard pages.map(\.page) == manifest.document.pages else { throw NativePackage.invalid }
            var validation = try DocumentValidation(manifest.document, images: [:], requireImageResources: false)
            for page in pages { try validation.validate(page) }
            versions.append(DocumentSnapshot(document: manifest.document, revision: manifest.revision, pages: pages,
                audio: manifest.audio ?? [], cues: manifest.cues ?? [], tags: manifest.tags ?? []))
        }
        if keepDisk {
            let directory = try NotebookFilePackage.objects(file)
            try capture(disk, pages: disk.entries.filter { $0.kind == .page }.map { try readPage($0, directory: directory) })
        }
        if keepPeer, let peer {
            try capture(peer.state.manifest, pages: peer.state.manifest.document.pages.compactMap { peer.rows[$0.id] })
        }
        let sources = [file] + (peer.map { [$0.url] } ?? [])
        for version in versions {
            for page in version.pages {
                for image in page.images {
                    let hash = image.resource.hash
                    try prepareResource(hash, at: imageURL(hash), sources: sources)
                }
            }
            for clip in version.audio {
                try prepareResource(clip.resource.hash, at: audioURL(clip.resource.hash), sources: sources)
            }
            var hashes = Set(version.document.pages.compactMap(version.document.hash(for:)))
            if let hash = version.document.sourceHash { hashes.insert(hash) }
            for hash in hashes { try prepareResource(hash, at: asset(hash), sources: sources) }
        }
        return versions
    }

    private func mergeCloud(_ id: UUID, at file: URL, url: URL, binding: FileLink,
                            disk: NotebookFilePackage.State, peer: CloudVersion?,
                            old: PendingTarget?, remoteStructure: PageStructureArchive?,
                            mergedState: SyncDocumentState, local: Int) throws -> Set<UUID>? {
        let manifest = disk.manifest
        let note = try notebook(id)
        guard note == manifest.document, manifest.fileWriter != nil,
              try tags(for:id) == (manifest.tags ?? []),
              local >= binding.revision,
              manifest.entries.allSatisfy({ $0.kind == .page || $0.kind == .pdf || $0.kind == .image || $0.kind == .audio }) else { return nil }
        var hashes = Set(note.pages.compactMap(note.hash(for:)))
        if let source = note.sourceHash { hashes.insert(source) }
        for resource in remoteStructure?.tombstones.flatMap(\.resources) ?? [] where resource.kind == "pdf" {
            hashes.insert(resource.hash)
        }
        guard hashes == Set(manifest.entries.filter { $0.kind == .pdf }.map(\.key)) else { return nil }
        let entries = manifest.entries.filter { $0.kind == .page }
        guard entries.map(\.key) == note.pages.map({ $0.id.uuidString }) else { return nil }
        try NotebookFilePackage.verifyObjects(disk,in:file)
        let directory = try NotebookFilePackage.objects(file)
        let blobs = try NotebookFilePackage.readClocks(manifest, in: file)
        let remote = try decodeManifestClock(manifest, clocks: blobs)
        let same = binding.digest == disk.digest
        // A stage may reference an unchanged clock only when both the verified
        // base and the private checkpoint contain the exact bytes. On a third
        // version we can still recover it from the checkpoint by hash.
        let retained = try same && old == nil && bindingClockPages(binding.inkClock) == blobs ? blobs : nil
        let prior = try retained != nil ? remote : decodeClock(binding.inkClock, note: note)
        var other = DecodedClocks(strokes:[:],objects:[:])
        if let peer {
            other = try decodeManifestClock(peer.state.manifest, clocks: peer.clocks)
            let source = peer.state.manifest
            guard source.document == note,source.tags == manifest.tags,
                  Set(source.entries.filter { $0.kind == .pdf }.map(\.key)) == hashes else { throw NativePackage.invalid }
        }
        let diskHasClock = manifest.pageInkClocks != nil || manifest.inkClock != nil
        let peerHasClock = peer.map { $0.state.manifest.pageInkClocks != nil || $0.state.manifest.inkClock != nil } ?? false
        var validation = try DocumentValidation(note,images:[:],requireImageResources:false)
        var now = max(prior.strokes.values.flatMap(\.values).map(\.time).max() ?? 0,
                      prior.objects.values.flatMap(\.values).map(\.time).max() ?? 0)
        now = max(now, remote.strokes.values.flatMap(\.values).map(\.time).max() ?? 0)
        now = max(now, remote.objects.values.flatMap(\.values).map(\.time).max() ?? 0)
        var combined = remote.strokes, combinedObjects = remote.objects
        var updates = [CommittedPage](), projected = [CommittedPage](), changed = Set<UUID>()
        var replace = [(CommittedPage,CommittedPage)](), preserve = false, received = 0
        var peerDisplaced = false
        var oldLocal = [UUID](), oldRemote = [UUID](), common = 0
        let legacy = (!same && !diskHasClock && binding.inkClock == nil) ||
                     (same && peer != nil && !peerHasClock && binding.inkClock == nil)
        let legacyRevision = peer?.state.manifest.revision ?? manifest.revision
        var diskCheck = try DocumentValidation(note,images:[:],requireImageResources:false)
        // On the common path only load pages touched by this batch of local
        // addStroke commands. A structural change still goes to the full writer.
        var touched:Set<String>?
        if same,peer == nil,local > binding.revision,diskHasClock,remoteStructure != nil {
            let ids = try db.query("""
                SELECT s.page FROM operations o JOIN strokes s ON s.id=o.target
                WHERE o.doc=? AND o.revision>? AND o.command='addStroke'
                """,[.text(id.uuidString),.int(Int64(binding.revision))]) {
                    String(cString:sqlite3_column_text($0,0))
                }
            if ids.count == local-binding.revision { touched = Set(ids) }
        }
        for (page,entry) in zip(note.pages,entries) {
            try Task.checkCancellation()
            if let touched,!touched.contains(entry.key) { continue }
            let here = try committedPage(page)
            let there = try readPage(entry,directory:directory)
            guard here.page == there.page,
                  manifest.supportsColors(of:there), manifest.version >= 2 || !there.hasRotatedObjects else { return nil }
            try diskCheck.validate(there)
            let diskValues = try values(there.strokes,prior:remote.strokes[page.id],local:false,now:&now)
            let inkPrior = same ? diskValues.clock : prior.strokes[page.id]
            var localValues = try values(here.strokes, prior: inkPrior, local: true, now: &now)
            if inkPrior == nil {
                try recoverUnclockedDeletions(&localValues, document: id, page: page.id, since: binding.revision,
                    incoming: there.strokes, peer: peer?.rows[page.id]?.strokes ?? [], now: &now)
            }
            if legacy {
                let branch = peer?.rows[page.id] ?? there
                let prefix = zip(here.strokes,branch.strokes).prefix(while:{ $0 == $1 }).count
                common += prefix
                let mine = here.strokes.dropFirst(prefix), theirs = branch.strokes.dropFirst(prefix)
                guard mine.allSatisfy({$0.fragmentOf == nil}),theirs.allSatisfy({$0.fragmentOf == nil}) else { return nil }
                oldLocal += mine.map(\.id); oldRemote += theirs.map(\.id)
            }
            // When the checkpoint matches the file, the local state already
            // includes all its edits, including an intentional undo.
            if !same { try localValues.join(diskValues,preserve:&preserve) }
            if let branch = peer?.rows[page.id] {
                let incoming = try values(branch.strokes,prior:other.strokes[page.id],local:false,now:&now)
                try localValues.join(incoming,preserve:&preserve)
            }
            let rows = localValues.rows
            if !localValues.clock.isEmpty { combined[page.id] = localValues.clock }
            let peerObjects = try peer?.rows[page.id].map { try pageObjects($0) }
            let localObjects = try pageObjects(here), remoteObjects = try pageObjects(there)
            let deletedObjects = try locallyDeletedObjects(id,page:page.id,since:binding.revision)
            let objectMerge = try mergeObjectMap(local:localObjects,remote:remoteObjects,
                                                 peer:peerObjects,prior:prior.objects[page.id] ?? [:],
                                                 remoteClock:remote.objects[page.id] ?? [:],
                                                 peerClock:other.objects[page.id] ?? [:],
                                                 deleted:deletedObjects,now:&now)
            preserve = preserve || objectMerge.preserve
            combinedObjects[page.id] = objectMerge.clock
            let result = try mergedPage(here,strokes:rows,objects:objectMerge.content)
            guard manifest.version >= 2 || !result.hasRotatedObjects else { return nil }
            try validation.validate(result)
            if result != here {
                let mine = Set(here.strokes.map(\.id))
                received += max(1,rows.filter { !mine.contains($0.id) }.count)
                changed.insert(page.id)
                replace.append((here,result))
            }
            if let other = peer?.rows[page.id], result != other { peerDisplaced = true }
            projected.append(result)
            if result != there { updates.append(result) }
        }
        let localClips = try audioClips(in:id)
        let localCues = try localClips.flatMap { try audioCues(for:$0.id) }
        let peerClips = peer?.state.manifest.audio ?? []
        let peerCues = peer?.state.manifest.cues ?? []
        let audioMerge = try mergeObjectMap(local:try audioObjects(localClips,localCues),
                                            remote:try audioObjects(manifest.audio ?? [],manifest.cues ?? []),
                                            peer:peer == nil ? nil : try audioObjects(peerClips,peerCues),
                                            prior:prior.objects[Self.audioClockPage] ?? [:],
                                            remoteClock:remote.objects[Self.audioClockPage] ?? [:],
                                            peerClock:other.objects[Self.audioClockPage] ?? [:],now:&now)
        combinedObjects[Self.audioClockPage] = audioMerge.clock
        preserve = preserve || audioMerge.preserve
        let (mergedClips,mergedCues) = try mergedAudio(audioMerge.content)
        let audioChanged = mergedClips != localClips || mergedCues != localCues
        if audioChanged {
            received = max(received,1)
            changed.formUnion(note.pages.map(\.id))
        }
        let archive = try encodeClock(combined,objects:combinedObjects,reusing:blobs,decoded:remote)
        // A v16 book can have shared structure history but no ink or object
        // registers at all. There is then no stroke suffix to authenticate.
        let emptyV16 = (archive.pages.isEmpty || (common == 0 && oldRemote.isEmpty && !oldLocal.isEmpty &&
            remote.objects.isEmpty && other.objects.isEmpty && remote.strokes.isEmpty && other.strokes.isEmpty)) &&
            remoteStructure?.state != nil &&
            (peer == nil || peer?.structure?.state != nil)
        if legacy && !emptyV16 {
            // A pre-clock writer only provides a safe bridge if both tails
            // balance exactly against one common revision, and every departing
            // local stroke has an uninterrupted addStroke in local history.
            guard local >= oldLocal.count, legacyRevision >= oldRemote.count,
                  local-oldLocal.count == legacyRevision-oldRemote.count,
                  Set(oldLocal).isDisjoint(with:oldRemote), !oldRemote.isEmpty,
                  oldLocal.isEmpty || common > 0 else { return nil }
            if !oldLocal.isEmpty {
                let suffix = try db.query("""
                    SELECT target FROM operations WHERE doc=? AND revision>? AND command='addStroke'
                    AND target IS NOT NULL AND undoneBy IS NULL
                    """,[.text(id.uuidString),.int(Int64(local-oldLocal.count))]) {
                    String(cString:sqlite3_column_text($0,0))
                }
                guard suffix.count == oldLocal.count,Set(suffix) == Set(oldLocal.map(\.uuidString)) else { return nil }
                preserve = true
            }
            for stroke in oldRemote {
                guard try db.query("SELECT 1 FROM stroke_order WHERE stroke=?",[.text(stroke.uuidString)],read:{_ in true}).isEmpty else { return nil }
            }
        }
        guard local < Int.max-received else { throw NativePackage.invalid }
        let revision = max(local+received,manifest.revision,peer?.state.manifest.revision ?? 0)
        let versions = try mergeVersions(id, file: file, disk: manifest, peer: peer,
            keepLocal: preserve && (!replace.isEmpty || audioChanged),
            keepDisk: preserve && !same && (!updates.isEmpty || mergedClips != (manifest.audio ?? []) || mergedCues != (manifest.cues ?? [])),
            keepPeer: preserve && (replace.isEmpty || legacy || peerDisplaced || mergedClips != peerClips || mergedCues != peerCues))
        let sources = [file] + (peer.map { [$0.url] } ?? [])
        for (_, result) in replace {
            for image in result.images {
                let hash = image.resource.hash
                try prepareResource(hash, at: imageURL(hash), sources: sources)
            }
        }
        for clip in mergedClips {
            try prepareResource(clip.resource.hash, at: audioURL(clip.resource.hash), sources: sources)
        }
        let projection = try projectedStructureArchive(note: note, revision: revision, state: mergedState,
            pages: projected, audio: mergedClips, cues: mergedCues, reusing: remoteStructure)
        // Older peers can recreate the default pairs. Never republish just
        // to remove them, or the two writers could keep waking each other.
        let remoteObjects = Self.compactObjects(remote.objects, ink: remote.strokes)
        let shouldWrite = !updates.isEmpty || mergedClips != (manifest.audio ?? []) ||
            mergedCues != (manifest.cues ?? []) || remoteStructure?.state != mergedState ||
            ((combined != remote.strokes || archive.objects != remoteObjects) &&
             (diskHasClock || local != binding.revision || peer != nil))
        var checkpoint = archive.binding
        if !shouldWrite, remoteObjects.count != remote.objects.count, let blobs {
            checkpoint = Self.clockMagic + (try encoder.encode(blobs))
        }
        return try commitPublication(id, at: url, actual: file, binding: binding, disk: disk, local: local,
            revision: revision, clock: checkpoint, changed: changed, replacing: old,
            baseClock: remoteStructure?.state?.clock, targetClock: mergedState.clock,
            resolvingConflict: peer != nil) { folder in
                guard shouldWrite else { return disk }
                let structure = try structurePublicationData(for: projection, audio: mergedClips)
                return try NotebookFilePackage.update(disk, at: file, pages: updates, revision: revision,
                    cues: mergedCues.isEmpty ? nil : mergedCues, writer: binding.writer, position: manifest.readingPosition,
                    pageInkClocks: archive.pages, imageSource: imageURL, audio: mergedClips, audioSource: audioURL,
                    pageStructure: structure.data, staging: folder, retainedClocks: retained)
            } apply: {
                for version in versions { try recordMergeVersion(version) }
                if audioChanged { try installAudio(mergedClips, mergedCues, in: id) }
                for (before, after) in replace {
                    try installInk(before, after)
                    try installObjects(before, after)
                }
                if revision != local {
                    try db.run("UPDATE docs SET revision=? WHERE id=?", [.int(Int64(revision)), .text(id.uuidString)])
                }
                // Join causal histories even if every visible page stayed in
                // place. A later deletion must dominate the accepted ink.
                if try loadMergeState(for: id) != mergedState { try saveMergeState(mergedState, for: id) }
                for entry in projection.pages where changed.contains(entry.id) {
                    let stamp = StructureContentStamp(clock: entry.clock, hash: entry.contentHash)
                    try db.run("UPDATE page_sync SET content=? WHERE page=?",
                               [.blob(try encoder.encode(stamp)), .text(entry.id.uuidString)])
                }
            }
    }

    private func prepareStructureMerge(_ id:UUID, at file:URL, binding:FileLink, disk:NotebookFilePackage.State,
                                       peer:CloudVersion?, remote: PageStructureArchive?,
                                       localRevision: Int, hasPendingTarget: Bool) throws -> StructureMergePlan? {
        let manifest = disk.manifest, note = try notebook(id)
        guard manifest.document.id == id, manifest.fileWriter != nil,
              try tags(for:id) == (manifest.tags ?? []),
              localRevision >= binding.revision,
              manifest.entries.allSatisfy({ $0.kind == .page || $0.kind == .pdf || $0.kind == .image || $0.kind == .audio }) else { return nil }
        let localState = try ensureMergeState(for: id, note: note, persist: false)
        guard let remoteState = remote?.state else {
            if disk.digest == binding.digest, peer == nil { return nil }
            throw SyncBlockedError("远端文稿缺少页面同步历史，已保留本机与原文稿", preservesBranch: true)
        }
        var mergedState = try localState.mergingForPublication(with: remoteState)
        if let peer {
            guard let state = peer.structure?.state, peer.state.manifest.tags == manifest.tags else {
                throw SyncBlockedError("冲突版本缺少可合并的页面同步历史，已保留两端文稿", preservesBranch: true)
            }
            mergedState = try mergedState.mergingForPublication(with: state)
        }
        let diskUnchanged = binding.digest == disk.digest && peer == nil
        try NotebookFilePackage.verifyObjects(disk, in: file)
        // Inserting a page during playback adds a cue. This is a local change
        // only when the coordinated read still sees our exact checkpoint.
        let localAudioEdit = try !sameAudio(note, manifest)
        if localAudioEdit {
            guard diskUnchanged, !hasPendingTarget, localRevision > binding.revision,
                  (NSFileVersion.unresolvedConflictVersionsOfItem(at: file) ?? []).isEmpty else {
                throw SyncBlockedError("页面结构合并暂不支持音频差异，已保留本机音频与原文稿", preservesBranch: true)
            }
        }
        if let peer {
            guard try sameAudio(note, peer.state.manifest) else {
                throw SyncBlockedError("页面结构合并暂不支持音频差异，已保留本机音频与原文稿", preservesBranch: true)
            }
        }
        let directory = try NotebookFilePackage.objects(file)
        let pageEntries = manifest.entries.filter { $0.kind == .page }
        let entryByID = Dictionary(uniqueKeysWithValues: pageEntries.map { ($0.key, $0) })
        let localPages = Dictionary(uniqueKeysWithValues: note.pages.map { ($0.id, $0) })
        func remotePage(_ pageID: UUID) throws -> CommittedPage? {
            guard let entry = entryByID[pageID.uuidString] else { return nil }
            return try readPage(entry, directory: directory)
        }
        var decodePages = note.pages + manifest.document.pages.filter { localPages[$0.id] == nil }
        let present = Set(decodePages.map(\.id))
        decodePages += localState.tombstones.values.map(\.page).filter { !present.contains($0.id) }
        let decodeNote = Notebook(id: note.id, title: note.title, sourceHash: note.sourceHash, pages: decodePages)
        let prior = try decodeClock(binding.inkClock, note: decodeNote)
        let remoteBlobs = try NotebookFilePackage.readClocks(manifest, in: file)
        let remoteClocks = try decodeManifestClock(manifest, clocks: remoteBlobs)
        var peerClocks = DecodedClocks(strokes: [:], objects: [:])
        if let peer {
            peerClocks = try decodeManifestClock(peer.state.manifest, clocks: peer.clocks)
        }
        var now = max(prior.strokes.values.flatMap(\.values).map(\.time).max() ?? 0,
                      prior.objects.values.flatMap(\.values).map(\.time).max() ?? 0)
        now = max(now, remoteClocks.strokes.values.flatMap(\.values).map(\.time).max() ?? 0)
        now = max(now, remoteClocks.objects.values.flatMap(\.values).map(\.time).max() ?? 0)
        var combined = remoteClocks.strokes, combinedObjects = remoteClocks.objects
        var liveResults = [UUID: CommittedPage]()
        var replacements = [(CommittedPage, CommittedPage)]()
        var insertions = [CommittedPage]()
        var deletions = [UUID]()
        var changed = Set<UUID>()
        var received = 0
        var preserve = false
        let liveIDs = mergedState.pages.compactMap { key, value in
            value.isLive ? UUID(uuidString: key) : nil
        }
        let orderedIDs = liveIDs.sorted { lhs, rhs in
            let l = mergedState.pages[lhs.uuidString]?.order.display
            let r = mergedState.pages[rhs.uuidString]?.order.display
            if let l, let r, l != r { return l < r }
            return lhs.uuidString < rhs.uuidString
        }
        for pageID in orderedIDs {
            let local = try localPages[pageID].map { try committedPage($0) }
            let remote = try remotePage(pageID)
            let peerPage = peer?.rows[pageID]
            let available = [local, remote, peerPage].compactMap { $0 }
            guard let first = available.first else { throw NativePackage.invalid }
            let key = pageID.uuidString
            guard let pageState = mergedState.pages[key] else { throw NativePackage.invalid }
            let descriptor = try pageState.resolvedDescriptor(available, unchangedDisk: diskUnchanged)
            if available.contains(where: { $0.page.withBookmarks([]) != descriptor.withBookmarks([]) }) {
                // Rotation or cropping changes the coordinate system, including
                // ink, images and layer geometry. Install one complete revision.
                let branches = [(local, localState.pages[key]), (remote, remoteState.pages[key]),
                                (peerPage, peer?.structure?.state?.pages[key])]
                let winner = try pageState.transformedPage(descriptor, branches: branches, unchangedDisk: diskUnchanged)
                let clocks = winner == 0 ? prior : (winner == 1 ? remoteClocks : peerClocks)
                guard let row = branches[winner].0 else { throw NativePackage.invalid }
                let ink = try values(row.strokes, prior: clocks.strokes[pageID], local: winner == 0, now: &now)
                combined[pageID] = ink.clock.isEmpty ? nil : ink.clock
                combinedObjects[pageID] = try objectValues(pageObjects(row), prior: clocks.objects[pageID] ?? [:],
                                                            local: winner == 0, now: &now)
                liveResults[pageID] = row
                if let local {
                    if local != row { replacements.append((local, row)) }
                } else { insertions.append(row) }
                if local != row { changed.insert(pageID); received += 1 }
                continue
            }
            // A peer may be the only surviving source for a page, or share
            // it with just one of the two primary branches.
            let primary = local != nil ? prior : (remote != nil ? remoteClocks : peerClocks)
            let secondary = local != nil && remote != nil ? remoteClocks : peerClocks
            let third = available.count == 3 ? peerPage : nil
            // A newly received page may have no clocks yet. Keep them absent:
            // synthesizing identical order/lock clocks for blank pages would
            // assign multiple pages the same clock object.
            if local == nil, available.count == 1 {
                combined[pageID] = primary.strokes[pageID]
                combinedObjects[pageID] = primary.objects[pageID]
                liveResults[pageID] = first
                insertions.append(first)
                changed.insert(pageID)
                received += 1
                continue
            }
            let second = available.dropFirst().first
            let incoming = try second.map {
                try values($0.strokes, prior: secondary.strokes[pageID], local: false, now: &now)
            }
            let same = local != nil && remote != nil && binding.digest == disk.digest
            let inkPrior = same ? incoming?.clock : primary.strokes[pageID]
            var ink = try values(first.strokes, prior: inkPrior, local: local != nil, now: &now)
            if local != nil, inkPrior == nil {
                try recoverUnclockedDeletions(&ink, document: id, page: pageID, since: binding.revision,
                                               incoming: second?.strokes ?? [], peer: third?.strokes ?? [], now: &now)
            }
            let result: CommittedPage
            if let second, let incoming {
                if !same { try ink.join(incoming, preserve: &preserve) }
                if let third {
                    let incoming = try values(third.strokes, prior: peerClocks.strokes[pageID], local: false, now: &now)
                    try ink.join(incoming, preserve: &preserve)
                }
                let deleted = try local == nil ? [] : locallyDeletedObjects(id, page: pageID, since: binding.revision)
                let objects = try mergeObjectMap(local: pageObjects(first), remote: pageObjects(second),
                    peer: third.map(pageObjects), prior: primary.objects[pageID] ?? [:],
                    remoteClock: secondary.objects[pageID] ?? [:], peerClock: peerClocks.objects[pageID] ?? [:],
                    deleted: deleted, now: &now)
                preserve = preserve || objects.preserve
                combinedObjects[pageID] = objects.clock
                result = try mergedPage(first, strokes: ink.rows, objects: objects.content, descriptor: descriptor)
            } else {
                combinedObjects[pageID] = try objectValues(pageObjects(first), prior: primary.objects[pageID] ?? [:],
                                                            local: local != nil, now: &now)
                result = first
            }
            if !ink.clock.isEmpty { combined[pageID] = ink.clock }
            liveResults[pageID] = result
            if let local {
                if result != local {
                    let mine = Set(local.strokes.map(\.id))
                    received += max(1, result.strokes.filter { !mine.contains($0.id) }.count)
                    changed.insert(pageID)
                    replacements.append((local, result))
                }
            } else {
                insertions.append(result)
                changed.insert(pageID)
                received += 1
            }
        }
        let liveSet = Set(orderedIDs)
        for page in note.pages where !liveSet.contains(page.id) {
            deletions.append(page.id)
            changed.insert(page.id)
            received += 1
        }
        combined = combined.filter { liveSet.contains($0.key) }
        combinedObjects = combinedObjects.filter { liveSet.contains($0.key) || $0.key == Self.audioClockPage }
        let pages = orderedIDs.compactMap { liveResults[$0]?.page }
        guard !pages.isEmpty, pages.count == orderedIDs.count else { throw NativePackage.invalid }
        let orderChanged = note.pages.map(\.id) != orderedIDs
        if orderChanged {
            changed.formUnion(orderedIDs)
            received = max(received, 1)
        }
        // A package only carries reachable targets. Compare the same visible
        // subset on all replicas, so hiding a deleted page is not a field edit.
        var branches = [(note, localState), (manifest.document, remoteState)]
        if let peer, let history = peer.structure?.state { branches.append((peer.state.manifest.document, history)) }
        func visibleFields(_ source: Notebook, history: SyncDocumentState) -> Notebook {
            var visible = source
            visible.coverPageID = source.coverPageID.flatMap { liveSet.contains($0) ? $0 : nil }
            visible.contents = source.contents?.projected(onto: liveSet)
            // On undo, the other replica may have seen only the projection
            // with this page deleted. Restore omitted targets only for the
            // identical field history and an exact match on all other pages.
            let restored = liveSet.filter { id in
                guard let page = history.pages[id.uuidString] else { return false }
                return !page.isLive && page.hasDeleteHistory
            }
            guard !restored.isEmpty else { return visible }
            let retained = liveSet.subtracting(restored)
            for (other, otherHistory) in branches {
                if visible.coverPageID == nil, let cover = other.coverPageID, restored.contains(cover),
                   history.metadata?.cover == otherHistory.metadata?.cover {
                    visible.coverPageID = cover
                }
                if history.metadata?.outline == otherHistory.metadata?.outline,
                   let full = other.contents?.projected(onto: liveSet),
                   full.projected(onto: retained) == visible.contents {
                    visible.contents = full
                }
            }
            return visible
        }
        let fields = try DocumentMetadata.reconcile(
            local: visibleFields(note, history: localState), remote: visibleFields(manifest.document, history: remoteState),
            peer: branches.count == 3 ? visibleFields(branches[2].0, history: branches[2].1) : nil,
            localState: localState, remoteState: remoteState, peerState: peer?.structure?.state,
            base: binding.metadata, diskUnchanged: diskUnchanged, localUnchanged: localRevision == binding.revision)
        let mergedNotebook = Notebook(id: note.id, title: note.title, sourceHash: note.sourceHash,
                                      pages: pages, coverPageID: fields.cover, contents: fields.outline)
        // Only SQLite owns local undo records. Keep their hidden targets out
        // of the published snapshot and never override a newer remote field.
        var indexedNotebook = mergedNotebook
        let targets = Set((note.contents?.headings.compactMap(\.pageID) ?? []) + [note.coverPageID].compactMap { $0 })
        let hidden = targets.subtracting(localPages.keys).subtracting(liveSet)
        if !hidden.isEmpty {
            let restorable = try Self.detachedPageIDs(in: db, document: id).intersection(hidden)
            let localFields = localState.metadata ?? .init(), finalFields = mergedState.metadata ?? .init()
            if localFields.cover == finalFields.cover, fields.cover == nil,
               let cover = note.coverPageID, restorable.contains(cover) {
                indexedNotebook.coverPageID = cover
            }
            if localFields.outline == finalFields.outline, note.contents?.projected(onto: liveSet) == fields.outline {
                indexedNotebook.contents = note.contents?.projected(onto: liveSet.union(restorable))
            }
        }
        if indexedNotebook != note { received = max(1, received) }
        let orderedPages = orderedIDs.compactMap { liveResults[$0] }
        var validation = try DocumentValidation(mergedNotebook, images: [:], requireImageResources: false)
        for page in orderedPages { try validation.validate(page) }
        let sources = [file] + (peer.map { [$0.url] } ?? [])
        var resources = Set(mergedState.tombstones.values.flatMap(\.resources))
        for content in orderedPages {
            if let hash = mergedNotebook.hash(for: content.page) {
                resources.insert(StructureResource(kind: "pdf", hash: hash))
            }
            for image in content.images {
                resources.insert(StructureResource(kind: "image", hash: image.resource.hash))
            }
        }
        for resource in resources {
            guard NativePackage.validHash(resource.hash) else { throw NativePackage.invalid }
            switch resource.kind {
            case "image": try prepareResource(resource.hash, at: imageURL(resource.hash), sources: sources)
            case "pdf": try prepareResource(resource.hash, at: asset(resource.hash), sources: sources)
            case "audio": break // Validated by structurePublicationData.
            default: throw NativePackage.invalid
            }
        }
        guard localRevision <= Int.max - received else { throw NativePackage.invalid }
        let newRevision = max(localRevision + received, manifest.revision, peer?.state.manifest.revision ?? 0)
        let audio = try audioClips(in: id)
        let included = Set(pages.map(\.id))
        let cues = try audio.flatMap { try audioCues(for: $0.id) }.filter { included.contains($0.page) }
        if localAudioEdit {
            let key = Self.audioClockPage
            combinedObjects[key] = try updatedAudioClock(from: manifest, prior: remoteClocks.objects[key],
                                                         clips: audio, cues: cues, now: &now)
        }
        let archive = try encodeClock(combined, objects: combinedObjects, reusing: remoteBlobs, decoded: remoteClocks)
        let structureArchive = try projectedStructureArchive(note: mergedNotebook, revision: newRevision,
            state: mergedState, pages: orderedPages, audio: audio, cues: cues)
        let structure = try structurePublicationData(for: structureArchive)
        let pendingSnapshot = PendingSnapshot(document: mergedNotebook, revision: newRevision,
                                              pages: orderedPages, audio: audio, cues: cues,
                                              tags: try tags(for: id), structureData: structure.data,
                                              inkClockPages: archive.pages,
                                              readingPosition: manifest.readingPosition.flatMap { liveSet.contains($0.pageID) ? $0 : nil })
        let versions = try mergeVersions(id, file: file, disk: manifest, peer: peer,
            keepLocal: preserve && !replacements.isEmpty, keepDisk: preserve && disk.digest != binding.digest,
            keepPeer: preserve)
        return StructureMergePlan(notebook: indexedNotebook,
                                  mergedState: mergedState, replacements: replacements,
                                  insertions: insertions, deletions: deletions, archive: archive,
                                  structureResources: structure.resources,
                                  changed: changed, revision: newRevision, localRevision: localRevision,
                                  snapshot: pendingSnapshot, versions: versions)
    }

    private func applyStructureMergePlan(_ plan: StructureMergePlan, id: UUID) throws {
        for version in plan.versions { try recordMergeVersion(version) }
        for resource in plan.structureResources where resource.kind == "pdf" {
            try db.run("INSERT OR IGNORE INTO document_assets(doc,hash) VALUES(?,?)",
                       [.text(id.uuidString), .text(resource.hash)])
        }
        for (before, after) in plan.replacements {
            try installInk(before, after)
            try installObjects(before, after)
        }
        for after in plan.insertions {
            // Never install a remote page into an ID owned by another notebook.
            try db.run("INSERT INTO pages(id,doc) VALUES(?,?)",
                       [.text(after.page.id.uuidString), .text(id.uuidString)])
            let empty = CommittedPage(page: after.page, strokes: [])
            try installInk(empty, after)
            try installObjects(empty, after)
        }
        for pageID in plan.deletions {
            try db.run("DELETE FROM strokes WHERE page=?", [.text(pageID.uuidString)])
            try db.run("DELETE FROM pages WHERE id=? AND doc=?", [.text(pageID.uuidString), .text(id.uuidString)])
        }
        try db.run("UPDATE docs SET metadata=?,revision=? WHERE id=?",
                   [.blob(try encoder.encode(plan.notebook)), .int(Int64(plan.revision)), .text(id.uuidString)])
        try saveMergeState(plan.mergedState, for: id)
        try projectStructureRows(for: id, state: plan.mergedState)
    }

    private func installObjects(_ before:CommittedPage, _ after:CommittedPage) throws {
        let oldImages = Dictionary(uniqueKeysWithValues:before.images.map { ($0.id,$0) })
        let newImages = Dictionary(uniqueKeysWithValues:after.images.map { ($0.id,$0) })
        for id in oldImages.keys where newImages[id] == nil {
            try db.run("DELETE FROM page_images WHERE page=? AND id=?",[.text(before.page.id.uuidString),.text(id.uuidString)])
        }
        for (id,image) in newImages where oldImages[id] != image {
            if oldImages[id] != nil {
                try db.run("DELETE FROM page_images WHERE page=? AND id=?",[.text(before.page.id.uuidString),.text(id.uuidString)])
            }
            try db.run("INSERT OR IGNORE INTO image_resources(hash,width,height) VALUES(?,?,?)",
                       [.text(image.resource.hash),.int(Int64(image.resource.pixelWidth)),.int(Int64(image.resource.pixelHeight))])
            try insertImage(image,on:before.page.id)
        }

        let oldShapes = Dictionary(uniqueKeysWithValues:before.shapes.map { ($0.id,$0) })
        let newShapes = Dictionary(uniqueKeysWithValues:after.shapes.map { ($0.id,$0) })
        for id in oldShapes.keys where newShapes[id] == nil {
            try db.run("DELETE FROM page_shapes WHERE page=? AND id=?",[.text(before.page.id.uuidString),.text(id.uuidString)])
        }
        for (id,shape) in newShapes where oldShapes[id] != shape {
            if oldShapes[id] != nil {
                try db.run("DELETE FROM page_shapes WHERE page=? AND id=?",[.text(before.page.id.uuidString),.text(id.uuidString)])
            }
            try insertShape(shape,on:before.page.id)
        }

        let oldTexts = Dictionary(uniqueKeysWithValues:before.textBoxes.map { ($0.id,$0) })
        let newTexts = Dictionary(uniqueKeysWithValues:after.textBoxes.map { ($0.id,$0) })
        for id in oldTexts.keys where newTexts[id] == nil {
            try db.run("DELETE FROM text_boxes WHERE page=? AND id=?",[.text(before.page.id.uuidString),.text(id.uuidString)])
        }
        for (id,box) in newTexts where oldTexts[id] != box {
            if oldTexts[id] != nil {
                try db.run("DELETE FROM text_boxes WHERE page=? AND id=?",[.text(before.page.id.uuidString),.text(id.uuidString)])
            }
            try insertText(box,on:before.page.id)
        }
        if before.layerOrder != after.layerOrder { try setLayerSlots(after.layerOrder,on:before.page.id) }
        if (before.lockedRefs ?? []) != (after.lockedRefs ?? []) { try setObjectLocks(after.lockedRefs ?? [],on:before.page.id) }
    }

    private func installInk(_ before:CommittedPage,_ after:CommittedPage) throws {
        let page = Value.text(before.page.id.uuidString)
        let existing = Dictionary(uniqueKeysWithValues:before.strokes.map { ($0.id,$0) })
        let incoming = Set(after.strokes.map(\.id))
        for mark in before.strokes where !incoming.contains(mark.id) {
            try db.run("DELETE FROM strokes WHERE id=? AND page=?",[.text(mark.id.uuidString),page])
        }
        for mark in after.strokes where existing[mark.id] != mark {
            let args:[Value] = [.blob(try encoder.encode(mark)),.text(mark.id.uuidString),page]
            if existing[mark.id] == nil {
                try db.run("INSERT INTO strokes(payload,id,page) VALUES(?,?,?)",args)
            } else {
                try db.run("UPDATE strokes SET payload=? WHERE id=? AND page=?",args)
            }
        }
        let actual = try strokes(on:before.page.id)
        if actual != after.strokes {
            // Reposition only the suffix whose paint order changed. Keep slots
            // for removed IDs so an undo on an unrelated page remains usable.
            let skip = zip(actual,after.strokes).prefix(while:{ $0 == $1 }).count
            for stroke in after.strokes.dropFirst(skip) {
                let target:[Value] = [.text(stroke.id.uuidString)]
                try db.run("DELETE FROM fragment_order WHERE child=?",target)
                try db.run("UPDATE stroke_order SET sequence=(SELECT max(sequence)+1 FROM stroke_order) WHERE stroke=?",target)
            }
            guard try strokes(on:before.page.id) == after.strokes else { throw NativePackage.invalid }
        }
    }
}
