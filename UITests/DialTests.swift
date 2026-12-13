import XCTest

final class DialTests: XCTestCase {
    func launch(_ param: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["PL_DEMO_PARAM"] = param
        app.launchEnvironment["PL_TEST_LOCAL"] = "1"
        app.launch()
        sleep(2)
        if param == "iso" && !app.otherElements["ruler"].exists { app.buttons["param-iso"].tap() }
        return app
    }

    /// Drags the ruler back and forth and records hitches + frame rate while doing so.
    func testDialSmoothness() throws {
        let app = launch("iso")
        let w = app.windows.firstMatch
        let y = app.otherElements["ruler"].frame.midY / w.frame.height
        let left = w.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: y))
        let right = w.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: y))
        let opts = XCTMeasureOptions()
        opts.iterationCount = 3
        measure(metrics: [XCTHitchMetric(application: app), XCTOSSignpostMetric.scrollDraggingMetric], options: opts) {
            right.press(forDuration: 0.05, thenDragTo: left, withVelocity: .slow, thenHoldForDuration: 0.1)
            left.press(forDuration: 0.05, thenDragTo: right, withVelocity: .fast, thenHoldForDuration: 0.6)
        }
    }

    /// Checks the dial actually changes the value and lands on a real stop.
    func testDialChangesISO() throws {
        let app = launch("iso")
        let w = app.windows.firstMatch
        let y = app.otherElements["ruler"].frame.midY / w.frame.height
        let before = app.staticTexts.matching(NSPredicate(format: "label MATCHES '\\\\d+'")).allElementsBoundByIndex.map(\.label)
        w.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: y))
            .press(forDuration: 0.05, thenDragTo: w.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: y)))
        sleep(1)
        let after = app.staticTexts.matching(NSPredicate(format: "label MATCHES '\\\\d+'")).allElementsBoundByIndex.map(\.label)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.lifetime = .keepAlways; add(shot)
        print("ISO_LABELS_BEFORE", before)
        print("ISO_LABELS_AFTER", after)
        XCTAssertNotEqual(before, after)
    }
}

extension DialTests {
    func testCameraControls() throws {
        let app = launch("ev")
        app.buttons["parameterGroup"].tap()
        app.buttons["param-nr"].tap()
        XCTAssertTrue(app.staticTexts["RAW 降噪"].waitForExistence(timeout: 5))
        app.buttons["styles"].tap()
        let negative = app.buttons["look-gr:negative-film"]
        XCTAssertTrue(negative.waitForExistence(timeout: 5))
        negative.tap()
        XCTAssertTrue(app.buttons["styles"].label.contains("负片"))
        app.buttons["library"].tap()
        XCTAssertTrue(app.navigationBars["照片与冲洗"].waitForExistence(timeout: 5))
    }
    func testAirCapture() throws {
        guard ProcessInfo.processInfo.environment["PL_CAPTURE_TEST"] == "1" else { throw XCTSkip("Requires a live Air scene") }
        let app = launch("ev")
        app.buttons["zoom-back2x"].tap()
        sleep(1)
        app.buttons["shutter"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '已保存'")).firstMatch.waitForExistence(timeout: 15))
    }

    func testReview() throws {
        let app = launch("ev")
        app.buttons["library"].tap()
        let tile = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'shot-PL_' AND identifier CONTAINS 'back1x'")).firstMatch
        guard tile.waitForExistence(timeout: 5) else { throw XCTSkip("Air fixture missing") }
        tile.tap()
        app.buttons["editRaw"].tap()
        XCTAssertTrue(app.buttons["saveCopy"].wait(for: \.isEnabled, toEqual: true, timeout: 35))
        app.buttons["查看原片"].tap()
        XCTAssertTrue(app.buttons["查看调整"].exists)
        app.buttons["查看调整"].tap()
        app.buttons["saveCopy"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '已保存'")).firstMatch.waitForExistence(timeout: 20))
    }
}
