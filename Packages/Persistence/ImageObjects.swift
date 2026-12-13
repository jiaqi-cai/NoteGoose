import DocumentCore
import Foundation
import ImageEngine

extension NotebookStore {
    public func importImage(_ file: URL,folder: UUID? = nil,delivery:Delivery? = nil) throws -> Notebook {
        try Task.checkCancellation()
        let source = try ImageSource.fromProvider(file)
        try Task.checkCancellation()
        let width = Double(source.resource.pixelWidth), height = Double(source.resource.pixelHeight)
        let scale = min(1,842/max(width,height))
        let frame = PageBox(width:width*scale,height:height*scale)
        let page = NotePage(mapping:try PageMapping(crop:frame),sourceIndex:nil)
        let object = PageImage(resource:source.resource,frame:frame)
        let note = Notebook(title:delivery?.title ?? file.deletingPathExtension().lastPathComponent,sourceHash:nil,pages:[page])
        return try db.transaction {
            if let prior = try delivered(delivery) { return prior }
            if let delivery,delivery.hash != source.resource.hash { throw NoteError.invalid("分享图片原件校验失败") }
            try insert(note,folder:folder)
            let target = imageURL(source.resource.hash)
            let existing = FileManager.default.fileExists(atPath:target.path)
            do {
                try retainImage(source)
                try Task.checkCancellation()
                try insertImage(object,on:page.id)
                try setLayerSlots([LayerRef(.image,object.id)],on:page.id)
                try recordDelivery(delivery,for:note)
                try Task.checkCancellation()
            } catch {
                if !existing && FileManager.default.fileExists(atPath:target.path) { try FileManager.default.removeItem(at:target) }
                throw error
            }
            return note
        }
    }
    public nonisolated func imageURL(_ hash: String) -> URL { root.appendingPathComponent("images").appendingPathComponent(hash) }
    public nonisolated func imageURLs(_ objects: [PageImage]) -> [String:URL] {
        var urls = [String:URL]()
        for object in objects { urls[object.resource.hash] = imageURL(object.resource.hash) }
        return urls
    }
    public func images(on page: UUID) throws -> [PageImage] {
        try db.query("SELECT payload FROM page_images WHERE page=? ORDER BY rowid",[.text(page.uuidString)]) {
            try decoder.decode(PageImage.self,from:Database.data($0))
        }
    }
    func imageObject(_ id: UUID,on page: UUID) throws -> PageImage? {
        try db.query("SELECT payload FROM page_images WHERE id=? AND page=?",[.text(id.uuidString),.text(page.uuidString)]) {
            try decoder.decode(PageImage.self,from:Database.data($0))
        }.first
    }
    func validateImage(_ image:PageImage,on mapping:PageMapping) throws {
        try DocumentValidation.validateImage(image,in:PageBox(width:mapping.width,height:mapping.height))
    }
    func retainImage(_ source: ImageSource) throws {
        let r = source.resource, url = imageURL(r.hash)
        _ = try source.decoded(longestSide:160)
        if FileManager.default.fileExists(atPath:url.path) {
            guard try Self.hash(url)==r.hash else { throw NoteError.invalid("库中图片哈希不符") }
        } else { try source.data.write(to:url,options:.atomic) }
        try db.run("INSERT OR IGNORE INTO image_resources(hash,width,height) VALUES(?,?,?)",
                   [.text(r.hash),.int(Int64(r.pixelWidth)),.int(Int64(r.pixelHeight))])
    }
    func insertImage(_ object: PageImage,on page: UUID) throws {
        // Includes restored pages, independent copies and redo after the import was undone.
        guard try Self.hash(imageURL(object.resource.hash))==object.resource.hash else {
            throw NoteError.invalid("恢复图片需要哈希相同的原件")
        }
        try db.run("INSERT INTO page_images(id,page,hash,payload) VALUES(?,?,?,?)",
                   [.text(object.id.uuidString),.text(page.uuidString),.text(object.resource.hash),.blob(try encoder.encode(object))])
    }
}
