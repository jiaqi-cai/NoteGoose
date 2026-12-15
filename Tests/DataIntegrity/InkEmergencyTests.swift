// SPDX-License-Identifier: MPL-2.0
import Combine
import DocumentCore
import Foundation
import InkEngine
@testable import InkSaving
import NativeDocumentIO
@testable import Persistence
import XCTest

private actor EmergencyCapacity {
    private(set) var attempts = 0
    private(set) var purges = 0
    private var available = false
    func reclaim(free: Bool) { purges += 1; available = free }
    func isAvailable() -> Bool { available }
    func write(_ items: [PendingInk], to journal: InkJournal) async throws {
        attempts += 1
        if !available { throw POSIXError(.ENOSPC) }
        try await journal.append(items)
    }
}

@MainActor
final class InkEmergencyTests: XCTestCase {
    private func capture(_ note: Notebook, _ x: Double) throws -> PendingInk {
        let stroke = try HardPen().stroke([Sample(Point(x, 20), 0), Sample(Point(x + 10, 30), 0.1)], brush: Brush())
        return PendingInk(page: note.pages[0], stroke: stroke, document: note.id, stamp: nil)
    }

    private func publisher() -> InkPublicationQueue {
        InkPublicationQueue { _ in .init(pages: [], structureChanged: false, unpublished: false) }
    }

    private func files(_ root: URL, _ suffix: String = "ink") throws -> [URL] {
        try InkRecoveryStore(root: root, folder: "InkEmergency").files().filter { $0.pathExtension == suffix }
    }

