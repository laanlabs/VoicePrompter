import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import VoicePrompter

@MainActor
final class TeleprompterViewTests: XCTestCase {
    /// Renders the presentation screen through UIKit hosting and tears it down,
    /// the same way the full-screen cover does, as a smoke test for the view
    /// graph, the engine's observers, and the idle-timer handling.
    func testTeleprompterRendersAndTearsDown() {
        let window = UIWindow(frame: UIScreen.main.bounds)
        let script = Script(title: "Probe", content: "# Title\n\nHello world — hello again.")
        window.rootViewController = UIHostingController(rootView: TeleprompterView(script: script))
        window.makeKeyAndVisible()
        for _ in 0..<10 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)

        window.rootViewController = UIViewController()
        for _ in 0..<10 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }
}
