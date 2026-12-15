import DocumentCore
import Foundation
import ImageEngine

extension NotebookStore {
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
        try insertVerifiedImage(object, on: page)
    }

    // Only use after checking the immutable bytes or installing a verified import.
    func insertVerifiedImage(_ object: PageImage, on page: UUID) throws {
        try db.run("INSERT INTO page_images(id,page,hash,payload) VALUES(?,?,?,?)",
                   [.text(object.id.uuidString),.text(page.uuidString),.text(object.resource.hash),.blob(try encoder.encode(object))])
    }
}
