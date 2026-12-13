// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import Foundation
import NativeDocumentIO
import TextEngine

/// Validate decoded data before importing or publishing it. Codable can bypass
/// validating initializers. Keep only identity information between page records.
struct DocumentValidation {
    private struct Owner {
        let page:UUID
        let kind:LayerRef.Kind
        var active = false
        var slot = false
    }
    private var owners = [UUID:Owner]()
    private let pages:Set<UUID>
    private let images:[String:ImageResource]
    private let requireImageResources:Bool

    init(_ note:Notebook, images:[String:ImageResource], requireImageResources:Bool = true,
         detachedPages:() throws -> Set<UUID> = { [] }) throws {
        self.images = images
        self.requireImageResources = requireImageResources
        pages = Set(note.pages.map(\.id))
        guard !note.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,!note.title.contains("\0"),
              !pages.isEmpty,pages.count == note.pages.count else { throw NativePackage.invalid }
        try note.contents?.validate()
        var targets = Set(note.contents?.headings.compactMap(\.pageID) ?? [])
        if let cover = note.coverPageID { targets.insert(cover) }
        targets.subtract(pages)
        if !targets.isEmpty {
            guard try targets.isSubset(of:detachedPages()) else { throw NativePackage.invalid }
        }
        var bookmarks = Set<UUID>()
        for page in note.pages {
            let mapping = try PageMapping(crop:page.mapping.crop,rotation:page.mapping.rotation)
            guard mapping == page.mapping,mapping.crop.isFiniteRectangle else { throw NativePackage.invalid }
            if let original = page.originalMapping {
                guard original.crop.isFiniteRectangle,original != mapping,[0,90,180,270].contains(original.rotation),
                      original.crop == mapping.crop || page.retainedCrop != nil else { throw NativePackage.invalid }
            }
            if let extent = page.retainedCrop {
                guard extent.isFiniteRectangle,extent.contains(mapping.crop),
                      extent.contains(page.physicalMapping.crop) else { throw NativePackage.invalid }
            }
            if let index = page.sourceIndex {
                guard index >= 0,index < Int.max,note.hash(for:page) != nil else { throw NativePackage.invalid }
            } else if page.assetHash != nil { throw NativePackage.invalid }
            for bookmark in page.bookmarks ?? [] {
                guard bookmarks.insert(bookmark.id).inserted else { throw NativePackage.invalid }
                try bookmark.validate(on:page)
            }
        }
    }

    mutating func validate(_ record:CommittedPage) throws {
        let page = record.page
        for ink in record.strokes { try validate(.ink(ink),on:page) }
        for shape in record.shapes { try validate(.shape(shape),on:page) }
        for box in record.textBoxes { try validate(.text(box),on:page) }
        for image in record.images { try validate(.image(image),on:page) }
        for ref in record.layerOrder { try validateSlot(ref,on:page.id) }
        for ref in record.lockedRefs ?? [] { try validateLock(ref,on:page.id) }
    }

    mutating func validate(_ object:PageObject,on page:NotePage) throws {
        let ref = object.ref
        // An earlier page cannot have a slot for an object owned by this page.
        guard !pages.contains(ref.id),owners[ref.id] == nil else { throw NativePackage.invalid }
        owners[ref.id] = Owner(page:page.id,kind:ref.kind,active:true)
        try object.link?.validate()
        let bounds = page.mapping.canonical(page.retainedCrop ?? page.mapping.crop)
        switch object {
        case .ink(let stroke): try Self.validateInk(stroke)
        case .shape(let shape): try shape.validate(in:bounds)
        case .text(let box):
            let f = box.frame
            guard box.supportedLayout,f.isFiniteRectangle,box.rotation?.isFinite != false,
                  f.rotatedBounds(box.rotation).fits(bounds) else { throw NativePackage.invalid }
            let layout = try TextBoxLayout(box)
            guard layout.substitutedFont || abs(f.height-layout.height) <= 1e-8*max(1,layout.height) else {
                throw NativePackage.invalid
            }
        case .image(let image):
            if requireImageResources {
                guard images[image.resource.hash] == image.resource else { throw NativePackage.invalid }
            }
            try Self.validateImage(image,in:bounds)
        }
    }

    // Deleted objects retain slots for undo. Locks always belong to live objects.
    mutating func validateSlot(_ ref:LayerRef,on page:UUID) throws {
        var owner = owners[ref.id] ?? Owner(page:page,kind:ref.kind)
        guard !pages.contains(ref.id),owner.page == page,owner.kind == ref.kind,!owner.slot else { throw NativePackage.invalid }
        owner.slot = true
        owners[ref.id] = owner
    }

    func validateLock(_ ref:LayerRef,on page:UUID) throws {
        guard let owner = owners[ref.id],owner.active,owner.page == page,owner.kind == ref.kind else { throw NativePackage.invalid }
    }

    static func validateImage(_ image:PageImage,in bounds:PageBox) throws {
        let f = image.frame, r = image.resource
        guard r.pixelWidth > 0,r.pixelHeight > 0,NativePackage.validHash(r.hash),f.isFiniteRectangle,
              image.rotation?.isFinite != false,f.rotatedBounds(image.rotation).fits(bounds),
              abs(f.height-f.width*Double(r.pixelHeight)/Double(r.pixelWidth)) <= 1e-8*max(1,f.height)
        else { throw NoteError.invalid("图片尺寸、比例或页内位置无效") }
    }


    private static func validateInk(_ ink: Stroke) throws {
        let scale = ink.uniformScale ?? 1
        func finite(_ p: Point) -> Bool { p.x.isFinite && p.y.isFinite }
        guard ink.brush.isValid, ink.rotation?.isFinite != false, scale.isFinite, scale > 0, ink.center.allSatisfy(finite),
              ink.placedContours.allSatisfy({ $0.count >= 3 && $0.allSatisfy(finite) }) else { throw NativePackage.invalid }
        var time = 0.0
        for sample in ink.raw {
            guard finite(sample.point), sample.seconds.isFinite, sample.seconds >= time,
                  sample.pressure.map({ (0...1).contains($0) }) ?? true,
                  sample.azimuth?.isFinite != false, sample.altitude?.isFinite != false else { throw NativePackage.invalid }
            time = sample.seconds
        }
    }
}
