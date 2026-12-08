import XCTest

#if os(macOS)
/// Drives the Mac app's window: the script library, and the teleprompter
/// that takes its place while presenting. Nothing here starts VoiceTrack.
final class MacAppUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    private func launch(settings: [String: String] = ["scrollMode": "Manual"]) {
        app.launchArguments = ["-UITestInMemoryStore", "-ApplePersistenceIgnoreState", "YES"]
            + settings.flatMap { ["-\($0.key)", $0.value] }
        app.launch()
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testDemoScriptCanBeAddedEditedAndPresented() {
        launch()
        attachScreenshot("library-empty")

        app.buttons["scripts.addDemo"].click()
        let present = app.buttons["editor.present"]
        XCTAssertTrue(present.waitForExistence(timeout: 5), "adding the demo should select it in the editor")
        XCTAssertTrue(app.staticTexts["Gettysburg Address (Demo)"].firstMatch.exists)
        attachScreenshot("library-with-script")

        present.click()
        let close = app.buttons["teleprompter.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 5), "Present should open the teleprompter window")
        XCTAssertTrue(app.staticTexts["Manual"].exists)
        attachScreenshot("teleprompter")

        close.click()
        XCTAssertFalse(close.waitForExistence(timeout: 2), "Close should dismiss the teleprompter window")
        XCTAssertTrue(present.exists, "the library stays open behind it")
    }

    func testFixedSpeedPlaysAndStopsAtTheEndOfTheScript() {
        launch(settings: ["scrollMode": "Fixed Speed", "fixedScrollSpeed": "5"])
        app.buttons["scripts.addDemo"].click()
        app.buttons["editor.present"].click()

        let playPause = app.buttons["teleprompter.playPause"]
        XCTAssertTrue(playPause.waitForExistence(timeout: 5))
        XCTAssertEqual(playPause.label, "Start")
        // Space is the play/stop key.
        app.typeKey(" ", modifierFlags: [])
        XCTAssertEqual(playPause.label, "Stop")
        attachScreenshot("teleprompter-fixed-speed")

        expectation(for: NSPredicate(format: "label == 'Start'"), evaluatedWith: playPause)
        waitForExpectations(timeout: 30)
        XCTAssertNotEqual(app.staticTexts["teleprompter.elapsed"].label, "0:00")
    }

    func testNewScriptFromTheMenuAndDelete() {
        launch()
        app.typeKey("n", modifierFlags: .command)
        let title = app.textFields["editor.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5), "⌘N should create and open a script")
        XCTAssertEqual(title.value as? String, "Untitled Script")

        app.buttons["editor.delete"].click()
        let confirm = app.buttons["Delete"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.click()
        XCTAssertTrue(app.buttons["scripts.addDemo"].waitForExistence(timeout: 5),
                      "deleting the only script returns to the empty library")
    }

    func testSettingsWindowOpens() {
        launch()
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Mic Boost"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.switches["Voice Isolation"].exists, "Voice Isolation is an iOS-only setting")
        attachScreenshot("settings")
    }
}
#endif
