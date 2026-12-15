import DocumentCore
import Foundation
import NativeDocumentIO
import NativeDocumentReader
import AudioEngine
import ImageEngine

public struct ImportedNotebook:Sendable {
    public let notebook:Notebook
    public let originalID:UUID
    public let version:UUID?
}

private struct IncomingAsset {
    let entry: NativePackage.Entry
    let file, destination: URL
    let stamp: ImportFileStamp
}

extension NotebookStore {
    public nonisolated func importNative(_ url: URL, folder: UUID? = nil, copyIfPresent: Bool = false, copyTitle:String? = nil,
                                         inspectPDF: @escaping @Sendable (URL) throws -> [NotePage]) async throws -> Notebook {
        try await receiveNative(url,folder:folder,copyIfPresent:copyIfPresent,copyTitle:copyTitle,
                                incomingLabel:nil,delivery:nil,allowsVersion:nil,inspectPDF:inspectPDF).notebook
    }

    public nonisolated func importFileVersion(_ url:URL,folder:UUID? = nil,delivery:Delivery? = nil,
        allowsVersion:(@Sendable (URL)throws->Bool)? = nil,
        inspectPDF:@escaping @Sendable (URL)throws->[NotePage]) async throws -> ImportedNotebook {
        try await receiveNative(url,folder:folder,copyIfPresent:true,copyTitle:nil,
            incomingLabel:String(localized: "从文件导入 · ")+(delivery?.title ?? url.deletingPathExtension().lastPathComponent),delivery:delivery,allowsVersion:allowsVersion,inspectPDF:inspectPDF)
    }

    nonisolated func importConflict(_ url: URL, original: UUID, title: String, receipt: Delivery,
                                    inspectPDF: @escaping @Sendable (URL) throws -> [NotePage]) async throws -> Notebook {
        try await receiveNative(url, folder: nil, copyIfPresent: true, copyTitle: title, incomingLabel: nil,
                                delivery: receipt, allowsVersion: nil, conflictSource: original, inspectPDF: inspectPDF).notebook
    }

