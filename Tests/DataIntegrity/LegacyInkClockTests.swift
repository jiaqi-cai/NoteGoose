// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import DocumentCore
import Foundation
import InkEngine
import NativeDocumentIO
import NativeDocumentReader
@testable import Persistence
import XCTest

final class LegacyInkClockTests: XCTestCase {
    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func fixture(_ tag: String, in root: URL) throws -> URL {
        let compressed = try XCTUnwrap(Data(base64Encoded: Self.samples, options: .ignoreUnknownCharacters))
        let data = try (compressed as NSData).decompressed(using: .zlib) as Data
        let archive = try PropertyListDecoder().decode([String: [Data]].self, from: data)
        let parts = try XCTUnwrap(archive[tag])
        let file = root.appendingPathComponent("com~apple~CloudDocs/\(tag).notegoose")
        let objects = file.appendingPathComponent("Objects")
        try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true)
        try XCTUnwrap(parts.first).write(to: file.appendingPathComponent("Manifest.ng"))
        for object in parts.dropFirst() { try object.write(to: objects.appendingPathComponent(digest(object))) }
        return file
    }

    func testPublishedWritersAndExplicitZeroControlsOpenUpgradeAndReopen() async throws {
        let tags = ["v0.1", "v0.2b", "v0.3", "v0.3.1", "v0.4", "v0.4.1", "v0.4.2", "v0.5", "v0.5.1",
                    "e7b8407", "v0.2bzero", "v0.3zero", "v0.3.1zero"]
        for external in [false, true] {
            for tag in tags {
                do { try await upgrade(tag, external: external) }
                catch { XCTFail("\(tag), external=\(external): \(error)") }
            }
        }
    }

    func testPerPageClockReferencesRequireVersion14EvenWithValidChecksums() throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try fixture("v0.3", in: root)
        let original = try NotebookFilePackage.read(file)
        XCTAssertEqual(original.manifest.version, 14)
        let clocks = try XCTUnwrap(original.manifest.pageInkClocks)
        XCTAssertFalse(clocks.isEmpty)
        try NotebookFilePackage.verifyPublication(original, in: file)
        var manifest = original.manifest
        for version in [1, 12, 13] {
            manifest.version = version
            for references in [clocks, [:]] {
                manifest.pageInkClocks = references
                let bytes = try PropertyListEncoder().encode(manifest)
                let record = Data(SHA256.hash(data: bytes)) + bytes
                try record.write(to: file.appendingPathComponent("Manifest.ng"))
                XCTAssertThrowsError(try NotebookFilePackage.read(file), "v\(version)")
            }
        }
    }

    private func upgrade(_ tag: String, external: Bool) async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try fixture(tag, in: root)
        let initial = try NotebookFilePackage.read(file)
        let first = try NotebookStore(root: root.appendingPathComponent("First"))
        let book = try await first.openWorkingFile(file, external: external) { _ in [] }
        XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), initial.digest, tag)
        let before = try await first.snapshot(book.id)
        XCTAssertEqual(before.pages.count, 1, tag)
        let oldPage = try XCTUnwrap(before.pages.first)
        XCTAssertEqual(oldPage.strokes.count, 1, tag)
        if initial.manifest.version < 15, tag != "v0.1" {
            let link = try await first.link(book.id)
            let clocks = try await first.decodeClock(link?.inkClock, note: book)
            let id = try XCTUnwrap(oldPage.strokes.first?.id)
            XCTAssertEqual(clocks.strokes[oldPage.page.id]?[id]?.time, 0, tag)
        }
        let merged = try await first.edit(book, .insert(relativeTo: oldPage.page.id, side: .after, template: .grid)).notebook
        let extra = try HardPen().stroke([Sample(Point(65, 20), 0), Sample(Point(85, 30), 0.1)], brush: Brush())
        try await first.append(extra, to: merged.pages[1].id)
        try await first.saveWorkingFile(book.id)
        let newest = try NotebookFilePackage.read(file)
        try NotebookFilePackage.verifyObjects(newest, in: file)
        XCTAssertEqual(newest.manifest.version, 16, tag)
        let archives = try NotebookFilePackage.readClocks(newest.manifest, in: file) ?? [:]
        for data in archives.values {
            _ = try PropertyListDecoder().decode(PageClocks.self, from: data)
        }
        let fresh = try NotebookStore(root: root.appendingPathComponent("Fresh"))
        let reopened = try await fresh.openWorkingFile(file, external: external) { _ in [] }
        let after = try await fresh.snapshot(reopened.id)
        XCTAssertEqual(reopened, merged, tag)
        XCTAssertEqual(after.pages.count, 2, tag)
        XCTAssertEqual(after.pages.first, oldPage, tag)
        XCTAssertEqual(after.pages.last?.strokes, [extra], tag)
    }

    func testErasingOldInkPreservesTombstoneAcrossReopenAndStaleDelivery() async throws {
        for tag in ["v0.2b", "v0.3", "v0.3.1"] {
            let root = try NativePackage.directory()
            defer { try? FileManager.default.removeItem(at: root) }
            let file = try fixture(tag, in: root)
            let stale = root.appendingPathComponent("stale.notegoose")
            try FileManager.default.copyItem(at: file, to: stale)
            let store = try NotebookStore(root: root.appendingPathComponent("First"))
            let doc = try await store.openWorkingFile(file, external: true) { _ in [] }
            let page = doc.pages[0].id
            let strokes = try await store.strokes(on: page)
            let id = try XCTUnwrap(strokes.first?.id)
            let link = try await store.link(doc.id)
            let before = try await store.decodeClock(link?.inkClock, note: doc)
            let original = try XCTUnwrap(before.strokes[page]?[id])
            _ = try await store.edit(doc, .eraseStrokes(page: page, ids: [id]))
            try await store.saveWorkingFile(doc.id)
            let fresh = try NotebookStore(root: root.appendingPathComponent("Fresh"))
            let reopened = try await fresh.openWorkingFile(file, external: true) { _ in [] }
            let binding = try await fresh.link(reopened.id)
            let clocks = try await fresh.decodeClock(binding?.inkClock, note: reopened)
            let tombstone = try XCTUnwrap(clocks.strokes[page]?[id])
            XCTAssertTrue(tombstone.hash.isEmpty, tag)
            XCTAssertEqual(tombstone.parent, original.hash, tag)
            XCTAssertEqual(tombstone.visibility, original.visibility + 1, tag)
            XCTAssertEqual(tombstone.generation, original.generation + 1, tag)
            XCTAssertGreaterThan(tombstone.time, original.time, tag)
            _ = try await fresh.mergeCloudVersion(stale, into: reopened.id)
            let final = try await fresh.strokes(on: page)
            XCTAssertTrue(final.isEmpty, tag)
        }
    }

    // Recompute both hashes so malformed registers reach the semantic decoder.
    private func mutate(_ file: URL, version: Int? = nil, _ change: (inout [String: Any]) -> Void) throws {
        var manifest = try NotebookFilePackage.read(file).manifest
        let key = manifest.document.pages[0].id.uuidString
        func replaceStamp(_ raw: Any?) throws -> [Any] {
            var register = try XCTUnwrap(raw as? [Any])
            var stamp = try XCTUnwrap(register[1] as? [String: Any])
            change(&stamp)
            register[1] = stamp
            return register
        }
        func replace(_ data: Data, inline: Bool) throws -> Data {
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            let updated: Any
            if inline {
                var outer = try XCTUnwrap(plist as? [Any])
                outer[1] = try replaceStamp(outer[1])
                updated = outer
            } else if var wrapper = plist as? [String: Any] {
                wrapper["strokes"] = try replaceStamp(wrapper["strokes"])
                updated = wrapper
            } else {
                updated = try replaceStamp(plist)
            }
            return try PropertyListSerialization.data(fromPropertyList: updated, format: .binary, options: 0)
        }
        if let inline = manifest.inkClock {
            manifest.inkClock = try replace(inline, inline: true)
        } else {
            let original = try XCTUnwrap(NotebookFilePackage.readClocks(manifest, in: file)?[key])
            let new = try replace(original, inline: false)
            let hash = digest(new)
            try new.write(to: file.appendingPathComponent("Objects/\(hash)"))
            manifest.pageInkClocks?[key] = .init(sha256: hash, size: new.count)
        }
        if let version { manifest.version = version }
        let body = try PropertyListEncoder().encode(manifest)
        try (Data(SHA256.hash(data: body)) + body).write(to: file.appendingPathComponent("Manifest.ng"))
        try NotebookFilePackage.verifyObjects(NotebookFilePackage.read(file), in: file)
    }

    func testMalformedClockFailsBeforeImportEvenOnRetry() async throws {
        for external in [false, true] {
            for tag in ["v0.2b", "v0.3", "v0.4", "e7b8407"] {
                try await reject(tag, external: external) { try mutate($0) { $0["time"] = "0" } }
                try await reject(tag, external: external) { try mutate($0) { $0["time"] = -1 } }
                try await reject(tag, external: external) { try mutate($0) { $0["visibility"] = nil } }
                if tag == "v0.4" || tag == "e7b8407" {
                    try await reject(tag, external: external) { try mutate($0) { $0["time"] = nil } }
                } else {
                    // Old register layout alone is insufficient in a modern manifest.
                    try await reject(tag, external: external) { try mutate($0, version: 15) { $0["time"] = nil } }
                }
            }
            try await reject("v0.3.1", external: external) { file in
                let refs = try NotebookFilePackage.read(file).manifest.pageInkClocks
                let ref = try XCTUnwrap(refs?.values.first)
                try Data(repeating: 0, count: ref.size).write(to: file.appendingPathComponent("Objects/\(ref.sha256)"))
            }
        }
    }

    private func reject(_ tag: String, external: Bool, damage: (URL) throws -> Void) async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try fixture(tag, in: root)
        try damage(file)
        let source = try NotebookFilePackage.read(file)
        for _ in 0..<2 {
            let store = try NotebookStore(root: root.appendingPathComponent("Library"))
            do {
                _ = try await store.openWorkingFile(file, external: external) { _ in [] }
                XCTFail("Accepted malformed clock in \(tag)")
            } catch {}
            let entries = try await store.notebooks()
            let binding = try await store.link(source.manifest.document.id)
            XCTAssertTrue(entries.isEmpty, tag)
            XCTAssertNil(binding, tag)
            XCTAssertEqual(try NotebookFilePackage.verifiedDigest(file), source.digest, tag)
        }
    }
}

// Synthetic working packages from the published writers (v0.2b = v0.2,
// e7b8407 = v0.5.2). Each saved one blank page with a two-sample HardPen
// stroke, (20,20) to (40,30). The three "zero" controls add time=0 and
// recompute the hashes. Preserve the original bytes independently of today's
// writer. Raw DEFLATE of a binary plist by tag, each containing Manifest.ng
// followed by the content-addressed objects in lexical order.
private extension LegacyInkClockTests {
    static let samples = """
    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
    """
}
