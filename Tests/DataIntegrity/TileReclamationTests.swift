// SPDX-License-Identifier: MPL-2.0
import CoreGraphics
import CryptoKit
import DocumentCore
import Foundation
import PDFEngine
import PDFTiles
import XCTest

final class TileReclamationTests: XCTestCase {
    func testRebuildAndPurge() async throws {
        let fm = FileManager.default
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString,isDirectory:true)
        defer { try? fm.removeItem(at:root) }
        let folder = root.appendingPathComponent("SyntheticTiles",isDirectory:true)
        try fm.createDirectory(at:folder, withIntermediateDirectories:true)
        let source = root.appendingPathComponent("synthetic.pdf")
        var box = CGRect(x:0,y:0,width:1024,height:1024)
        let ctx = try XCTUnwrap(CGContext(source as CFURL,mediaBox:&box,nil))
        ctx.beginPDFPage(nil)
        for i in 0..<4000 {
            let r = CGFloat((i * 73) % 251) / 250.0
            ctx.setFillColor(red:r,green:1-r,blue:r/2,alpha:1)
            let x = Double((i * 71) % 1021), y = Double((i * 263) % 1019)
            ctx.fill(CGRect(x:x,y:y,width:10,height:10))
        }
        ctx.endPDFPage()
        ctx.closePDF()
        let page = try XCTUnwrap(PDFSource.pages(source).first)
        let digest = SHA256.hash(data:try Data(contentsOf:source))
        let key = digest.map { String(format:"%02x",$0) }.joined()
        let renderer = TileRenderer(budget:0,diskDirectory:folder)
        func render(_ renderer: TileRenderer) async throws {
            for row in 0...1 {
                for column in 0...1 {
                    let tile = try TileKey(sourceHash:key,page:0,mapping:page.mapping,column:column,row:row,density:1)
                    _ = try await renderer.tile(tile,at:source)
                }
            }
        }
        func files() throws -> [URL:Data] {
            var result = [URL:Data]()
            for file in try fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil) where file.pathExtension == "tile" {
                result[file] = try Data(contentsOf:file)
            }
            return result
        }
        try await render(renderer)
        let before = try files()
        XCTAssertEqual(before.count,4)
        await renderer.purge()
        let afterPurge = try files()
        XCTAssertEqual(before, afterPurge)
        await renderer.reclaimSpaceForInk()
        XCTAssertTrue(try files().isEmpty)
        try await render(renderer)
        XCTAssertTrue(try files().isEmpty, "Disk writes must stay paused even when rendering continues")
        let reopened = TileRenderer(budget: 0, diskDirectory: folder)
        try await render(reopened)
        XCTAssertEqual(before, try files())
        XCTAssertEqual(SHA256.hash(data:try Data(contentsOf: source)), digest)
    }

    func testColdRendererLeavesUnrelatedFilesAndLinksAlone() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let victim = root.appendingPathComponent("user.tile")
        let link = root.appendingPathComponent(String(repeating: "b", count: 64) + ".tile")
        let folder = root.appendingPathComponent(String(repeating: "c", count: 64) + ".tile")
        let owned = root.appendingPathComponent(String(repeating: "a", count: 64) + ".tile")
        try Data([1]).write(to: victim)
        try Data([2]).write(to: owned)
        try fm.createSymbolicLink(at: link, withDestinationURL: victim)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        await TileRenderer(diskDirectory: root).reclaimSpaceForInk()
        XCTAssertFalse(fm.fileExists(atPath: owned.path))
        XCTAssertEqual(try Data(contentsOf: victim), Data([1]))
        XCTAssertEqual(try Data(contentsOf: link), Data([1]))
        XCTAssertTrue(fm.fileExists(atPath: folder.path))
    }
}
