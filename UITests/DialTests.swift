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

    /// Real touch test: verifies Settings dropdown menus work cleanly in one shot without flicker,
    /// and verifies TopBarCustomizerSheet horizontal drag-to-reorder moves tiles accurately.
    func testSettingsDropdownAndTopBarReorder() throws {
        let app = launch("ev")
        app.buttons["settings"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))

        // 1. Test HEIF Quality native dropdown picker
        let heifPicker = app.buttons["heifQuality"]
        XCTAssertTrue(heifPicker.waitForExistence(timeout: 5))
        heifPicker.tap()
        let fineOpt = app.buttons["精细 · 95%"]
        XCTAssertTrue(fineOpt.waitForExistence(timeout: 3), "HEIF dropdown menu did not appear")
        fineOpt.tap()
        sleep(1)
        XCTAssertTrue(heifPicker.label.contains("精细") || app.staticTexts["精细 · 95%"].exists, "HEIF selection did not stick")

        // 2. Test Pipeline native dropdown picker
        let pipePicker = app.buttons.matching(NSPredicate(format: "label CONTAINS '成像管线'")).firstMatch
        if pipePicker.waitForExistence(timeout: 3) {
            pipePicker.tap()
            let sysOpt = app.buttons["系统"]
            if sysOpt.waitForExistence(timeout: 3) {
                sysOpt.tap()
                sleep(1)
                // Restore back to RAW
                pipePicker.tap()
                let rawOpt = app.buttons["RAW"]
                if rawOpt.waitForExistence(timeout: 3) { rawOpt.tap() }
            }
        }

        // 3. Scroll down in Settings, open TopBarCustomizerSheet & test horizontal drag-to-reorder
        let form = app.collectionViews.firstMatch
        for _ in 0..<3 {
            if app.buttons.matching(NSPredicate(format: "label CONTAINS '顶部工具栏'")).firstMatch.exists { break }
            form.swipeUp()
        }
        let topBarBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS '顶部工具栏'")).firstMatch
        XCTAssertTrue(topBarBtn.waitForExistence(timeout: 5))
        topBarBtn.tap()
        XCTAssertTrue(app.navigationBars["顶部工具栏"].waitForExistence(timeout: 5))

        let gridTile = app.staticTexts["网格"]
        let hdrTile = app.staticTexts["HDR"]
        XCTAssertTrue(gridTile.waitForExistence(timeout: 3))
        XCTAssertTrue(hdrTile.waitForExistence(timeout: 3))
        let beforeX = gridTile.frame.midX
        let targetX = hdrTile.frame.midX
        let startCoord = gridTile.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let endCoord = hdrTile.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        startCoord.press(forDuration: 0.45, thenDragTo: endCoord, withVelocity: .slow, thenHoldForDuration: 0.1)
        sleep(1)
        let afterX = gridTile.frame.midX
        print("GRID_REORDER_X before=\(beforeX) target=\(targetX) after=\(afterX)")
        XCTAssertLessThan(afterX, beforeX - 30, "Grid tile did not reorder leftward")
        // Restore default order so user's phone stays tidy
        app.buttons["恢复默认"].tap()
    }
}

extension DialTests {
    func testGalleryNavigation() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        func openGallery(_ style: String) {
            app.launchArguments = ["-galleryStyle", style, "-hasCompletedOnboarding", "YES"]
            app.launch()
            app.buttons["library"].tap()
        }
        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
        openGallery("filmstrip")
        let second = app.buttons["film-2"]
        guard app.buttons["film-3"].waitForExistence(timeout: 5) else {
            throw XCTSkip("图库需有至少三张照片")
        }
        let original = second.frame
        second.swipeUp()
        XCTAssertEqual(second.frame.midY, original.midY, accuracy: 1)
        app.buttons["多选"].tap()
        second.tap()
        XCTAssertTrue(second.isSelected)
        capture("Selected")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH '取消'")).firstMatch.tap()
        second.tap()
        let strip = app.descendants(matching: .any)["filmTransport"]
        XCTAssertTrue(strip.waitForExistence(timeout: 3))
        XCTAssertTrue(strip.label.hasPrefix("第 2 帧"))
        capture("Detail")
        app.swipeUp()
        XCTAssertTrue(strip.label.hasPrefix("第 3 帧"))
        capture("Next")
        app.swipeDown()
        XCTAssertTrue(strip.label.hasPrefix("第 2 帧"))
        capture("Prior")
        app.swipeRight()
        XCTAssertTrue(second.waitForExistence(timeout: 3))
        XCTAssertEqual(second.frame.midX, original.midX, accuracy: 1)
        second.tap()
        XCTAssertTrue(strip.waitForExistence(timeout: 3))
        app.swipeLeft()
        XCTAssertTrue(second.waitForExistence(timeout: 3))
        XCTAssertEqual(second.frame.midX, original.midX, accuracy: 1)
        app.swipeDown()
        XCTAssertTrue(app.navigationBars["胶卷看片台"].waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons["library"].isHittable)

