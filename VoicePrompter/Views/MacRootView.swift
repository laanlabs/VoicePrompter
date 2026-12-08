//
//  MacRootView.swift
//  VoicePrompter
//
//  The Mac app is one window. It shows the script library, and presenting a
//  script turns that same window into the teleprompter until it is closed.
//

#if os(macOS)
import SwiftUI
import SwiftData
import Combine

/// What a window is showing: the library, or a script being presented.
final class TeleprompterPresenter: ObservableObject {
    /// The script selected in the library. Kept here so the selection is still
    /// there when a presentation ends and the library comes back.
    @Published var selection: Script.ID?

    @Published private(set) var title = ""
    @Published private(set) var content: String?
    /// Changes with every presentation, so each one starts from a clean teleprompter.
    @Published private(set) var presentationID = UUID()

    var isPresenting: Bool { content != nil }

    func present(title: String, content: String) {
        self.title = title
        self.content = content
        presentationID = UUID()
    }

    func dismiss() {
        content = nil
    }
}

struct MacRootView: View {
    @StateObject private var presenter: TeleprompterPresenter

    init(presenter: TeleprompterPresenter = TeleprompterPresenter()) {
        _presenter = StateObject(wrappedValue: presenter)
    }

    var body: some View {
        Group {
            if let content = presenter.content {
                TeleprompterView(content: content, title: presenter.title) {
                    presenter.dismiss()
                }
                .id(presenter.presentationID)
                .navigationTitle(presenter.title)
            } else {
                MacLibraryView()
            }
        }
        .environmentObject(presenter)
    }
}
#endif
