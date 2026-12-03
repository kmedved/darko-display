// darko-display (MIT). Launch smoke tests: the app starts in the Duo layout harness and by default, and shows the
// connect screen (or, by default, the app lock in front of it).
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
}
