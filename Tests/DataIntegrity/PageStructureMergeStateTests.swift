// SPDX-License-Identifier: MPL-2.0
import DocumentCore
import InkEngine
import NativeDocumentIO
import NativeDocumentReader
@testable import Persistence
import XCTest

final class PageStructureMergeStateTests: XCTestCase {
    func testMergeStateCandidatesSurviveArchiveColdReopenAndRemainingMerge() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library")
        let store = try NotebookStore(root: library)
        let book = try await store.createBlank(title: "state")
        let key = book.pages[0].id.uuidString
        let base = try await store.mergeState(for: book.id)

        func orderState(_ register: SyncRegister<SyncOrderKey>) -> SyncDocumentState {
            var state = base
            state.pages[key]!.order = register
            return state
        }
        let x = SyncRegister<SyncOrderKey>(
            candidates: [SyncCandidate(dot: SyncDot(replica: "A", seq: 1),
                                       value: SyncOrderKey(fraction: [5], path: ["a"]))],
            context: SyncVersionVector(["A": 1]))
        let y = SyncRegister<SyncOrderKey>(
            candidates: [SyncCandidate(dot: SyncDot(replica: "B", seq: 1),
                                       value: SyncOrderKey(fraction: [5], path: ["m"]))],
            context: SyncVersionVector(["B": 1]))
        let z = SyncRegister<SyncOrderKey>(
            candidates: [SyncCandidate(dot: SyncDot(replica: "A", seq: 2),
                                       value: SyncOrderKey(fraction: [5], path: ["z"]))],
            context: SyncVersionVector(["A": 2]))
        let xState = orderState(x), yState = orderState(y), zState = orderState(z)
        let xy = xState.merged(with: yState)
        try await store.saveMergeState(xy, for: book.id)

        let folder = root.appendingPathComponent("Files", isDirectory: true)
        let file = try await store.createWorkingFile(book.id, in: folder)
        let package = try NotebookFilePackage.read(file)
        let archiveData = try XCTUnwrap(try NotebookFilePackage.readPageStructure(package.manifest, in: file))
        let archive = try PropertyListDecoder().decode(PageStructureArchive.self, from: archiveData)
        let packageOrder = try XCTUnwrap(archive.state?.pages[key]?.order)
        XCTAssertEqual(packageOrder.candidates.count, 2)
        XCTAssertEqual(packageOrder.context.values, ["A": 1, "B": 1])

        let cold = try NotebookStore(root: library)
        let reloaded = try await cold.mergeState(for: book.id)
        XCTAssertEqual(reloaded.pages[key]!.order, packageOrder)
        let expected = xy.merged(with: zState)
        let actual = reloaded.merged(with: zState)
        XCTAssertEqual(actual.pages[key]!.order.candidates, expected.pages[key]!.order.candidates)
        XCTAssertEqual(actual.pages[key]!.order.context.values, ["A": 2, "B": 1])
        XCTAssertFalse(actual.pages[key]!.order.candidates.contains { $0.value.path == ["a"] },
                       "the superseded X candidate must not return after cold reopen")
        XCTAssertEqual(Set(actual.pages[key]!.order.candidates.map(\.value.path)), [["m"], ["z"]])
    }

    func testSyncOrderKeyDeepPrefixInsertion() {
        let left = SyncOrderKey(fraction: [5], path: ["A"])
        let right = SyncOrderKey(fraction: [5], path: ["A", "", "10"])
        let middle = SyncOrderKey.between(left, right, id: "20")
        XCTAssertTrue(left < middle && middle < right)
        let second = SyncOrderKey.between(left, middle, id: "30")
        XCTAssertTrue(left < second && second < middle)
    }

    func testLocalOrderEditOnlyReassignsInsertedOrMovedPage() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root.appendingPathComponent("library"))
        let book = try await store.createBlank(title: "order")
        let a = book.pages[0].id
        let initial = try await store.mergeState(for: book.id)
        let keyA = try XCTUnwrap(initial.pages[a.uuidString]?.order.display)

        let withX = try await store.edit(book, .insert(relativeTo: a, side: .before, template: .blank)).notebook
        let x = withX.pages[0].id
        let stateX = try await store.mergeState(for: book.id)
        XCTAssertEqual(stateX.pages[a.uuidString]?.order.display, keyA,
                       "inserting before A must not reassign A's order version")
        XCTAssertEqual(stateX.pages[a.uuidString]?.order.candidates.count, 1)
        let keyX = try XCTUnwrap(stateX.pages[x.uuidString]?.order.display)
        XCTAssertLessThan(keyX, keyA)

        let withB = try await store.edit(withX, .insert(relativeTo: a, side: .after, template: .blank)).notebook
        let b = withB.pages[2].id
        let stateB = try await store.mergeState(for: book.id)
        XCTAssertEqual(stateB.pages[a.uuidString]?.order.display, keyA)
        XCTAssertEqual(stateB.pages[x.uuidString]?.order.display, keyX)
        let keyB = try XCTUnwrap(stateB.pages[b.uuidString]?.order.display)
        XCTAssertGreaterThan(keyB, keyA)

        let moved = try await store.edit(withB, .movePages([b], to: 0)).notebook
        XCTAssertEqual(moved.pages.map(\.id), [b, x, a])
        let stateMoved = try await store.mergeState(for: book.id)
        XCTAssertEqual(stateMoved.pages[a.uuidString]?.order.display, keyA,
                       "moving B must not reassign A")
        XCTAssertEqual(stateMoved.pages[x.uuidString]?.order.display, keyX,
                       "moving B must not reassign X")
        let movedKeyB = try XCTUnwrap(stateMoved.pages[b.uuidString]?.order.display)
        XCTAssertNotEqual(movedKeyB, keyB)
        XCTAssertLessThan(movedKeyB, keyX)

        try await store.append(try NativePenModel().stroke([Sample(Point(20, 20), 0), Sample(Point(30, 30), 0.1)], brush: Brush()),
                               to: a)
        let afterStroke = try await store.mergeState(for: book.id)
        XCTAssertEqual(afterStroke.pages[a.uuidString]?.order.display, keyA,
                       "writing a stroke must not advance page order")
        XCTAssertEqual(afterStroke.pages[a.uuidString]?.geometry.candidates.count, 1,
                       "writing a stroke must not add a geometry candidate")
    }

    func testMoveCommandTargetDisambiguatesTwoPageReorder() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotebookStore(root: root.appendingPathComponent("library"))
        let aDoc = try await store.createBlank(title: "two")
        let a = aDoc.pages[0].id
        let bDoc = try await store.edit(aDoc, .insert(relativeTo: a, side: .after, template: .blank)).notebook
        let b = bDoc.pages[1].id
        let before = try await store.mergeState(for: aDoc.id)
        let aKey = try XCTUnwrap(before.pages[a.uuidString]?.order.display)
        let bKey = try XCTUnwrap(before.pages[b.uuidString]?.order.display)
        _ = try await store.edit(bDoc, .movePages([b], to: 0))
        let after = try await store.mergeState(for: aDoc.id)
        XCTAssertEqual(after.pages[a.uuidString]?.order.display, aKey,
                       "the command carried B, so A must keep its order version")
        XCTAssertNotEqual(after.pages[b.uuidString]?.order.display, bKey)
        XCTAssertLessThan(try XCTUnwrap(after.pages[b.uuidString]?.order.display), aKey)
    }
}