    private nonisolated func receiveNative(_ url:URL,folder:UUID?,copyIfPresent:Bool,copyTitle:String?,incomingLabel:String?,delivery:Delivery?,
        allowsVersion:(@Sendable (URL)throws->Bool)?,conflictSource: UUID? = nil, inspectPDF:@escaping @Sendable (URL)throws->[NotePage]) async throws -> ImportedNotebook {
        try Task.checkCancellation()
        let task = Task.detached {
            try Task.checkCancellation()
            let workspace = try ImportWorkspace(library: self.root)
            defer { workspace.remove() }
            let directory = workspace.directory
            let manifest = try Self.readSelectedFile(url) { file in
                if let conflictSource {
                    let state = try NotebookFilePackage.read(file)
                    guard state.manifest.document.id == conflictSource,
                          state.digest.map({ String(format: "%02x", $0) }).joined() == delivery?.hash
                    else { throw NativePackage.invalid }
                } else if let delivery, try ImportFileStamp.digest(file) != delivery.hash {
                    throw NoteError.invalid("分享笔记原件校验失败")
                }
                return try NativePackage.unpack(file,in:directory)
            }
            let note = manifest.document
            let pages = note.pages
            guard manifest.entries.filter({ $0.kind == .page }).map(\.key) == pages.map(\.id.uuidString) else {
                throw NativePackage.invalid
            }
            let structure: PageStructureArchive?
            if manifest.pageStructure != nil {
                let data = try Data(contentsOf: directory.appendingPathComponent("structure"))
                let decoded = try PropertyListDecoder().decode(PageStructureArchive.self, from: data)
                guard decoded.document == manifest.document.id else { throw NativePackage.invalid }
                structure = decoded
            } else {
                structure = nil
            }
            let archiveResources = Set((structure?.pages.flatMap(\.resources) ?? []) +
                                       (structure?.tombstones.flatMap(\.resources) ?? []))
            let declaredAudio = Set((manifest.audio ?? []).map { $0.resource.hash })
            guard Set(archiveResources.filter { $0.kind == "audio" }.map(\.hash)).isSubset(of: declaredAudio) else {
                throw NoteError.invalid("恢复分支中的音频资源暂未支持")
            }
            let archivePDFs = Set(archiveResources.filter { $0.kind == "pdf" }.map(\.hash))
            var versionLabel = incomingLabel
            var sources = [String:[NotePage]](), images = [String:ImageResource]()
            var audioResources = [String:AudioResource]()
            var assets = [IncomingAsset]()
            for (index,entry) in manifest.entries.enumerated() {
                try Task.checkCancellation()
                if entry.kind == .page { continue }
                let file = directory.appendingPathComponent(String(index))
                // unpack verified each digest. Hold the identity across the
                // inspecting callbacks and the handoff to the database actor.
                guard let stamp = try ImportFileStamp.read(file) else { throw NativePackage.invalid }
                let destination: URL
                switch entry.kind {
                case .pdf:
                    destination = self.asset(entry.key)
                    sources[entry.key] = try inspectPDF(file)
                    if versionLabel != nil,try allowsVersion?(file) != true { versionLabel = nil }
                case .image:
                    destination = self.imageURL(entry.key)
                    images[entry.key] = try ImageSource(file).resource
                case .audio:
                    destination = self.audioURL(entry.key)
                    audioResources[entry.key] = try AudioSource.inspect(file)
                case .page: continue
                }
                assets.append(IncomingAsset(entry: entry, file: file, destination: destination, stamp: stamp))
            }
            let clips = manifest.audio ?? [], cues = manifest.cues ?? []
            guard manifest.version >= 6 || (clips.isEmpty && cues.isEmpty && audioResources.isEmpty),
                  Set(clips.map { $0.resource.hash }) == Set(audioResources.keys),
                  Set(clips.map(\.id)).count == clips.count, Set(cues.map(\.id)).count == cues.count,
                  clips.allSatisfy({ audioResources[$0.resource.hash] == $0.resource && !$0.name.isEmpty }) else { throw NativePackage.invalid }
            let clipByID = Dictionary(uniqueKeysWithValues:clips.map { ($0.id,$0) }), pageIDs = Set(pages.map(\.id))
            for cue in cues {
                guard let clip = clipByID[cue.time.clip], (0...clip.resource.durationMS).contains(cue.time.offsetMS),
                      pageIDs.contains(cue.page) else { throw NativePackage.invalid }
            }
            var required = Set(pages.compactMap(note.hash(for:)))
            if let primary = note.sourceHash { required.insert(primary) }
            guard required.isSubset(of: Set(sources.keys)),
                  Set(sources.keys).isSubset(of: required.union(archivePDFs)) else { throw NativePackage.invalid }
            for page in pages {
                try Task.checkCancellation()
                guard manifest.version >= 8 || page.bookmarks?.isEmpty != false,
                      manifest.version >= 4 || page.originalMapping == nil,
                      manifest.version >= 9 || page.retainedCrop == nil else { throw NativePackage.invalid }
                if let index = page.sourceIndex {
                    guard let hash = note.hash(for:page), let source = sources[hash], source.indices.contains(index),
                          source[index].mapping == page.physicalMapping else { throw NativePackage.invalid }
                }
            }
            while true {
                try Task.checkCancellation()
                var existing = [URL: ImportFileStamp]()
                for asset in assets {
                    if let stamp = try ImportFileStamp.read(asset.destination) {
                        guard try ImportFileStamp.digest(asset.destination) == asset.entry.key else {
                            throw NoteError.invalid("库中同名原件的哈希不符")
                        }
                        existing[asset.destination] = stamp
                    }
                }
                if let result = try await self.installNative(manifest, from: directory, assets: assets, existing: existing,
                    images: images, folder: folder, copyIfPresent: copyIfPresent, copyTitle: copyTitle,
                    incomingLabel: versionLabel, delivery: delivery, structure: structure, archiveResources: archiveResources) {
                    return result
                }
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func installNative(_ manifest: NativePackage.Manifest, from directory: URL, assets: [IncomingAsset],
        existing: [URL: ImportFileStamp], images: [String:ImageResource], folder: UUID?, copyIfPresent: Bool,
        copyTitle: String?, incomingLabel: String?, delivery: Delivery?, structure: PageStructureArchive?,
        archiveResources: Set<StructureResource>) throws -> ImportedNotebook? {
        try Task.checkCancellation()
        let source = manifest.document
        var createdFiles = [URL]()
        return try db.transaction {
            do {
                if let prior = try delivered(delivery) { return ImportedNotebook(notebook:prior,originalID:source.id,version:nil) }
                for asset in assets {
                    guard try ImportFileStamp.read(asset.file) == asset.stamp else { throw NativePackage.invalid }
                    // Another window can install the same asset while we are
                    // hashing. Release the writer before checking those bytes.
                    guard try ImportFileStamp.read(asset.destination) == existing[asset.destination] else { return nil }
                }
                let exists = try !db.query("SELECT 1 FROM docs WHERE id=?",[.text(source.id.uuidString)],read:{ _ in true }).isEmpty
                guard !exists || copyIfPresent else { throw NoteError.invalid("资料库已包含同一身份的笔记本") }
                if let copyTitle {
                    guard exists,copyIfPresent,!copyTitle.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,!copyTitle.contains("\0") else {
                        throw NoteError.invalid("恢复副本的来源或名称无效")
                    }
                }
                // Trashed originals remain in the bin. Their incoming copies open normally.
                let compare = try incomingLabel != nil && exists && !db.query("SELECT 1 FROM library WHERE doc=? AND trashed=0",
                    [.text(source.id.uuidString)],read:{ _ in true }).isEmpty
                var different = false
                if compare {
                    let local = try notebook(source.id)
                    let clips = try audioClips(in:source.id)
                    let cues = try clips.flatMap { try audioCues(for:$0.id) }
                    let labels = try tags(for:source.id)
                    different = local != source || clips != (manifest.audio ?? []) ||
                        cues != (manifest.cues ?? []) || Set(labels) != Set(manifest.tags ?? [])
                }
                var identities = NativeIdentities(copy:exists,copyTitle:copyTitle)
                guard source.contents == nil || manifest.version >= 10 else { throw NativePackage.invalid }
                var validation = try DocumentValidation(source,images:images)
                let note = identities.document(source)
                try insert(note,folder:folder)
                if let tags = manifest.tags {
                    guard manifest.version >= 7,Set(tags.map(LibraryTag.key)).count == tags.count else { throw NativePackage.invalid }
                    for title in tags { try insertTag(title,into:note.id) }
                }
                for asset in assets {
                    let entry = asset.entry, target = asset.destination
                    if existing[target] == nil {
                        try FileManager.default.moveItem(at:asset.file,to:target)
                        createdFiles.append(target)
                    }
                    if entry.kind == .pdf {
                        try db.run("INSERT INTO document_assets(doc,hash) VALUES(?,?)",[.text(note.id.uuidString),.text(entry.key)])
                    } else if entry.kind == .audio {
                        try db.run("INSERT OR IGNORE INTO audio_resources(hash) VALUES(?)",[.text(entry.key)])
                    } else if let resource = images[entry.key] {
                        try db.run("INSERT OR IGNORE INTO image_resources(hash,width,height) VALUES(?,?,?)",[
                            .text(entry.key),.int(Int64(resource.pixelWidth)),.int(Int64(resource.pixelHeight))])
                    }
                }
                var usedImages = Set<String>(), pageIndex = 0
                for (index,entry) in manifest.entries.enumerated() where entry.kind == .page {
                    try Task.checkCancellation()
                    let file = directory.appendingPathComponent(String(index))
                    let stored = try decoder.decode(CommittedPage.self,from:Data(contentsOf:file,options:.mappedIfSafe))
                    let page = note.pages[pageIndex]
                    guard stored.page == source.pages[pageIndex] else { throw NativePackage.invalid }
                    guard (manifest.version >= 2 || !stored.hasRotatedObjects), (manifest.version >= 3 || stored.lockedRefs?.isEmpty != false) else { throw NativePackage.invalid }
                    guard manifest.version >= 11 || stored.textBoxes.allSatisfy({ $0.styleRuns == nil }) else { throw NativePackage.invalid }
                    guard manifest.version >= 12 || stored.textBoxes.allSatisfy({ $0.layoutVersion != 4 }) else { throw NativePackage.invalid }
                    guard manifest.supportsColors(of:stored) else { throw NativePackage.invalid }
                    let links = stored.objectLinks
                    guard manifest.version >= 5 || links.isEmpty else { throw NativePackage.invalid }
                    try validation.validate(stored)
                    if compare && !different { different = try committedPage(stored.page) != stored }
                    let record = identities.content(stored,for:page)
                    pageIndex += 1
                    guard record.page == page else { throw NativePackage.invalid }
                    for ink in record.strokes {
                        try db.run("INSERT INTO strokes(id,page,payload) VALUES(?,?,?)",[
                            .text(ink.id.uuidString),.text(page.id.uuidString),.blob(try encoder.encode(ink))])
                    }
                    for shape in record.shapes { try insertShape(shape,on:page.id) }
                    for box in record.textBoxes { try insertText(box,on:page.id) }
                    for image in record.images {
                        try insertVerifiedImage(image,on:page.id)
                        usedImages.insert(image.resource.hash)
                    }
                    if !record.layerOrder.isEmpty { try setLayerSlots(record.layerOrder,on:page.id) }
                    if let locks = record.lockedRefs {
                        try setObjectLocks(locks,on:page.id)
                    }
                }
                for clip in manifest.audio ?? [] {
                    try insertClip(DocumentAudio(id:identities.id(clip.id),name:clip.name,resource:clip.resource),in:note.id)
                }
                for cue in manifest.cues ?? [] {
                    let target = AudioStamp(clip:identities.id(cue.time.clip),offsetMS:cue.time.offsetMS)
                    try insertCue(AudioCue(id:identities.id(cue.id),page:identities.id(cue.page),stroke:cue.stroke.map { identities.id($0) },time:target))
                }
                let archivedImages = Set(archiveResources.filter { $0.kind == "image" }.map(\.hash))
                guard usedImages.union(archivedImages) == Set(images.keys) else { throw NativePackage.invalid }
                if let structure {
                    if note.id == source.id {
                        try installStructureArchive(structure, for: note.id)
                    } else {
                        // A copied notebook gets an independent sync history.
                        _ = try ensureMergeState(for: note.id, note: note)
                    }
                }
                try db.run("UPDATE docs SET revision=? WHERE id=?",[.int(Int64(manifest.revision)),.text(note.id.uuidString)])
                var version:UUID?
                if different,let incomingLabel {
                    var pages = [String]()
                    var assets = [String:Set<String>]()
                    for (index,entry) in manifest.entries.enumerated() {
                        switch entry.kind {
                        case .page:
                            let data = try Data(contentsOf:directory.appendingPathComponent(String(index)),options:.mappedIfSafe)
                            pages.append(try retainVersionPage(data))
                        default: assets[entry.kind.rawValue,default:[]].insert(entry.key)
                        }
                    }
                    version = try recordVersion(source,revision:manifest.revision,audio:manifest.audio ?? [],cues:manifest.cues ?? [],
                        tags:manifest.tags ?? [],pageHashes:pages,name:incomingLabel,assets:assets)
                }
                try Task.checkCancellation()
                try recordDelivery(delivery,for:note)
                return ImportedNotebook(notebook:note,originalID:source.id,version:version)
            } catch {
                // The write transaction still excludes competing vault installers.
                for url in createdFiles { try FileManager.default.removeItem(at:url) }
                throw error
            }
        }
    }
}

/// A collision imports an independent copy when requested. Remap layer tombstones and
/// erased ancestor IDs too, so related fragments retain their provenance within the copy.
private struct NativeIdentities {
    let copy: Bool
    private var pagesByID = [UUID:UUID]()
    private var assigned = [UUID:UUID]()
    let copyTitle:String?
    init(copy: Bool,copyTitle:String?) { self.copy = copy; self.copyTitle = copyTitle }

    mutating func id(_ old: UUID) -> UUID {
        if !copy { return old }
        if let saved = assigned[old] { return saved }
        let next = UUID()
        assigned[old] = next
        return next
    }

    mutating func document(_ source: Notebook) -> Notebook {
        guard copy else { return source }
        let pages = source.pages.map { page in
            NotePage(id:id(page.id),mapping:page.mapping,sourceIndex:page.sourceIndex,
                     hasSourceAnnotations:page.hasSourceAnnotations,template:page.template,assetHash:page.assetHash,originalMapping:page.originalMapping,retainedCrop:page.retainedCrop).withBookmarks((page.bookmarks ?? []).map { $0.withID(id($0.id)) })
        }
        pagesByID = Dictionary(uniqueKeysWithValues:zip(source.pages.map(\.id),pages.map(\.id)))
        return Notebook(id:id(source.id),title:copyTitle ?? (source.title+String(localized: "（导入副本）")),sourceHash:source.sourceHash,pages:pages,coverPageID:source.coverPageID.flatMap { pagesByID[$0] },contents:source.contents?.projected(onto:Set(pagesByID.keys),remapping:pagesByID))
    }

    mutating func content(_ source: CommittedPage, for page: NotePage) -> CommittedPage {
        guard copy else { return source }
        let strokes = source.strokes.map { stroke in
            Stroke(id:id(stroke.id),raw:stroke.raw,center:stroke.center,outline:stroke.outline,brush:stroke.brush,
                   fragmentOf:stroke.fragmentOf.map { id($0) },additionalContours:stroke.additionalContours,link:stroke.link?.remapped(using:pagesByID),highlightedText:stroke.highlightedText,highlightGlyphs:stroke.highlightGlyphs)
                .withPlacement(of:stroke).recolored(stroke.inkColor ?? .graphite)
        }
        let shapes = source.shapes.map { PageShape(id:id($0.id),kind:$0.kind,start:$0.start,end:$0.end,color:$0.color,lineWidth:$0.lineWidth,rotation:$0.rotation,link:$0.link?.remapped(using:pagesByID)) }
        let images = source.images.map { PageImage(id:id($0.id),resource:$0.resource,frame:$0.frame,rotation:$0.rotation,link:$0.link?.remapped(using:pagesByID)) }
        let boxes = source.textBoxes.map { TextBox(id:id($0.id),text:$0.text,frame:$0.frame,layoutVersion:$0.layoutVersion,originalLayoutWidth:$0.originalLayoutWidth,inkColor:$0.inkColor,rotation:$0.rotation,link:$0.link?.remapped(using:pagesByID),styleRuns:$0.styleRuns) }
        let order = source.layerOrder.map { LayerRef($0.kind,id($0.id)) }
        let locks = Set((source.lockedRefs ?? []).map { LayerRef($0.kind,id($0.id)) })
        return CommittedPage(page:page,strokes:strokes,textBoxes:boxes,images:images,shapes:shapes,layerOrder:order,lockedRefs:locks)
    }
}
