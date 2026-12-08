//
//  VoicePrompterApp.swift
//  VoicePrompter
//
//  Created by jclaan on 12/21/25.
//

import SwiftUI
import SwiftData

@main
struct VoicePrompterApp: App {
    /// UI tests pass `-UITestInMemoryStore` so every run starts with an empty
    /// library and leaves the real one alone. Unit tests run inside the app
    /// and must not touch the real library either.
    private let container: ModelContainer = {
        let process = ProcessInfo.processInfo
        let inMemory = process.arguments.contains("-UITestInMemoryStore")
            || process.environment["XCTestConfigurationFilePath"] != nil
        do {
            return try ModelContainer(for: Script.self,
                                      configurations: ModelConfiguration(isStoredInMemoryOnly: inMemory))
        } catch {
            fatalError("Could not open the script library: \(error)")
        }
    }()

    var body: some Scene {
        #if os(macOS)
        // One window: the library, which becomes the teleprompter while presenting.
        WindowGroup {
            MacRootView()
                .frame(minWidth: 640, minHeight: 400)
        }
        .modelContainer(container)
        .defaultSize(width: 980, height: 640)
        .commands {
            ScriptCommands()
        }

        Settings {
            SettingsView()
        }
        #else
        WindowGroup {
            ScriptListView()
        }
        .modelContainer(container)
        #endif
    }
}
