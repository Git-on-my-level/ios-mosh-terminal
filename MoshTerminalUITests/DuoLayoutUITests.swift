import XCTest

/// Walks the main screens and attaches a screenshot of each, checking that the controls people need
/// are on screen. Runs in whatever posture the simulator is in, so run it once folded and once
/// unfolded on an iPhone Duo. Terminal screens need an SSH host with mosh: set
/// `TEST_RUNNER_LAYOUT_SSH_HOST`, `_PORT` and `_USER` (the host must accept a newly generated key).
final class DuoLayoutUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = true
        app = XCUIApplication()
    }

    func testHostAndSettingsScreens() {
        app.launchEnvironment["MOSH_EPHEMERAL_STORE"] = "1"
        app.launchEnvironment["MOSH_SEED_HOSTS"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["Add Host"].firstMatch.waitForExistence(timeout: 60))
        snap("01-hosts")
        assertOnScreen(app.buttons["Add Host"].firstMatch, "Add Host")
        tap(app.buttons["Add Host"].firstMatch)
        snap("02-new-host")
        assertOnScreen(app.buttons["Cancel"].firstMatch, "Cancel")
        tap(app.buttons["Cancel"].firstMatch)

        selectTab("Settings")
        snap("03-settings")
        tap(app.buttons["Terminal Theme"].firstMatch)
        snap("04-theme")
        back()
        tap(app.buttons["Manage Keys"].firstMatch)
        XCTAssertTrue(app.staticTexts["No Keys"].waitForExistence(timeout: 10) || app.buttons["Generate"].exists)
        snap("05-keys")
        back()
        let about = app.buttons["About"].firstMatch
        for _ in 0..<4 where !(about.exists && about.isHittable) { scrollDown() }
        tap(about)
        XCTAssertTrue(app.staticTexts["Mosh Terminal"].waitForExistence(timeout: 10))
        snap("06-about")
    }

    func testTerminalScreens() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let hostname = environment["LAYOUT_SSH_HOST"] else {
            throw XCTSkip("Set TEST_RUNNER_LAYOUT_SSH_HOST to run the terminal screens.")
        }
        app.launch()
        XCTAssertTrue(app.buttons["Add Host"].firstMatch.waitForExistence(timeout: 60))
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Home Server'")).firstMatch
        if !row.waitForExistence(timeout: 3) {
            createKeyAndHost(hostname, environment["LAYOUT_SSH_PORT"] ?? "22", environment["LAYOUT_SSH_USER"] ?? "dev")
        }
        snap("07b-hosts-real")
        tap(row)
        let trust = app.alerts.buttons["Trust"]
        if trust.waitForExistence(timeout: 20) {
            snap("08-trust")
            trust.tap()
        }
        XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 40), "Session should connect")
        pause(3)
        snap("09-terminal-keyboard")
        assertOnScreen(app.buttons["Disconnect"], "Disconnect")
        app.typeText("uname -a\n")
        pause(2)
        snap("10-terminal-typed")
        pause(TimeInterval(environment["LAYOUT_HOLD_SECONDS"] ?? "0") ?? 0)
    }

    // MARK: Helpers

    private func createKeyAndHost(_ hostname: String, _ port: String, _ user: String) {
        selectTab("Settings")
        tap(app.buttons["Manage Keys"].firstMatch)
        tap(app.buttons["Generate"].firstMatch)
        XCTAssertTrue(app.textFields["My key"].waitForExistence(timeout: 10), "Generate sheet should open")
        // The button behind the sheet has the same label but can't be hit.
        let confirm = app.buttons.matching(identifier: "Generate").allElementsBoundByIndex.last { $0.isHittable }
        confirm?.tap()
        tap(app.buttons["Done"].firstMatch)
        selectTab("Hosts")
        tap(app.buttons["Add Host"].firstMatch)
        // Port first: once the keyboard is up it covers this field on the unfolded display.
        let portField = app.textFields["22"].firstMatch
        XCTAssertTrue(portField.waitForExistence(timeout: 10))
        // Double tap selects the default port, so typing replaces it.
        portField.doubleTap()
        portField.typeText(port)
        XCTAssertEqual(portField.value as? String, port)
        enter("Home Server", "Display name")
        enter(hostname, "Hostname")
        enter(user, "Username")
        XCTAssertTrue(app.buttons["Save"].isEnabled, "The new host should be valid")
        snap("07-new-host-filled")
        tap(app.buttons["Save"])
    }

    /// `app.swipeUp()` does nothing on the unfolded display, so drag by window coordinates.
    private func scrollDown() {
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.75))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.2)))
    }

    private func enter(_ text: String, _ field: String) {
        tap(app.textFields[field])
        app.textFields[field].typeText(text)
    }

    /// The Duo keeps the tab bar in a vertical bar, so match the button wherever it is.
    private func selectTab(_ name: String) {
        let tab = app.tabBars.buttons[name]
        tap(tab.exists ? tab : app.buttons[name].firstMatch)
    }

    /// The Duo moves the back button out of the navigation bar into its vertical bar.
    private func back() {
        let button = app.buttons["BackButton"].firstMatch
        tap(button.waitForExistence(timeout: 3) ? button : app.buttons["Back"].firstMatch)
    }

    private func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        guard element.waitForExistence(timeout: 20) else {
            return XCTFail("Missing \(element)", file: file, line: line)
        }
        element.tap()
    }

    private func assertOnScreen(_ element: XCUIElement, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.exists && element.isHittable, "\(name) should be reachable", file: file, line: line)
        XCTAssertTrue(
            app.windows.firstMatch.frame.contains(element.frame), "\(name) is clipped: \(element.frame)",
            file: file, line: line)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func snap(_ name: String) {
        pause(0.8)
        // `XCUIScreen.main` is always the cover display, which is black while a Duo is unfolded.
        for (index, screen) in XCUIScreen.screens.enumerated() {
            let attachment = XCTAttachment(screenshot: screen.screenshot())
            attachment.name = "\(name)-display\(index)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
