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
}
