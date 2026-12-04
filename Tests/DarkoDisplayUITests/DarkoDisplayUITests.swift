// darko-display (MIT). Launch smoke tests: the app starts in the Duo layout harness and by default, and shows the
// connect screen (or, by default, the app lock in front of it).
// M2: the DEBUG launch fakes (`LaunchFakes`) put the session screen up with no Mac: All Screens from the Source menu
// (`--darko-fake-displays 3`), Auto-Unlock stopping when the Mac stays locked (`--darko-fake-locked-stays`), and
// Per-Window Aa's minimum-size line (`--darko-fake-window-min 900x700`). The two banners show in every layout, so
// those tests run in whatever pose the simulator is in (folded: the cover).
import XCTest

final class DarkoDisplayUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// The laptop pose in the harness (`-DarkoLayout 669x951 -DarkoHinge half`), the lock bypassed: the fake display
    /// and the connect screen in it.
    @MainActor
    func testLaunchesInTheLaptopHarness() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-DarkoLayout", "669x951", "-DarkoHinge", "half", "-DarkoNoLock"]
        app.launch()
        let harness = app.descendants(matching: .any)["darko.harness"]
        XCTAssertTrue(harness.waitForExistence(timeout: 20), "no layout harness")
        XCTAssertEqual(harness.frame.size.width, 669, accuracy: 1)
        XCTAssertEqual(harness.frame.size.height, 951, accuracy: 1)
        XCTAssertTrue(app.descendants(matching: .any)["darko.connectHeader"].waitForExistence(timeout: 10),
                      "no connect screen")
        XCTAssertTrue(app.textFields["darko.address"].exists)
    }

    /// Default arguments: the app comes up with its lock (on by default) or, with it off, the connect screen.
    @MainActor
    func testLaunchesWithDefaultArguments() throws {
        let app = XCUIApplication()
        app.launch()
        let locked = app.descendants(matching: .any)["darko.locked"]
        let connect = app.descendants(matching: .any)["darko.connectHeader"]
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !locked.exists, !connect.exists {
            _ = locked.waitForExistence(timeout: 1)
        }
        XCTAssertTrue(locked.exists || connect.exists, "neither the lock nor the connect screen")
        XCTAssertFalse(app.descendants(matching: .any)["darko.harness"].exists)
    }

    // MARK: Milestone 2

    /// Three screens on the Mac: "All Screens…" in the Source menu opens their map; a tap shows that screen.
    /// The Source menu is in every layout but the cover's, and simctl can't open a folded Duo simulator, so the
    /// harness pins a phone portrait (no hinge, none of the Duo's sizes, so no stand-in insets) small enough to sit
    /// wholly inside either of the Duo's displays.
    @MainActor
    func testAllScreensFromTheSourceMenu() throws {
        let app = launch(["-DarkoLayout", "400x600", "--darko-fake-displays", "3"])
        let source = app.buttons["darko.sourceMenu"]
        XCTAssertTrue(source.waitForExistence(timeout: 20), "no session controls")
        source.tap()
        // The menu's item, by its identifier or its title.
        let byID = app.buttons["darko.allScreensItem"], byTitle = app.buttons["All Screens…"]
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !byID.exists, !byTitle.exists { _ = byID.waitForExistence(timeout: 0.5) }
        let item = byID.exists ? byID : byTitle
        XCTAssertTrue(item.exists, "no All Screens… in the Source menu")
        item.tap()

        let done = app.buttons["darko.allScreens.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5), "no All Screens sheet")
        for id in 1...3 {
            XCTAssertTrue(app.descendants(matching: .any)["darko.screen.\(id)"].waitForExistence(timeout: 5),
                          "screen \(id) missing from the map")
        }
        let first = app.descendants(matching: .any)["darko.screen.1"]
        XCTAssertEqual(first.value as? String, "Shown")
        let second = app.descendants(matching: .any)["darko.screen.2"]
        second.tap()
        let shown = NSPredicate(format: "value == %@", "Shown")
        expectation(for: shown, evaluatedWith: second)
        waitForExpectations(timeout: 5)

        done.tap()
        XCTAssertTrue(first.waitForNonExistence(timeout: 5), "the sheet didn't close")
    }

    /// Unlock Automatically is on, the Host types the saved password and the Mac stays locked: Auto-Unlock stops and
    /// says so, and the notice closes with its button.
    @MainActor
    func testLockedMacThatStaysLockedStopsAutoUnlock() throws {
        let app = launch(["--darko-fake-locked-stays"])
        let notice = app.descendants(matching: .any)["darko.unlockNotice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 20), "no Auto-Unlock notice")
        let dismiss = app.buttons["darko.unlockNotice.dismiss"]
        XCTAssertTrue(dismiss.exists)
        dismiss.tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 5), "the notice didn't close")
    }

    /// A shared window that can't get smaller than 900×700 pt: the minimum-size line over the session.
    @MainActor
    func testWindowMinimumSizeLine() throws {
        let app = launch(["--darko-fake-window-min", "900x700"])
        let line = app.descendants(matching: .any)["darko.windowAaClamp"]
        XCTAssertTrue(line.waitForExistence(timeout: 20), "no minimum-size line")
        XCTAssertTrue(line.label.contains("900×700"), "label: \(line.label)")
        XCTAssertTrue(line.label.contains("Preview"), "label: \(line.label)")
    }

    /// The app with the lock bypassed and these launch fakes.
    @MainActor
    private func launch(_ fakes: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-DarkoNoLock"] + fakes
        app.launch()
        return app
    }
}
