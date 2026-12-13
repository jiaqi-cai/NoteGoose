// SPDX-License-Identifier: MPL-2.0
import Foundation
import CryptoKit
import CSQLite
import DocumentCore
import NativeDocumentIO
import NativeDocumentReader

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

typealias PageClock = [UUID:InkStamp]
typealias InkClock = [UUID:PageClock]
typealias PageObjects = [String:InkStamp]
typealias ObjectClocks = [UUID:PageObjects]

struct PageClocks: Codable {
    var strokes: PageClock
    var objects: PageObjects
}

struct DecodedClocks {
    var strokes: InkClock
    var objects: ObjectClocks
}

struct CloudVersion {
    let state:NotebookFilePackage.State
    let url:URL
    let rows:[UUID:CommittedPage]
    /// Per-page clock blobs, or nil when the file only has the v0.2 single blob.
    let clocks:[String:Data]?
    let clockComplete:Bool
}

/// A decoded clock is split per page for publication. The private binding keeps
/// one compact envelope; the package stores one immutable object per page.
struct ClockArchive {
    let pages:[String:Data]
    let binding:Data?
    let objects:ObjectClocks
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
                                       visibility:old.visibility+(old.hash.isEmpty ? 1 : 0),time:nextTime(&now))
            } else {
                guard local || prior == nil else { throw NativePackage.invalid }
                records[id] = InkStamp(position:next,generation:0,hash:hash,time:local ? nextTime(&now) : 0)
                next += 1
            }
        }
        for (id,old) in records where groups[id] == nil && !old.hash.isEmpty {
            guard local else { throw NativePackage.invalid }
            records[id] = InkStamp(position:old.position,generation:old.generation+1,hash:Data(),parent:old.hash,
                                   visibility:old.visibility+1,time:nextTime(&now))
        }
        guard records.values.allSatisfy({ $0.valid() }) else { throw NativePackage.invalid }
        let result = InkValues(clock:records,groups:groups)
        guard result.rows == strokes else { throw NativePackage.invalid }
        return result
    }

    private func objectValues(_ objects:[String:Data], prior:PageObjects, local:Bool,
                              deleted:Set<String> = [], now: inout Int64) throws -> PageObjects {
        var records = prior
        for (key,data) in objects {
            let hash = Data(SHA256.hash(data:data))
            if let old = records[key] {
                if old.hash == hash { continue }
                guard local else { throw NativePackage.invalid }
                records[key] = InkStamp(position:old.position,generation:old.generation+1,hash:hash,
                                        parent:old.hash,visibility:old.hash.isEmpty ? old.visibility+1 : old.visibility,
                                        time:nextTime(&now))
            } else {
                guard local || prior.isEmpty else { throw NativePackage.invalid }
                records[key] = InkStamp(position:0,generation:0,hash:hash,
                                        time:local ? nextTime(&now) : 0)
            }
        }
        for (key,old) in records where objects[key] == nil && !old.hash.isEmpty {
            guard local else { throw NativePackage.invalid }
            records[key] = InkStamp(position:old.position,generation:old.generation+1,hash:Data(),
                                    parent:old.hash,visibility:old.visibility+1,time:nextTime(&now))
        }
        for key in deleted where objects[key] == nil {
            let old = records[key]
            records[key] = InkStamp(position:old?.position ?? 0,generation:(old?.generation ?? 0)+1,
                                    hash:Data(),parent:old?.hash ?? Data(),visibility:(old?.visibility ?? 0)+1,
                                    time:nextTime(&now))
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
        objects["order"] = try encoder.encode(page.layerOrder)
        let locks = Array(page.lockedRefs ?? []).sorted {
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

    private func applyAudio(_ content:[String:Data], in id:UUID, sources:[URL]) throws -> ([DocumentAudio],[AudioCue]) {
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
        try db.run("DELETE FROM audio_cues WHERE clip IN (SELECT id FROM doc_audio WHERE doc=?)",[.text(id.uuidString)])
        try db.run("DELETE FROM doc_audio WHERE doc=?",[.text(id.uuidString)])
        for clip in clips {
            let local = audioURL(clip.resource.hash)
            if !FileManager.default.fileExists(atPath:local.path) {
                var copied = false
                for source in sources {
                    guard let objects = try? NotebookFilePackage.objects(source) else { continue }
                    let file = objects.appendingPathComponent(clip.resource.hash)
                    if FileManager.default.fileExists(atPath:file.path),
                       (try? FileManager.default.copyItem(at:file,to:local)) != nil { copied = true; break }
                }
                guard copied else { throw NativePackage.invalid }
            }
            try db.run("INSERT OR IGNORE INTO audio_resources(hash) VALUES(?)",[.text(clip.resource.hash)])
            try db.run("INSERT INTO doc_audio(id,doc,hash,payload) VALUES(?,?,?,?)",
                       [.text(clip.id.uuidString),.text(id.uuidString),.text(clip.resource.hash),.blob(try encoder.encode(clip))])
        }
        for cue in cues {
            try db.run("INSERT INTO audio_cues(id,clip,offsetMS,payload) VALUES(?,?,?,?)",
                       [.text(cue.id.uuidString),.text(cue.time.clip.uuidString),.int(Int64(cue.time.offsetMS)),.blob(try encoder.encode(cue))])
        }
        return (clips,cues)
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

    private func mergedPage(_ here:CommittedPage, strokes:[Stroke], objects:[String:Data]) throws -> CommittedPage {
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
        return CommittedPage(page:here.page,strokes:strokes,textBoxes:texts,images:images,shapes:shapes,
                             layerOrder:order,lockedRefs:locks)
    }

    private static let clockMagic = Data("NGCLK2\u{0}".utf8)
    static let audioClockPage = NativePackage.audioClockPage

    private func nextTime(_ current: inout Int64) -> Int64 {
        let wall = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        current = max(wall, current + 1)
        return current
    }

    private func decodeClockPages(_ pages:[String:Data], note:Notebook) throws -> DecodedClocks {
        var strokes = InkClock(), objects = ObjectClocks()
        let ids = Set(note.pages.map(\.id)).union([Self.audioClockPage])
        for (key,data) in pages {
            guard let id = UUID(uuidString:key), ids.contains(id), !data.isEmpty,
                  data.count <= NativePackage.maxPage else { throw NativePackage.invalid }
            let page:PageClocks
            if let archive = try? decoder.decode(PageClocks.self,from:data) {
                page = archive
            } else {
                page = PageClocks(strokes:try decoder.decode(PageClock.self,from:data),objects:[:])
            }
            guard page.strokes.values.allSatisfy({ $0.valid() }),
                  page.objects.values.allSatisfy({ $0.valid() }) else { throw NativePackage.invalid }
            if !page.strokes.isEmpty { strokes[id] = page.strokes }
            if !page.objects.isEmpty { objects[id] = page.objects }
        }
        return DecodedClocks(strokes:strokes,objects:objects)
    }

    func decodeClock(_ bytes:Data?, note:Notebook) throws -> DecodedClocks {
        guard let bytes else { return DecodedClocks(strokes:[:],objects:[:]) }
        if bytes.starts(with:Self.clockMagic) {
            let body = Data(bytes.dropFirst(Self.clockMagic.count))
            guard body.count <= NativePackage.maxPage else { throw NativePackage.invalid }
            return try decodeClockPages(try decoder.decode([String:Data].self,from:body),note:note)
        }
        // v0.2 and v0.3 stored the whole ink clock as one dictionary.
        guard bytes.count <= NativePackage.maxPage else { throw NativePackage.invalid }
        let clock = try decoder.decode(InkClock.self,from:bytes)
        guard Set(clock.keys).isSubset(of:Set(note.pages.map(\.id))),
              clock.values.allSatisfy({ $0.values.allSatisfy { $0.valid() } }) else { throw NativePackage.invalid }
        return DecodedClocks(strokes:clock,objects:[:])
    }

    func encodeClock(_ clock:InkClock, objects:ObjectClocks = [:]) throws -> ClockArchive {
        var pages = [String:Data]()
        var pageIDs = Set(clock.keys).union(objects.keys)
        pageIDs.remove(Self.audioClockPage)
        for page in pageIDs {
            let archive = PageClocks(strokes:clock[page] ?? [:],objects:objects[page] ?? [:])
            guard !archive.strokes.isEmpty || !archive.objects.isEmpty else { continue }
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

    /// Decode a manifest clock from per-page objects or the v0.2 single blob.
    /// `complete` is false when a referenced object is missing or corrupt; the
    /// caller then treats the note as having no merge history instead of
    /// publishing a potentially incorrect merge.
    private func decodeManifestClock(_ manifest:NativePackage.Manifest, clocks:[String:Data]?,
                                     in folder:URL?, note:Notebook) throws -> (DecodedClocks,Bool) {
        if manifest.pageInkClocks != nil {
            let blobs = clocks ?? folder.flatMap { try? NotebookFilePackage.readClocks(manifest,in:$0) }
            guard let blobs else { return (DecodedClocks(strokes:[:],objects:[:]),false) }
            do { return (try decodeClockPages(blobs,note:note),true) }
            catch { return (DecodedClocks(strokes:[:],objects:[:]),false) }
        }
        return (try decodeClock(manifest.inkClock,note:note),true)
    }

    /// Build the private binding envelope for an opened file. A failure to read
    /// clock objects returns nil, preserving normal reading and conflict safety.
    func bindingClock(for manifest:NativePackage.Manifest, in folder:URL?) throws -> Data? {
        guard manifest.pageInkClocks != nil else { return manifest.inkClock }
        guard let folder, let clocks = try? NotebookFilePackage.readClocks(manifest,in:folder) else { return nil }
        let decoded = try decodeClockPages(clocks,note:manifest.document)
        return try encodeClock(decoded.strokes,objects:decoded.objects).binding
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
            let clocks = try? NotebookFilePackage.readClocks(state.manifest,in:source)
            return CloudVersion(state:state,url:source,rows:rows,clocks:clocks,
                                clockComplete:state.manifest.pageInkClocks == nil || clocks != nil)
        }
        guard let result = try reconcileCloud(id,at:target,binding:binding,peer:version) else { throw NativePackage.invalid }
        return result
    }

    func reconcileVersions(_ id:UUID, at url:URL) throws -> Set<UUID> {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var pages = Set<UUID>()
        for version in NSFileVersion.unresolvedConflictVersionsOfItem(at:url) ?? [] {
            let source = version.url
            guard version.isConflict, !version.isResolved, source != url else { continue }
            // Unsupported branches stay visible to Files. Only acknowledge
            // a version after both the SQL commit and the binding succeeded.
            if let merged = try? mergeCloudVersion(source,into:id) {
                pages.formUnion(merged)
                if version.isConflict && !version.isResolved { version.isResolved = true }
            }
        }
        return pages
    }

    func clockForFullSave(_ snapshot:DocumentSnapshot, from old:NotebookFilePackage.State, link:FileLink) throws -> ClockArchive? {
        guard link.external == true,old.manifest.document.id == snapshot.document.id,
              let bytes = link.inkClock ?? old.manifest.inkClock else { return nil }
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
        return strokes.isEmpty && objects.isEmpty ? nil : try encodeClock(strokes,objects:objects)
    }

    /// Only the ink may differ between two branches. Images, audio, linked
    /// objects, text, shapes, layers and locks must be identical; they are then
    /// carried through unchanged while the stroke registers merge.
    static func sameNonInk(_ a:CommittedPage, _ b:CommittedPage) -> Bool {
        a.page == b.page && a.textBoxes == b.textBoxes && a.shapes == b.shapes &&
        a.images == b.images && a.layerOrder == b.layerOrder && a.lockedRefs == b.lockedRefs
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

    func reconcileCloud(_ id:UUID, at url:URL, binding:FileLink, opening:Bool = false,
                        peer:CloudVersion? = nil) throws -> Set<UUID>? {
        guard binding.external == true, binding.fileDocumentID == id,
              Self.cloudPath(url) != nil, LocalDocuments.isOutsideDocuments(url) else { return nil }
        if peer == nil, try revision(id) == binding.revision {
            let same = try Self.readSelectedFile(url) { actual in
                let state = try NotebookFilePackage.read(actual)
                guard state.digest == binding.digest, state.manifest.document.id == id else { return false }
                if opening { try NotebookFilePackage.verifyObjects(state,in:actual) }
                return true
            }
            if same {
                if opening {
                    try bind(id,at:url,writer:binding.writer,digest:binding.digest,revision:binding.revision,
                             fileDocumentID:id,fileRevision:binding.fileRevision,retired:binding.retired,
                             external:true,inkClock:binding.inkClock)
                }
                return []
            }
        }
        return try Self.coordinatedWrite(url) { actual -> Set<UUID>? in
            guard let current = try link(id),current.external == true,current.fileDocumentID == id,
                  current.digest == binding.digest,current.revision == binding.revision,
                  current.writer == binding.writer,
                  ((try? current.url().standardizedFileURL.resolvingSymlinksInPath().path) ?? current.path) ==
                    actual.standardizedFileURL.resolvingSymlinksInPath().path else {
                throw NoteError.invalid("文稿在打开期间改变，请重新打开")
            }
            let state = try NotebookFilePackage.read(actual)
            guard state.manifest.document.id == id else { return nil }
            let receipt = try db.transaction { () -> (InkReceipt,ClockArchive,Int)? in
                try mergeCloud(id,at:actual,binding:current,disk:state,peer:peer)
            }
            guard let (result,clock,rev) = receipt else { return nil }
            let written = result.publication
            let hashes = Set(written.manifest.entries.map(\.sha256))
            let replaced = state.manifest.entries.filter { !hashes.contains($0.sha256) }
            let expired = state.digest == current.digest ? current.retired ?? [] : []
            let retired = replaced.isEmpty ? expired : replaced
            try bind(id,at:url,writer:current.writer,digest:written.digest,revision:rev,fileDocumentID:id,
                     fileRevision:written.manifest.revision,retired:retired.isEmpty ? nil : retired,external:true,inkClock:clock.binding)
            if !replaced.isEmpty { NotebookFilePackage.retire(expired,after:written,in:actual) }
            return result.changed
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

    private func mergeCloud(_ id:UUID, at file:URL, binding:FileLink, disk:NotebookFilePackage.State,
                            peer:CloudVersion?) throws -> (InkReceipt,ClockArchive,Int)? {
        let manifest = disk.manifest, local = try revision(id)
        let note = try notebook(id)
        guard note == manifest.document, manifest.fileWriter != nil,
              try tags(for:id) == (manifest.tags ?? []),
              local >= binding.revision,
              manifest.entries.allSatisfy({ $0.kind == .page || $0.kind == .pdf || $0.kind == .image || $0.kind == .audio }) else { return nil }
        var hashes = Set(note.pages.compactMap(note.hash(for:)))
        if let source = note.sourceHash { hashes.insert(source) }
        guard hashes == Set(manifest.entries.filter { $0.kind == .pdf }.map(\.key)) else { return nil }
        let entries = manifest.entries.filter { $0.kind == .page }
        guard entries.map(\.key) == note.pages.map({ $0.id.uuidString }) else { return nil }
        try NotebookFilePackage.verifyObjects(disk,in:file)
        let directory = try NotebookFilePackage.objects(file)
        let prior = try decodeClock(binding.inkClock,note:note)
        let (remote,remoteComplete) = try decodeManifestClock(manifest,clocks:nil,in:file,note:note)
        let same = binding.digest == disk.digest
        var other = DecodedClocks(strokes:[:],objects:[:]), peerComplete = true
        if let peer {
            (other,peerComplete) = try decodeManifestClock(peer.state.manifest,clocks:peer.clocks,in:nil,note:note)
        }
        if let peer {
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
        var updates = [CommittedPage](), changed = Set<UUID>()
        var replace = [(CommittedPage,CommittedPage)](), preserve = false, received = 0
        var oldLocal = [UUID](), oldRemote = [UUID](), common = 0
        let legacy = (!same && !diskHasClock && binding.inkClock == nil) ||
                     (same && peer != nil && !peerHasClock && binding.inkClock == nil) ||
                     !remoteComplete || !peerComplete
        let legacyRevision = peer?.state.manifest.revision ?? manifest.revision
        var diskCheck = try DocumentValidation(note,images:[:],requireImageResources:false)
        // On the common path only load pages touched by this batch of local
        // addStroke commands. A structural change still goes to the full writer.
        var touched:Set<String>?
        if same,peer == nil,local > binding.revision,diskHasClock {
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
            var localValues = try values(here.strokes,prior:same ? diskValues.clock : prior.strokes[page.id],local:true,now:&now)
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
        let (mergedClips,mergedCues) = try applyAudio(audioMerge.content,in:id,
                                                      sources:[file] + (peer.map { [$0.url] } ?? []))
        let audioChanged = mergedClips != localClips || mergedCues != localCues
        if audioChanged {
            received = max(received,1)
            changed.formUnion(note.pages.map(\.id))
        }
        if legacy {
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
        let archive = try encodeClock(combined,objects:combinedObjects)
        guard local < Int.max-received else { throw NativePackage.invalid }
        let revision = max(local+received,manifest.revision,peer?.state.manifest.revision ?? 0)
        func remember(_ pages:[String], at revision:Int) throws {
            // Multiple provider notifications for one conflict must not
            // manufacture a new version for the same set of pages.
            let label = String(localized:"同步前的笔迹")
            let versions = try db.query("""
                SELECT id FROM notebook_versions WHERE doc=? AND label=? AND revision=? AND pageCount=?
                """,[.text(id.uuidString),.text(label),.int(Int64(revision)),.int(Int64(pages.count))]) {
                String(cString:sqlite3_column_text($0,0))
            }
            for version in versions {
                let saved = try db.query("SELECT hash FROM version_pages WHERE version=? ORDER BY position",[.text(version)]) {
                    String(cString:sqlite3_column_text($0,0))
                }
                if pages == saved { return }
            }
            _ = try recordVersion(note,revision:revision,audio:[],cues:[],tags:manifest.tags ?? [],pageHashes:pages,
                                  name:label,assets:["pdf":hashes])
        }
        if preserve && !replace.isEmpty {
            try remember(note.pages.map { try retainVersionPage(encoder.encode(committedPage($0))) },at:local)
        }
        if preserve && !same && !updates.isEmpty {
            try remember(entries.map { try retainVersionPage(encoder.encode(readPage($0,directory:directory))) },at:manifest.revision)
        }
        if preserve,let peer,replace.isEmpty || legacy {
            try remember(note.pages.map { page in
                guard let branch = peer.rows[page.id] else { throw NativePackage.invalid }
                return try retainVersionPage(encoder.encode(branch))
            },at:peer.state.manifest.revision)
        }
        for (before,after) in replace {
            try installInk(before,after)
            try installObjects(before,after,sources:[file] + (peer.map { [$0.url] } ?? []))
        }
        if revision != local {
            try db.run("UPDATE docs SET revision=? WHERE id=?",[.int(Int64(revision)),.text(id.uuidString)])
        }
        guard try NotebookFilePackage.verifiedDigest(file) == disk.digest else {
            throw NoteError.invalid("文稿在打开期间改变，请重新打开")
        }
        let publication:NotebookFilePackage.State
        if !updates.isEmpty || audioChanged ||
            ((combined != remote.strokes || combinedObjects != remote.objects) && (diskHasClock || local != binding.revision || peer != nil)) {
            publication = try NotebookFilePackage.update(disk,at:file,pages:updates,revision:revision,
                                                         cues:mergedCues,writer:UUID(),position:manifest.readingPosition,
                                                         pageInkClocks:archive.pages,
                                                         imageSource:imageURL,audio:mergedClips,audioSource:audioURL)
        } else { publication = disk }
        return (InkReceipt(publication:publication,changed:changed),archive,revision)
    }

    private func installObjects(_ before:CommittedPage, _ after:CommittedPage, sources:[URL]) throws {
        let oldImages = Dictionary(uniqueKeysWithValues:before.images.map { ($0.id,$0) })
        let newImages = Dictionary(uniqueKeysWithValues:after.images.map { ($0.id,$0) })
        for id in oldImages.keys where newImages[id] == nil {
            try db.run("DELETE FROM page_images WHERE page=? AND id=?",[.text(before.page.id.uuidString),.text(id.uuidString)])
        }
        for (id,image) in newImages where oldImages[id] != image {
            if oldImages[id] != nil {
                try db.run("DELETE FROM page_images WHERE page=? AND id=?",[.text(before.page.id.uuidString),.text(id.uuidString)])
            }
            let local = imageURL(image.resource.hash)
            if !FileManager.default.fileExists(atPath:local.path) {
                try FileManager.default.createDirectory(at:local.deletingLastPathComponent(),withIntermediateDirectories:true)
                var copied = false
                for source in sources {
                    guard let objects = try? NotebookFilePackage.objects(source) else { continue }
                    let file = objects.appendingPathComponent(image.resource.hash)
                    if FileManager.default.fileExists(atPath:file.path),
                       (try? FileManager.default.copyItem(at:file,to:local)) != nil { copied = true; break }
                }
                guard copied else { throw NativePackage.invalid }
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
