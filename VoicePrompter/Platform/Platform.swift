//
//  Platform.swift
//  VoicePrompter
//
//  The few places where iOS and macOS need different system calls.
//

import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum Platform {
    #if os(macOS)
    private static var awakeActivity: NSObjectProtocol?
    #endif

    /// A teleprompter is read hands-free; keep the display from sleeping while one is up.
    static func setScreenAwake(_ awake: Bool) {
        #if os(macOS)
        if awake {
            guard awakeActivity == nil else { return }
            awakeActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .userInitiated],
                reason: "Presenting a script")
        } else if let activity = awakeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            awakeActivity = nil
        }
        #else
        UIApplication.shared.isIdleTimerDisabled = awake
        #endif
    }

    static var isScreenKeptAwake: Bool {
        #if os(macOS)
        awakeActivity != nil
        #else
        UIApplication.shared.isIdleTimerDisabled
        #endif
    }

    /// Where the user can turn microphone access back on.
    static func openMicrophoneSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
        #else
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #endif
    }

    /// Where the user can turn camera or microphone access back on.
    static func openPrivacySettings(for media: CaptureMedia) {
        #if os(macOS)
        let pane = media == .video ? "Privacy_Camera" : "Privacy_Microphone"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
        #else
        openMicrophoneSettings()
        #endif
    }

    static var microphoneSettingsHint: String {
        #if os(macOS)
        String(localized: "System Settings › Privacy & Security › Microphone")
        #else
        String(localized: "Settings")
        #endif
    }
}

extension Color {
    static var editorBackground: Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor)
        #else
        Color(.systemBackground)
        #endif
    }

    static var barBackground: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(.systemGray6)
        #endif
    }
}

extension View {
    /// Icon buttons drawn over the script. macOS would otherwise wrap them in a
    /// push-button bezel; iOS keeps its default borderless look.
    @ViewBuilder
    func overlayButtonStyle() -> some View {
        #if os(macOS)
        buttonStyle(.plain)
        #else
        self
        #endif
    }
}

#if os(macOS)
/// Reports the window a view lives in, and when that window closes.
struct WindowObserver: NSViewRepresentable {
    var onWindow: (NSWindow?) -> Void = { _ in }
    var onClose: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = TrackingView()
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onWindow = onWindow
        context.coordinator.onClose = onClose
    }

    final class Coordinator {
        var onWindow: (NSWindow?) -> Void = { _ in }
        var onClose: () -> Void = {}
        private var observers = NotificationObserverStore()

        func attach(to window: NSWindow?) {
            // Replacing the store unregisters the observer for the previous window.
            observers = NotificationObserverStore()
            onWindow(window)
            guard let window else { return }
            observers.add(NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onClose() }
            })
        }
    }

    final class TrackingView: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.attach(to: window)
        }
    }
}

/// Feeds scroll-wheel and trackpad scrolling over a view to `onScroll`, for
/// content that is moved by hand instead of sitting in a scroll view.
struct ScrollWheelReader: NSViewRepresentable {
    let onScroll: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.onScroll = onScroll
        context.coordinator.start(for: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onScroll = onScroll
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator {
        var onScroll: (CGFloat) -> Void = { _ in }
        private var monitor: Any?

        func start(for view: NSView) {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak view] event in
                guard let self, let view, let window = view.window, event.window === window,
                      view.bounds.contains(view.convert(event.locationInWindow, from: nil)) else {
                    return event
                }
                // A notched mouse wheel reports lines, a trackpad reports points.
                let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
                self.onScroll(event.scrollingDeltaY * scale)
                return nil
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
#endif