    func testPurgeOnSpaceErrorRetriesPrimaryImmediatelyAndOnlyOnce() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Capacity")
        let journal = InkJournal(root: root), space = EmergencyCapacity()
        let queue = InkSaveQueue(journal: journal, files: publisher(),
            append: { try await space.write($0, to: journal) },
            commit: { try await store.commitQueuedInk($0) },
            appendEmergency: { _ in XCTFail("Primary retry should have succeeded") },
            reclaimSpace: { await space.reclaim(free: true) })
        let item = try capture(note, 12)
        queue.enqueue(item)
        await queue.flush()
        let attempts = await space.attempts, purges = await space.purges
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(purges, 1)
        XCTAssertFalse(queue.storageFull)
        XCTAssertEqual(queue.unsaved, 0)
        XCTAssertTrue(try files(root).isEmpty)
        let strokes = try await store.strokes(on: item.page.id)
        XCTAssertEqual(strokes, [item.stroke])
    }

    func testUnavailablePrimaryAndFullFallbackKeepPreviewAndLimitReclamation() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "No writable copy")
        let journal = InkJournal(root: root), space = EmergencyCapacity()
        let queue = InkSaveQueue(journal: journal, files: publisher(),
            append: { try await space.write($0, to: journal) },
            commit: { try await store.commitQueuedInk($0) },
            appendEmergency: { _ in throw POSIXError(.ENOSPC) },
            reclaimSpace: { await space.reclaim(free: false) },
            pause: { _ in try await Task.sleep(for: .seconds(60)) })
        let item = try capture(note, 20)
        queue.enqueue(item)
        for _ in 0..<3 { await queue.flush() }
        let purges = await space.purges
        XCTAssertEqual(purges, 1)
        XCTAssertEqual(queue.queuedInk(on: item.page.id), [item.stroke])
        XCTAssertEqual(queue.health, .degraded(.memoryOnly))
        XCTAssertTrue(queue.storageFull)
        await space.reclaim(free: true)
        await queue.flush()
        XCTAssertEqual(queue.unsaved, 0)
        XCTAssertFalse(queue.storageFull)
        let strokes = try await store.strokes(on: item.page.id)
        XCTAssertEqual(strokes, [item.stroke])
    }

    func testOutOfSpaceFallbackDurableBeforeCommitAndReplayRespectsUndoAndBothLogs() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Interrupted")
        let journal = InkJournal(root: root), space = EmergencyCapacity()
        let queue = InkSaveQueue(journal: journal, files: publisher(),
            append: { try await space.write($0, to: journal) },
            commit: { _ in throw POSIXError(.EBUSY) },
            reclaimSpace: { await space.reclaim(free: false) },
            pause: { _ in try await Task.sleep(for: .seconds(60)) })
        let a = try capture(note, 10), b = try capture(note, 20), c = try capture(note, 30)
        for item in [a, b, c] { queue.enqueue(item) }
        await queue.flush()
        XCTAssertEqual(try files(root).count, 3)
        XCTAssertEqual(queue.unsaved, 3)
        XCTAssertTrue(queue.atRiskDocuments.isEmpty)
        XCTAssertFalse(queue.storageFull)
        let export = await queue.recoveryInk(for: note.id)
        XCTAssertEqual(export.items, [a, b, c])
        XCTAssertFalse(export.isPartial)
        // A crash can leave both a SQLite row and an independent file, or an
        // already-committed receipt whose stroke was subsequently undone.
        _ = try await store.commitQueuedInk([a, b])
        _ = try await store.edit(note, .undo)
        try await journal.append([c])
        let reopened = try NotebookStore(root: root)
        let cold = InkSaveQueue(journal: InkJournal(root: root), files: publisher(),
                                commit: { try await reopened.commitQueuedInk($0) })
        let remaining = await cold.recoveryInk(for: note.id)
        XCTAssertEqual(remaining.items, [c])
        await cold.replay()
        await cold.replay()
        let strokes = try await reopened.strokes(on: a.page.id)
        XCTAssertEqual(strokes, [a.stroke, c.stroke])
        XCTAssertTrue(try files(root).isEmpty)
        XCTAssertEqual(cold.unsaved, 0)
        XCTAssertEqual(cold.quarantinedCount, 0)
        await queue.replay() // release the simulated original process's retry
    }

    func testPersistentIOFailureDoesNotAccumulateStagingOrReorderBatches() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Outage")
        let journal = InkJournal(root: root)
        let prefix = try capture(note, 2)
        try await journal.append([prefix])
        let queue = InkSaveQueue(journal: journal, files: publisher(),
            append: { _ in throw POSIXError(.EIO) },
            commit: { try await store.commitQueuedInk($0) },
            reclaimSpace: { XCTFail("Only ENOSPC should trigger reclamation") })
        var expected = [prefix.stroke]
        for i in 0..<97 {
            let item = try capture(note, 10 + Double(i))
            queue.enqueue(item)
            queue.enqueue(item)
            expected.append(item.stroke)
        }
        await queue.flush()
        XCTAssertEqual(queue.unsaved, 0)
        XCTAssertFalse(queue.storageFull)
        XCTAssertEqual(queue.health, .healthy)
        XCTAssertTrue(try files(root).isEmpty)
        let cold = try NotebookStore(root: root)
        let strokes = try await cold.strokes(on: note.pages[0].id)
        XCTAssertEqual(strokes, expected)
    }

    func testColdEmergencyReplayDoesNotRequireReadableSQLiteJournal() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Broken SQLite journal")
        let a = try capture(note, 10), b = try capture(note, 20)
        try await InkJournal(root: root).appendEmergency([a])
        let db = try Database(root.appendingPathComponent("ink-journal.sqlite"))
        try db.run("CREATE TABLE ink (unexpected INTEGER)")
        let queue = InkSaveQueue(journal: InkJournal(root: root), files: publisher(),
            commit: { try await store.commitQueuedInk($0) },
            pause: { _ in try await Task.sleep(for: .seconds(60)) })
        await queue.replay()
        let saved = try await store.strokes(on: a.page.id)
        XCTAssertEqual(saved, [a.stroke])
        queue.enqueue(b)
        // The commit clears unsaved before the journal acknowledges its file
        // and probes SQLite again. Finish that pass before repairing the schema.
        await queue.flush()
        let later = try await store.strokes(on: a.page.id)
        XCTAssertEqual(later, [a.stroke, b.stroke])
        XCTAssertTrue(try files(root).isEmpty)
        XCTAssertEqual(queue.unsaved, 0)
        XCTAssertFalse(queue.storageFull)
        XCTAssertEqual(queue.health, .degraded(.journaled))
        try db.run("ALTER TABLE ink RENAME TO prior")
        await queue.flush()
        XCTAssertEqual(queue.health, .healthy)
    }

    func testEmergencyDamageRejectionAndTrashAreIndependentOfHealthyCaptures() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let active = try await store.createBlank(title: "Active")
        let trash = try await store.createBlank(title: "Deferred")
        let first = try capture(active, 10), bad = try capture(active, 20)
        let invalid = PendingInk(page: bad.page, stroke: bad.stroke.recording([Sample(Point(0, 0), -1)]),
                                 document: active.id, stamp: nil)
        let deferred = try capture(trash, 30), last = try capture(active, 40)
        try await store.perform(.trash(trash.id))
        try await InkJournal(root: root).appendEmergency([first, invalid, deferred, last])
        let url = try XCTUnwrap(files(root).first { $0.lastPathComponent.contains(first.stroke.id.uuidString) })
        try Data([0x42]).write(to: url, options: .atomic)
        let queue = InkSaveQueue(journal: InkJournal(root: root), files: publisher(),
                                 commit: { try await store.commitQueuedInk($0) })
        await queue.replay()
        let activeStrokes = try await store.strokes(on: last.page.id)
        XCTAssertEqual(activeStrokes, [last.stroke])
        XCTAssertEqual(queue.quarantinedCount, 2)
        XCTAssertEqual(try files(root, "damaged").count, 1)
        XCTAssertEqual(try files(root, "rejected").count, 1)
        XCTAssertEqual(try files(root).count, 1)
        let backup = await queue.recoveryInk(for: active.id)
        XCTAssertEqual(backup.items, [invalid])
        XCTAssertTrue(backup.isPartial)
        try await store.perform(.restore(trash.id))
        await queue.replay()
        await queue.replay()
        let restored = try await store.strokes(on: deferred.page.id)
        XCTAssertEqual(restored, [deferred.stroke])
        XCTAssertTrue(try files(root).isEmpty)
        XCTAssertEqual(queue.quarantinedCount, 2)
    }

    func testEmergencyLinkAndUnrecognizableFileDoNotBlockNextStroke() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Independent records")
        let first = try capture(note, 10), next = try capture(note, 20)
        try await InkJournal(root: root).appendEmergency([first, next])
        let target = try XCTUnwrap(files(root).first { $0.lastPathComponent.contains(first.stroke.id.uuidString) })
        let unknown = target.deletingLastPathComponent().appendingPathComponent("unknown.ink")
        let fm = FileManager.default
        try fm.moveItem(at: target, to: unknown)
        try fm.createSymbolicLink(at: target, withDestinationURL: unknown)
        let queue = InkSaveQueue(journal: InkJournal(root: root), files: publisher(),
                                 commit: { try await store.commitQueuedInk($0) })
        await queue.replay()
        let strokes = try await store.strokes(on: first.page.id)
        XCTAssertEqual(strokes, [next.stroke])
        XCTAssertTrue(fm.fileExists(atPath: unknown.path))
        XCTAssertEqual(try files(root, "damaged").count, 1)
        XCTAssertEqual(queue.quarantinedCount, 2)
        let snapshot = await queue.recoveryInk(for: note.id)
        XCTAssertTrue(snapshot.isPartial)
        XCTAssertTrue(snapshot.items.isEmpty)
    }

    func testOnlyFailedVolatileCapturesPauseAt512AndTheLastInFlightStrokeSurvives() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Volatile captures")
        let journal = InkJournal(root: root), space = EmergencyCapacity()
        let queue = InkSaveQueue(journal: journal, files: publisher(),
            append: { try await space.write($0, to: journal) },
            commit: { try await store.commitQueuedInk($0) },
            appendEmergency: { _ in throw POSIXError(.ENOSPC) },
            pause: { _ in try await Task.sleep(for: .seconds(60)) })
        let items = try (0..<513).map { try capture(note, Double($0 % 128) + 10) }
        for item in items.prefix(511) { queue.enqueue(item) }
        await queue.flush()
        XCTAssertTrue(queue.storageFull)
        XCTAssertFalse(queue.capturePaused)
        queue.enqueue(items[511])
        XCTAssertTrue(queue.capturePaused)
        queue.enqueue(items[512])
        XCTAssertEqual(queue.unsaved, items.count)
        XCTAssertEqual(queue.queuedInk(on: note.pages[0].id), items.map(\.stroke))
        await space.reclaim(free: true)
        await queue.flush()
        XCTAssertFalse(queue.capturePaused)
        XCTAssertFalse(queue.storageFull)
        XCTAssertEqual(queue.unsaved, 0)
        let strokes = try await store.strokes(on: note.pages[0].id)
        XCTAssertEqual(strokes.map(\.id), items.map { $0.stroke.id })
    }

    func testHealthyWriterAndSlowCommitDoNotPauseALargeDurableBacklog() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Durable captures")
        let journal = InkJournal(root: root), gate = EmergencyCapacity()
        let queue = InkSaveQueue(journal: journal, files: publisher(), commit: {
            guard await gate.isAvailable() else { throw POSIXError(.EBUSY) }
            return try await store.commitQueuedInk($0)
        }, pause: { _ in try await Task.sleep(for: .seconds(60)) })
        var pauses = [Bool]()
        let token = queue.$capturePaused.sink { pauses.append($0) }
        defer { token.cancel() }
        for i in 0..<513 { queue.enqueue(try capture(note, Double(i % 128) + 10)) }
        XCTAssertEqual(queue.unsaved, 513)
        for _ in 0..<3 { await queue.flush() }
        XCTAssertEqual(queue.health, .degraded(.journaled))
        XCTAssertEqual(queue.unsaved, 513)
        XCTAssertTrue(queue.atRiskDocuments.isEmpty)
        await gate.reclaim(free: true)
        await queue.flush()
        XCTAssertEqual(pauses, [false])
        XCTAssertEqual(queue.unsaved, 0)
    }

    func testLargeGeometryPausesAfterBothWritersOrIndependentIsolationFail() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root)
        let note = try await store.createBlank(title: "Large stroke")
        let small = try capture(note, 50)
        let contour = Array(repeating: Point(5, 6), count: 8 * 1024 * 1024 / MemoryLayout<Point>.stride)
        let stroke = Stroke(raw: small.stroke.raw, center: small.stroke.center, outline: small.stroke.outline,
                            brush: Brush(), additionalContours: [contour, contour])
        let huge = PendingInk(page: note.pages[0], stroke: stroke, document: note.id, stamp: nil)
        let journal = InkJournal(root: root)
        let blocked = InkSaveQueue(journal: journal, files: publisher(),
            append: { _ in throw POSIXError(.EIO) },
            commit: { try await store.commitQueuedInk($0) },
            appendEmergency: { _ in throw POSIXError(.EIO) },
            pause: { _ in throw CancellationError() })
        blocked.enqueue(huge)
        XCTAssertFalse(blocked.capturePaused, "A large capture alone must not interrupt input")
        await blocked.flush()
        XCTAssertTrue(blocked.capturePaused)
        XCTAssertFalse(blocked.storageFull)
        XCTAssertEqual(blocked.unsaved, 1)

        // Model repeated damage without encoding the large geometry to disk.
        let isolation = InkSaveQueue(journal: journal, files: publisher(), append: { items in
            let db = try Database(root.appendingPathComponent("ink-journal.sqlite"))
            for item in items {
                try db.run("INSERT INTO ink(stroke,payload,digest) VALUES(?,x'00',x'00')",
                           [.text(item.stroke.id.uuidString)])
            }
        }, commit: { try await store.commitQueuedInk($0) },
           isolate: { _ in throw POSIXError(.EIO) }, pause: { _ in throw CancellationError() })
        isolation.enqueue(huge)
        let deadline = ContinuousClock.now + .seconds(5)
        while !isolation.capturePaused, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(isolation.capturePaused)
        XCTAssertFalse(isolation.storageFull)
        XCTAssertEqual(isolation.unsaved, 1)
    }
}
