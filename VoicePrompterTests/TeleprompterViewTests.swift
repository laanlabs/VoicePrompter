import Foundation
import SwiftData
import SwiftUI
import XCTest
@testable import VoicePrompter

@MainActor
final class TeleprompterViewTests: XCTestCase {
    private func spinRunLoop() {
        for _ in 0..<10 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    /// Renders the presentation screen through the platform's hosting view and
    /// tears it down, as a smoke test for the view graph, the engine's
    /// observers, and keeping the screen awake only while presenting.
    func testTeleprompterRendersAndTearsDown() {
        let teleprompter = TeleprompterView(content: "# Title\n\nHello world — hello again.")

        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: teleprompter)
        window.orderFront(nil)
        spinRunLoop()
        XCTAssertTrue(Platform.isScreenKeptAwake)

        window.close()
        spinRunLoop()
        XCTAssertFalse(Platform.isScreenKeptAwake, "closing the window must end the presentation")
        #else
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: teleprompter)
        window.makeKeyAndVisible()
        spinRunLoop()
        XCTAssertTrue(Platform.isScreenKeptAwake)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)

        window.rootViewController = UIViewController()
        spinRunLoop()
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        #endif
    }

    #if os(macOS)
    /// On the Mac the teleprompter takes over the library's window. Closing it
    /// has to hand the window back and end the presentation, and closing the
    /// window itself mid-presentation has to end it too.
    func testMacWindowSwitchesBetweenLibraryAndTeleprompter() async throws {
        let container = try ModelContainer(for: Script.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let presenter = TeleprompterPresenter()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MacRootView(presenter: presenter).modelContainer(container))
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(Platform.isScreenKeptAwake, "the library is not a presentation")

        for round in 1...3 {
            presenter.present(title: "Demo", content: "# Title\n\nHello world — hello again.")
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertTrue(Platform.isScreenKeptAwake, "round \(round): presenting shows the teleprompter in the same window")

            presenter.dismiss()
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertFalse(Platform.isScreenKeptAwake, "round \(round): closing the teleprompter ends the presentation")
        }

        presenter.present(title: "Demo", content: "Hello world.")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(Platform.isScreenKeptAwake)
        window.close()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(Platform.isScreenKeptAwake, "closing the window must end the presentation")
    }
    #endif
}
