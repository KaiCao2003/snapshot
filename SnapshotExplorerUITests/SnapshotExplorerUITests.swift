import XCTest

@MainActor
final class SnapshotExplorerUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testWelcomeExperienceIsAccessible() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launch()

        XCTAssertTrue(app.windows["Snapshot Explorer"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Choose SMB Share"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.menuBars.menuBarItems["Navigate"].exists)
        XCTAssertTrue(app.menuBars.menuBarItems["Item"].exists)
        XCTAssertFalse(app.toolbars.buttons["Quick Look"].exists)
        XCTAssertFalse(app.toolbars.buttons["Show Hidden Files"].exists)
        XCTAssertFalse(app.staticTexts["Snapshots are always read only"].exists)

        app.menuBars.menuBarItems["Item"].click()
        XCTAssertFalse(app.menuItems["Quick Look"].exists)
        app.typeKey(.escape, modifierFlags: [])
        app.menuBars.menuBarItems["View"].click()
        XCTAssertFalse(app.menuItems["Show Hidden Files"].exists)
        XCTAssertFalse(app.menuItems["Hide Hidden Files"].exists)
        app.typeKey(.escape, modifierFlags: [])

        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Snapshot Explorer Welcome"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testBrowserSearchCountsAndFolderNavigation() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--ui-testing-browser"]
        app.launch()
        let search = app.textFields["browser.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["146 items"].waitForExistence(timeout: 5))
        search.click()
        search.typeText("Report 145")
        XCTAssertTrue(app.staticTexts["1 of 146 items"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Report 145.txt"].exists)
        app.buttons["Clear Search"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["146 items"].waitForExistence(timeout: 5))
        search.click()
        search.typeText("not-a-file")
        XCTAssertTrue(app.staticTexts["No Matching Items"].waitForExistence(timeout: 5))
        app.buttons["Clear Search"].firstMatch.click()
        let folder = app.descendants(matching: .any)["browser.item.Documents"].firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        folder.doubleClick()
        XCTAssertTrue(app.staticTexts["Notes.txt"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["1 item"].exists)
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["146 items"].waitForExistence(timeout: 5))
        let returnedFolder = app.staticTexts["browser.item.Documents"].firstMatch
        XCTAssertTrue(returnedFolder.waitForExistence(timeout: 5))
        XCTAssertTrue(returnedFolder.isHittable, app.debugDescription)
        returnedFolder.doubleClick()
        XCTAssertTrue(app.staticTexts["Notes.txt"].waitForExistence(timeout: 5))
        app.buttons["browser.share-root"].click()
        XCTAssertTrue(app.staticTexts["146 items"].waitForExistence(timeout: 5))

        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "Snapshot Explorer Synthetic Browser"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testSnapshotDiscoveryFailureHasVisibleRecoveryAction() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--ui-testing-browser", "--ui-testing-catalog-failure"]
        app.launch()

        XCTAssertTrue(app.staticTexts["Previous Versions Unavailable"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Snapshot enumeration failed. Fixture snapshot discovery failed"].exists)
        XCTAssertTrue(app.staticTexts["Refresh Previous Versions and try again."].exists)
        let retry = app.buttons["versions.retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(retry.isHittable, app.debugDescription)
        retry.click()
        XCTAssertTrue(app.staticTexts["Previous Versions Unavailable"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["146 items"].waitForExistence(timeout: 5))
    }

    func testPreviousVersionMenuShowsExactSnapshotDates() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--ui-testing-browser", "--ui-testing-snapshot-dates"]
        app.launch()

        XCTAssertTrue(app.staticTexts["146 items"].waitForExistence(timeout: 10))
        let picker = app.descendants(matching: .any)["versions.picker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.click()
        let newest = app.menuItems["versions.snapshot.@GMT-2026.09.28-00.00.00"]
        let older = app.menuItems["versions.snapshot.@GMT-2026.09.27-17.34.56"]
        XCTAssertTrue(newest.waitForExistence(timeout: 5))
        XCTAssertTrue(older.exists)
        XCTAssertTrue(newest.label.contains("2026"))
        XCTAssertTrue(older.label.contains("56"))
        XCTAssertNotEqual(newest.label, older.label)
        app.menuItems["Present"].click()
        XCTAssertTrue(app.staticTexts["146 items"].exists)
    }
}
