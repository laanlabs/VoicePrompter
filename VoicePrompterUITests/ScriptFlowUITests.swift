import XCTest

#if os(iOS)
/// End-to-end checks of the script library, editor and presentation flow.
/// Each test launches with an empty in-memory library, and none of them starts
/// VoiceTrack, so nothing touches the microphone or the speech model.
final class ScriptFlowUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    /// Launch arguments override stored settings for one run without changing them.
    private func launch(settings: [String: String] = ["scrollMode": "Manual"]) {
        app.launchArguments = ["-UITestInMemoryStore"] + settings.flatMap { ["-\($0.key)", $0.value] }
        app.launch()
    }

    private func openDemoAndPresent() {
        app.staticTexts["Gettysburg Address (Demo)"].firstMatch.tap()
        let present = app.buttons["editor.present"]
        XCTAssertTrue(present.waitForExistence(timeout: 5))
        present.tap()
        XCTAssertTrue(app.buttons["teleprompter.close"].waitForExistence(timeout: 5),
                      "the teleprompter should open")
    }

    func testPresentingTheDemoScriptKeepsTheEditorOpen() {
        launch()
        openDemoAndPresent()

        let close = app.buttons["teleprompter.close"]
        // Presenting saves the demo into the library; give the list time to react.
        sleep(2)
        XCTAssertTrue(close.exists, "the teleprompter should stay open")
        close.tap()

        XCTAssertTrue(app.buttons["editor.present"].waitForExistence(timeout: 5),
                      "closing the teleprompter should return to the editor")
    }

    func testCancellingANewScriptDiscardsIt() {
        launch()
        app.buttons["scripts.new"].tap()
        let content = app.textViews["editor.content"]
        XCTAssertTrue(content.waitForExistence(timeout: 5))
        content.tap()
        content.typeText("Words I decided not to keep")
        app.buttons["editor.cancel"].tap()

        XCTAssertTrue(app.staticTexts["No Scripts"].waitForExistence(timeout: 5),
                      "a cancelled script must not be saved")
        XCTAssertFalse(app.staticTexts["Untitled Script"].exists)
    }

    func testDoneSavesANewScriptAndDeleteRemovesIt() {
        launch()
        app.buttons["scripts.new"].tap()
        let content = app.textViews["editor.content"]
        XCTAssertTrue(content.waitForExistence(timeout: 5))
        content.tap()
        content.typeText("Keep these words")
        app.buttons["editor.done"].tap()

        let row = app.staticTexts["Untitled Script"]
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Done should save the script")
        row.tap()

        // Edit, then delete before the two-second auto-save has fired.
        let editor = app.textViews["editor.content"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        editor.typeText(" and more")
        app.buttons["editor.delete"].tap()
        let confirm = app.buttons["Delete"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()

        XCTAssertTrue(app.staticTexts["No Scripts"].waitForExistence(timeout: 5))
        // Outlast the pending auto-save: it must not bring the script back or crash.
        sleep(3)
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertFalse(app.staticTexts["Untitled Script"].exists)
    }

    func testFixedSpeedRunsTheClockAndStopsAtTheEndOfTheScript() {
        launch(settings: ["scrollMode": "Fixed Speed", "fixedScrollSpeed": "5"])
        openDemoAndPresent()

        let playPause = app.buttons["teleprompter.playPause"]
        let elapsed = app.staticTexts["teleprompter.elapsed"]
        XCTAssertEqual(playPause.label, "Start")
        XCTAssertEqual(elapsed.label, "0:00")
        playPause.tap()
        XCTAssertEqual(playPause.label, "Stop")

        // The demo is a few seconds long at five lines a second.
        let stopped = NSPredicate(format: "label == 'Start'")
        expectation(for: stopped, evaluatedWith: playPause)
        waitForExpectations(timeout: 30)
        XCTAssertNotEqual(elapsed.label, "0:00", "the clock should have counted while scrolling")

        // Once stopped, the clock holds its value.
        let reading = elapsed.label
        sleep(2)
        XCTAssertEqual(elapsed.label, reading)
    }

    func testChangingScrollModeInSettingsAppliesToTheOpenTeleprompter() {
        // No scroll mode override here: an override would also mask the change.
        launch(settings: [:])
        openDemoAndPresent()
        selectScrollMode("Fixed Speed")
        addTeardownBlock { [app] in
            // Settings persist on the simulator; put the default back.
            guard let app, app.buttons["teleprompter.settings"].exists else { return }
            self.selectScrollMode("Voice Track")
        }

        let playPause = app.buttons["teleprompter.playPause"]
        XCTAssertTrue(app.staticTexts["Paused"].waitForExistence(timeout: 5))
        playPause.tap()
        XCTAssertTrue(app.staticTexts["Auto-scroll"].waitForExistence(timeout: 5))

        selectScrollMode("Manual")
        XCTAssertTrue(app.staticTexts["Manual"].waitForExistence(timeout: 5))
        XCTAssertFalse(playPause.exists, "Manual mode has nothing to start or stop")
    }

    private func selectScrollMode(_ mode: String) {
        app.buttons["teleprompter.settings"].tap()
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Scroll Mode'")).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.tap()
        let option = app.buttons[mode].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
        app.buttons["settings.done"].tap()
        XCTAssertTrue(app.buttons["teleprompter.close"].waitForExistence(timeout: 5))
    }
}
#endif
