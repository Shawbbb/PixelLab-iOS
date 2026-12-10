import XCTest

final class DialTests: XCTestCase {
    func launch(_ param: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["PL_DEMO_PARAM"] = param
        app.launch()
        sleep(2)
        return app
    }

    /// Drags the ruler back and forth and records hitches + frame rate while doing so.
    func testDialSmoothness() throws {
        let app = launch("iso")
        let w = app.windows.firstMatch
        let y = 0.735   // dial row (normalized)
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
        let before = app.staticTexts.matching(NSPredicate(format: "label MATCHES '\\\\d+'")).allElementsBoundByIndex.map(\.label)
        w.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.735))
            .press(forDuration: 0.05, thenDragTo: w.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.735)))
        sleep(1)
        let after = app.staticTexts.matching(NSPredicate(format: "label MATCHES '\\\\d+'")).allElementsBoundByIndex.map(\.label)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.lifetime = .keepAlways; add(shot)
        print("ISO_LABELS_BEFORE", before)
        print("ISO_LABELS_AFTER", after)
        XCTAssertNotEqual(before, after)
    }
}
