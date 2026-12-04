// darko-display (MIT). Launch smoke tests: the app starts in the Duo layout harness and by default, and shows the
// connect screen (or, by default, the app lock in front of it).
// M2: the DEBUG launch fakes (`LaunchFakes`) put the session screen up with no Mac: All Screens from the Source menu
// (`--darko-fake-displays 3`), Auto-Unlock stopping when the Mac stays locked (`--darko-fake-locked-stays`), and
// Per-Window Aa's minimum-size line (`--darko-fake-window-min 900x700`). The two banners show in every layout, so
// those tests run in whatever pose the simulator is in (folded: the cover).
// M3: the Mac's menus with no Mac (`--darko-fake-menus`: three menus, a nested submenu, a disabled item, a 500-item
// menu with more on the Mac, a press recorded as the Menus button's value), the iPad menu bar's build with them
// (`-DarkoMenuDump 1` shows its line, `darko.menuDump`; skipped on iPhone), Picture in Picture's switch in Settings
// (`-DarkoPiPSupported 1` for a simulator that says it can't), and a Recent chip's context menu opening without the
// iOS 27.2 abort that interactive glass under a menu causes (`--darko-fake-recents`).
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

    // MARK: Milestone 3

    /// The Mac's menus, answered by the fake: File (New Window, a nested Open Recent, a disabled Close), Edit and
    /// Long; a press in Open Recent is recorded on the Menus button.
    @MainActor
    func testFakeMacMenus() throws {
        let app = launch(["-DarkoLayout", "400x600", "--darko-fake-menus"])
        let menus = app.buttons["darko.menus"]
        XCTAssertTrue(menus.waitForExistence(timeout: 20), "no Menus button")
        menus.tap()
        for title in ["File", "Edit", "Long"] {
            XCTAssertTrue(app.buttons[title].waitForExistence(timeout: 5), "no \(title) menu")
        }
        app.buttons["File"].tap()
        XCTAssertTrue(menuRow(app, "New Window").waitForExistence(timeout: 5), "File didn't open")
        let close = menuRow(app, "Close")
        XCTAssertTrue(close.exists, "no Close")
        XCTAssertFalse(close.isEnabled, "Close is disabled on the Mac")
        menuRow(app, "Open Recent").tap()
        let report = menuRow(app, "Report.pages")
        XCTAssertTrue(report.waitForExistence(timeout: 5), "Open Recent didn't open")
        XCTAssertTrue(menuRow(app, "Budget.numbers").exists)
        report.tap()

        expectation(for: NSPredicate(format: "value CONTAINS %@", "Report.pages"), evaluatedWith: menus)
        waitForExpectations(timeout: 5)
        let value = menus.value as? String ?? ""
        XCTAssertTrue(value.hasPrefix("Pressed"), "value: \(value)")
        XCTAssertTrue(value.contains("v7"), "the press carries the menus' version: \(value)")
    }

    /// A 500-item menu, with the Mac saying 25 more didn't fit: the last row says so.
    @MainActor
    func testFakeMacMenusLongMenu() throws {
        let app = launch(["-DarkoLayout", "400x600", "--darko-fake-menus"])
        let menus = app.buttons["darko.menus"]
        XCTAssertTrue(menus.waitForExistence(timeout: 20), "no Menus button")
        menus.tap()
        let long = app.buttons["Long"]
        XCTAssertTrue(long.waitForExistence(timeout: 5), "no Long menu")
        long.tap()
        XCTAssertTrue(menuRow(app, "Item 1").waitForExistence(timeout: 5), "Long didn't open")
        let items = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Item "))
        XCTAssertGreaterThan(items.count, 5)
        let more = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "25 more on the Mac"))
            .firstMatch
        // Swipe the menu's list, not a row, at the default speed: a swipe as short as one row, or a fast one on iPad,
        // reads as a press, which picks the row and closes the menu. The iPad needs about 35 of these.
        let list = app.collectionViews.firstMatch
        var swipes = 0
        while !more.exists, swipes < 80 {
            XCTAssertTrue(list.exists, "the menu closed: \(menus.value as? String ?? "")")
            list.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(more.exists, "no “25 more on the Mac” row after \(swipes) swipes")
    }

    /// iPad: the menu bar's build puts the fake's three menus in (after View). The menu bar is the iPad's only.
    @MainActor
    func testIPadMenuBarHasTheMacMenus() throws {
        let app = launch(["-DarkoLayout", "400x600", "--darko-fake-menus", "-DarkoMenuDump", "1"])
        XCTAssertTrue(app.buttons["darko.menus"].waitForExistence(timeout: 20), "no Menus button")
        let dump = app.staticTexts["darko.menuDump"]
        XCTAssertTrue(dump.waitForExistence(timeout: 10), "no menu bar build")
        if dump.label.contains("not an iPad") { throw XCTSkip("The menu bar is the iPad's") }
        expectation(for: NSPredicate(format: "label CONTAINS %@", "3 Mac menus"), evaluatedWith: dump)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(dump.label.contains("after View") || dump.label.contains("before Window")
                      || dump.label.contains("at the end of the bar"), "label: \(dump.label)")
    }

    /// Picture in Picture's switch in Settings turns on and off, with the footnote about the app switcher's cover.
    /// (Off by default and greyed out with App Lock at Immediately: the unit tests; this run bypasses the lock.)
    @MainActor
    func testPictureInPictureSetting() throws {
        // The phone portrait in the harness, as the other session tests: a folded Duo simulator shows the cover's
        // list of Macs, which has no Settings button.
        let app = launch(["-DarkoLayout", "400x600", "-DarkoPiPSupported", "1"])
        let settings = app.buttons["darko.settingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20), "no Settings button")
        settings.tap()
        let toggle = app.switches["darko.pipToggle"]
        let footer = app.staticTexts["darko.pipFooter"]
        XCTAssertTrue(app.collectionViews.firstMatch.waitForExistence(timeout: 5), "no Settings sheet")
        // A Form shows only the rows in view, and a full swipe can leave the switch at the bottom edge with its
        // footnote below it: short drags until both are on screen.
        var drags = 0
        while !(toggle.exists && toggle.isHittable && footer.exists), drags < 16 {
            let start = app.collectionViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -150)))
            drags += 1
        }
        XCTAssertTrue(toggle.exists, "no Picture in Picture switch")
        XCTAssertTrue(toggle.isEnabled, "the switch is greyed out with the lock off")
        XCTAssertTrue(footer.exists, "no footnote")
        XCTAssertTrue(footer.label.contains("app switcher"), "footer: \(footer.label)")

        let before = toggle.value as? String
        flip(toggle)
        expectation(for: NSPredicate(format: "value != %@", before ?? ""), evaluatedWith: toggle)
        waitForExpectations(timeout: 5)
        flip(toggle)
        expectation(for: NSPredicate(format: "value == %@", before ?? ""), evaluatedWith: toggle)
        waitForExpectations(timeout: 5)
        // Leave it off for the next run (the default).
        if toggle.value as? String == "1" { flip(toggle) }
    }

    /// A Recent chip's context menu opens and closes with the app still up. On iOS 27.2, interactive glass (what
    /// `.buttonStyle(.glass)` draws) under a `.contextMenu` aborts the app as the menu opens ("UICollectionView
    /// dataSource is not set"); the chip is a plain button on non-interactive glass. Closed without removing anything,
    /// so the fake's address is never saved.
    @MainActor
    func testRecentChipContextMenu() throws {
        let address = "192.0.2.77"
        let app = launch(["-DarkoLayout", "400x600", "--darko-fake-recents", address])
        // DirectLinks adds "Search Nearby" 3 s after the window opens when no Mac answers on LAN; wait for the
        // layout to settle so it doesn't push the Recent chip off screen mid-press.
        _ = app.buttons["Search Nearby"].waitForExistence(timeout: 5)
        let chip = app.buttons["darko.recent.\(address)"]
        XCTAssertTrue(chip.waitForExistence(timeout: 10), "no Recent chip")
        // Short drags of the connect screen until the whole chip is inside the 400×600 harness (XCUITest's
        // `isHittable` checks against the full window, so a chip clipped by the harness bottom still reports true).
        let harness = app.otherElements["darko.harness"]
        var drags = 0
        while (!chip.isHittable || (harness.exists && chip.frame.maxY > harness.frame.maxY - 24)), drags < 6 {
            let start = app.scrollViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -150)))
            drags += 1
        }
        XCTAssertTrue(chip.isHittable, "the Recent chip stayed off screen")

        chip.press(forDuration: 1)
        let remove = menuRow(app, "Remove from Recents")
        XCTAssertTrue(remove.waitForExistence(timeout: 3), "no context menu")
        XCTAssertEqual(app.state, .runningForeground, "the app went as the menu opened")

        // Outside the menu: it closes and the chip stays.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap()
        XCTAssertTrue(remove.waitForNonExistence(timeout: 3), "the menu didn't close")
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(chip.exists, "the chip went without being removed")
    }

    /// A row of a menu by its title. iOS reads a row's subtitle (the Mac's shortcut) after its title:
    /// "New Window, ⌘N".
    @MainActor
    private func menuRow(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", title, title + ", ")).firstMatch
    }

    /// A Form's switch: its own control, not the row's label.
    @MainActor
    private func flip(_ toggle: XCUIElement) {
        let inner = toggle.switches.firstMatch
        (inner.exists ? inner : toggle).tap()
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
