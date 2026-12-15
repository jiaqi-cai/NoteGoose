import PDFEngine
import CoreGraphics
import DocumentCore
import Foundation

public struct TileKey: Hashable, Sendable {
    public static let side = 512
    // Use the same pixel tolerance for the grid and the rasterized edge tile.
    // Dividing by a rounded tile size can create a phantom row at exact multiples.
    static func pixelExtent(_ length: Double, density: Double) -> Int {
        Int(ceil(length * density - 1e-9))
    }

    public static func tileCount(length: Double, density: Double) -> Int {
        let pixels = pixelExtent(length, density: density)
        return (pixels + side - 1) / side
    }
    public let sourceHash: String
    public let page: Int
    public let originalMapping: PageMapping?
    public let mapping: PageMapping
    public let column, row: Int
    public let density: Double
    /// Match device pixels at the current zoom to avoid resampling static tiles.
    public static func deviceDensity(zoom: Double, screenScale: Double) -> Double {
        min(32, max(0.01, zoom * screenScale))
    }
    public var rect: CGRect {
        let side = Double(Self.side) / density
        return CGRect(x: Double(column)*side, y: Double(row)*side, width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: mapping.width, height: mapping.height))
    }
    public init(sourceHash: String, page: Int, mapping: PageMapping, column: Int, row: Int, density: Double, originalMapping: PageMapping? = nil) throws {
        guard (0.01...256).contains(density), column >= 0, row >= 0, page >= 0 else {
            throw NoteError.invalid("分块范围无效")
        }
        self.originalMapping = originalMapping
        self.sourceHash = sourceHash; self.page = page; self.mapping = mapping
        self.column = column; self.row = row; self.density = density
        guard !rect.isNull, !rect.isEmpty, pixelWidth > 0, pixelHeight > 0 else {
            throw NoteError.invalid("分块位于页面以外")
        }
    }
}

public protocol PDFRenderBackend: Sendable {
    func tile(_ key: TileKey, at url: URL) async throws -> CGImage
}

/// A worker owns its document and PDFKit appearances; workers never share these objects.
private final class TileRasterizer {
    private var source:(URL,CGPDFDocument)?
    private var appearances = SourceAnnotationAppearances()

    func document(at url:URL) throws -> CGPDFDocument {
        if let source, source.0 == url { return source.1 }
        let document = try PDFSource.open(url)
        source = (url,document)
        return document
    }

    func draw(_ key:TileKey,at url:URL) throws -> CGContext {
        try Task.checkCancellation()
        guard let page = try document(at:url).page(at:key.page+1),
              try PDFSource.mapping(page) == (key.originalMapping ?? key.mapping) else {
            throw NoteError.invalid("PDF 页版本与渲染请求不一致")
        }
        let w = key.pixelWidth, h = key.pixelHeight
        guard let ctx = CGContext(data:nil,width:w+2,height:h+2,bitsPerComponent:8,bytesPerRow:(w+2)*4,
                                  space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw NoteError.invalid("无法分配 PDF 分块内存")
        }
        ctx.setFillColor(gray:1,alpha:1)
        ctx.fill(CGRect(x:0,y:0,width:w+2,height:h+2))
        ctx.translateBy(x:1,y:CGFloat(h+1))
        ctx.scaleBy(x:key.density,y:-key.density)
        ctx.translateBy(x:-key.rect.minX,y:-key.rect.minY)
        try appearances.draw(page,at:url,mapping:key.mapping,in:ctx)
        return ctx
    }
}

private actor TileWorker {
    private let rasterizer = TileRasterizer()
    func draw(_ key:TileKey,at url:URL) throws -> CGContext { try rasterizer.draw(key,at:url) }
}

