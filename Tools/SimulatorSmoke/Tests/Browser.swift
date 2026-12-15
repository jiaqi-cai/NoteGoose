import XCTest

/// Run only on a disposable simulator with the Release app already installed.
/// Leaves one new note in that simulator for inspection. No sharing or deletion.
@MainActor final class Browser: XCTestCase {
    func testFingerInkPersistsAcrossColdReopen() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "io.github.jiaqi-cai.NoteGoose")
        app.launchArguments = ["-AppleLanguages", "(en)", "-ink.fingerWriting.v1", "YES"]
        app.launch()
        let timeout: TimeInterval = 45
        let create = app.buttons["New Note"].firstMatch
        let back = app.buttons["primary-library-back"].firstMatch
        let title = app.buttons["workspace-title"].firstMatch
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            back.exists || create.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed)
        if back.exists { back.tap() }
        XCTAssertTrue(create.waitForExistence(timeout: timeout))
        create.tap()
        let page = app.buttons.matching(NSPredicate(format: "identifier == 'primary-page-position' AND value == '1 / 1'")).firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: timeout))
        func expectSaved(_ count: Int) {
            let status = NSPredicate(format: "identifier == 'workspace-title' AND value == %@", "Strokes saved: \(count)")
            XCTAssertTrue(app.buttons.matching(status).firstMatch.waitForExistence(timeout: timeout),
                          "Expected \(count) saved strokes, got \(String(describing: title.value))")
        }
        expectSaved(0)
        let name = title.label
        let pen = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'pen-slot-'")).firstMatch
        XCTAssertTrue(pen.waitForExistence(timeout: timeout))
        if !pen.isSelected { pen.tap() }
        let canvas = app.descendants(matching: .any).matching(identifier: "canvas-page-1").firstMatch
        let writable = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            canvas.exists && canvas.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [writable], timeout: timeout), .completed)
        // The full page can extend beyond the viewport on a landscape iPad.
        let visible = canvas.frame.intersection(app.frame)
        XCTAssertGreaterThan(min(visible.width, visible.height), 100)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: visible.minX - app.frame.minX + visible.width * x,
                                       dy: visible.minY - app.frame.minY + visible.height * y))
        }
        point(0.35, 0.42).press(forDuration: 0.08, thenDragTo: point(0.65, 0.57))
        expectSaved(1)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.state == .runningBackgroundSuspended)
        app.terminate()
        app.launch()
        XCTAssertTrue(page.waitForExistence(timeout: timeout))
        expectSaved(1)
        XCTAssertEqual(title.label, name)
        // Undo and redo distinguish an editable stroke from a cached preview.
        app.buttons["Undo"].tap()
        expectSaved(0)
        app.buttons["Redo"].tap()
        expectSaved(1)
        print("NG-FINGER one editable stroke survived cold reopen, undo and redo")
        #else
        throw XCTSkip("Use a disposable iPad simulator")
        #endif
    }

    func testNewDocumentAndColdReopen() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier:"io.github.jiaqi-cai.NoteGoose")
        app.launchArguments = ["-AppleLanguages","(en)"]
        app.launch()
        let position = app.buttons["primary-page-position"]
        let create = app.buttons["New Note"].firstMatch
        let back = app.buttons["primary-library-back"]
        let timeout:TimeInterval = 45
        func expectPages(_ text:String) {
            let match = NSPredicate(format:"value == %@",text)
            let query = app.buttons.matching(identifier:"primary-page-position").matching(match)
            XCTAssertTrue(query.firstMatch.waitForExistence(timeout:timeout),text)
            print("NG-PAGES",text,app.buttons["workspace-title"].label)
        }
        // An existing synthetic note may be restored by the scene first.
        let state = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in
            back.exists || create.exists
        },object:nil)
        XCTAssertEqual(XCTWaiter.wait(for:[state],timeout:timeout),.completed)
        if back.exists { back.tap() }
        XCTAssertTrue(create.waitForExistence(timeout:timeout))
        create.tap()
        expectPages("1 / 1")
        let title = app.buttons["workspace-title"].label
        let add = app.buttons["add-page"]
        XCTAssertEqual(add.label,"Add Page")
        add.tap()
        expectPages("2 / 2")
        app.buttons["Undo"].tap()
        expectPages("1 / 1")
        app.buttons["Redo"].tap()
        expectPages("2 / 2")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for:.runningBackground,timeout:10) || app.state == .runningBackgroundSuspended)
        app.terminate()
        app.launchArguments = ["-AppleLanguages","(zh-Hans)"]
        app.launch()
        expectPages("2 / 2")
        XCTAssertEqual(app.buttons["workspace-title"].label,title)
        XCTAssertEqual(add.label,"添加页面")
        XCTAssertEqual(position.label,"跳转到页")
        XCTAssertTrue(app.buttons["workspace-title"].value as? String == "已保存 0 笔")
        back.tap()
        XCTAssertTrue(app.buttons["library-home"].waitForExistence(timeout:timeout))
        #else
        throw XCTSkip("Use a disposable iPad simulator")
        #endif
    }
}