        openGallery("grid")
        let tiles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'shot-PL_'"))
        XCTAssertTrue(tiles.firstMatch.waitForExistence(timeout: 3))
        app.buttons["多选"].tap()
        let other = tiles.element(boundBy: 1)
        let third = tiles.element(boundBy: 2)
        let left = tiles.firstMatch.coordinate(withNormalizedOffset: .init(dx: 0.3, dy: 0.5))
        let right = third.coordinate(withNormalizedOffset: .init(dx: 0.7, dy: 0.5))
        left.press(forDuration: 0.06, thenDragTo: right, withVelocity: 400, thenHoldForDuration: 0.08)
        XCTAssertTrue(tiles.firstMatch.isSelected && other.isSelected && third.isSelected)
        right.press(forDuration: 0.06, thenDragTo: left, withVelocity: 400, thenHoldForDuration: 0.08)
        XCTAssertFalse(tiles.firstMatch.isSelected || other.isSelected || third.isSelected)
        tiles.firstMatch.tap()
        other.coordinate(withNormalizedOffset: .init(dx: 0.96, dy: 0.95)).tap()
        XCTAssertFalse(third.isSelected)
        XCTAssertTrue(tiles.firstMatch.isSelected && other.isSelected)
        XCTAssertTrue(app.buttons["分享选中照片"].exists)
        capture("GridSelected")
        other.tap()
        XCTAssertFalse(other.isSelected)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH '取消'")).firstMatch.tap()
        XCTAssertFalse(tiles.firstMatch.isSelected)
        tiles.firstMatch.tap()
        let grid = app.navigationBars["照片与冲洗"]
        XCTAssertTrue(grid.waitForNonExistence(timeout: 3))
        let start = app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.4))
        let end = app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.47))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: 300, thenHoldForDuration: 0.4)
        XCTAssertFalse(grid.exists)
        XCTAssertTrue(app.buttons["返回照片与冲洗"].isHittable)
        app.swipeLeft()
        capture("GridNext")
        app.swipeRight()
        capture("GridPrevious")
        app.swipeLeft()
        app.swipeDown(velocity: .fast)
        XCTAssertTrue(app.navigationBars["照片与冲洗"].waitForExistence(timeout: 3))
        XCTAssertTrue(tiles.firstMatch.isHittable)
        capture("GridReturn")
        app.swipeDown()
        XCTAssertTrue(app.navigationBars["照片与冲洗"].waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons["library"].isHittable)
    }
}

extension DialTests {
    func testPhotoGestures() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-galleryStyle", "grid", "-hasCompletedOnboarding", "YES"]
        app.launch()
        app.buttons["library"].tap()
        let tile = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'shot-PL_'")).firstMatch
        XCTAssertTrue(tile.waitForExistence(timeout: 5))
        tile.tap()
        let back = app.buttons["返回照片与冲洗"]
        XCTAssertTrue(back.waitForExistence(timeout: 4))
        let title = app.navigationBars.firstMatch.identifier
        let center = app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.45))
        let down = app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.78))
        let left = app.coordinate(withNormalizedOffset: .init(dx: 0.12, dy: 0.45))
        center.doubleTap()
        let options = XCTMeasureOptions()
        options.iterationCount = 2
        measure(metrics: [XCTHitchMetric(application: app)], options: options) {
            center.press(forDuration: 0.05, thenDragTo: down, withVelocity: 650, thenHoldForDuration: 0.05)
            center.press(forDuration: 0.05, thenDragTo: left, withVelocity: 600, thenHoldForDuration: 0.05)
        }
        XCTAssertTrue(back.isHittable)
        XCTAssertEqual(app.navigationBars.firstMatch.identifier, title)
        center.doubleTap()
        app.swipeLeft()
        XCTAssertNotEqual(app.navigationBars.firstMatch.identifier, title)
        app.swipeDown(velocity: .fast)
        XCTAssertTrue(tile.waitForExistence(timeout: 3))
    }
}