/// Serializes exact-key caches; expensive vector pages can use independent drawing workers.
public actor TileRenderer: PDFRenderBackend {
    private struct Entry { let image: CGImage; var used: UInt64; let cost: Int }
    private var entries = [TileKey: Entry]()
    private var tick: UInt64 = 0
    private var bytes = 0
    private let parallelThreshold: TimeInterval
    private let budget: Int
    private var primary = TileRasterizer()
    private var workers = (0..<3).map { _ in TileWorker() }
    private var nextWorker = 0
    private var generation:UInt64 = 0
    public static let application = TileRenderer(diskDirectory: URL.cachesDirectory.appendingPathComponent("PDFTiles-v1"))
    private let disk: DiskTiles?
    public init(budget: Int = 128 * 1024 * 1024, diskDirectory: URL? = nil, diskBudget: Int = 256 * 1024 * 1024, parallelThreshold:TimeInterval = 1.0/60) {
        self.parallelThreshold = parallelThreshold
        self.budget = max(0, budget)
        disk = diskDirectory.map { DiskTiles($0, limit: diskBudget) }
    }
    private struct SourcePage: Hashable {
        let url: URL
        let hash: String
        let index: Int
    }
    private var costly = Set<SourcePage>()

    /// Throttle disk writes even if the cache was empty when storage ran out.
    public func reclaimSpaceForInk() {
        disk?.reclaimForInk()
    }

    public func purge() {
        generation &+= 1
        entries.removeAll(); costly.removeAll(); bytes = 0
        primary = TileRasterizer(); workers = (0..<3).map { _ in TileWorker() }
        disk?.forgetFileIdentities()
    }

    public func tile(_ key:TileKey,at url:URL) async throws -> CGImage {
        try Task.checkCancellation()
        tick &+= 1
        if var entry = entries[key] { entry.used = tick; entries[key] = entry; return entry.image }
        let document = try primary.document(at:url)
        let w = key.pixelWidth, h = key.pixelHeight
        var name:String?
        do {
            if !document.isEncrypted { name = try disk?.name(for:key,at:url) }
            if let name, let image = try disk?.read(name,width:w,height:h) {
                keep(image,key:key,cost:(w+2)*(h+2)*4)
                return image
            }
        } catch { /* Cache misses and unreadable entries fall back to the PDF. */ }
        let id = SourcePage(url:url,hash:key.sourceHash,index:key.page)
        let ctx:CGContext
        if costly.contains(id) {
            let worker = workers[nextWorker]
            nextWorker = (nextWorker+1)%workers.count
            let version = generation
            ctx = try await worker.draw(key,at:url)
            guard generation == version else { throw CancellationError() }
        } else {
            let start = ProcessInfo.processInfo.systemUptime
            ctx = try primary.draw(key,at:url)
            // Only promote expensive pages with form XObjects. Large scan-only pages
            // retain one decoder to avoid multiplying their decoded image footprint.
            if ProcessInfo.processInfo.systemUptime-start >= parallelThreshold,
               let page = document.page(at:key.page+1), Self.hasDrawingForms(page) {
                if costly.count >= 256 { costly.removeAll(keepingCapacity:true) }
                costly.insert(id)
            }
        }
        try Task.checkCancellation()
        if let other = entries[key] { return other.image }
        guard let image = ctx.makeImage()?.cropping(to:CGRect(x:1,y:1,width:w,height:h)) else {
            throw NoteError.invalid("无法生成 PDF 分块")
        }
        if let name {
            try? disk?.write(name,context:ctx)
        }
        keep(image,key:key,cost:ctx.height*ctx.bytesPerRow)
        return image
    }

    private static func hasDrawingForms(_ page:CGPDFPage) -> Bool {
        var node = page.dictionary, resources:CGPDFDictionaryRef?, objects:CGPDFDictionaryRef?
        for _ in 0..<32 {
            guard let dictionary = node else { return false }
            if CGPDFDictionaryGetDictionary(dictionary,"Resources",&resources) { break }
            var parent:CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(dictionary,"Parent",&parent) else { return false }
            node = parent
        }
        guard let resources, CGPDFDictionaryGetDictionary(resources,"XObject",&objects), let objects else { return false }
        var found = false
        CGPDFDictionaryApplyBlock(objects, { _,value,_ in
            var stream:CGPDFStreamRef?, subtype:UnsafePointer<CChar>?
            if CGPDFObjectGetValue(value,.stream,&stream),let stream,let dict = CGPDFStreamGetDictionary(stream),
               CGPDFDictionaryGetName(dict,"Subtype",&subtype),let subtype,String(cString:subtype) == "Form" {
                found = true; return false
            }
            return true
        }, nil)
        return found
    }
    private func keep(_ image: CGImage, key: TileKey, cost: Int) {
        if cost <= budget {
            while bytes + cost > budget, let oldest = entries.min(by: { $0.value.used < $1.value.used }) {
                bytes -= oldest.value.cost; entries.removeValue(forKey: oldest.key)
            }
            entries[key] = Entry(image: image, used: tick, cost: cost); bytes += cost
        }
    }
}
