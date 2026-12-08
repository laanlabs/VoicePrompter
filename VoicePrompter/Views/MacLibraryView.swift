//
//  MacLibraryView.swift
//  VoicePrompter
//
//  The Mac library: scripts in a sidebar, the selected one in the editor.
//

#if os(macOS)
import SwiftUI
import SwiftData

struct NewScriptActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    /// Lets the File menu create a script in whichever library window is in front.
    var newScriptAction: (() -> Void)? {
        get { self[NewScriptActionKey.self] }
        set { self[NewScriptActionKey.self] = newValue }
    }
}

struct ScriptCommands: Commands {
    @FocusedValue(\.newScriptAction) private var newScript

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Script") { newScript?() }
                .keyboardShortcut("n")
                .disabled(newScript == nil)
        }
    }
}

struct MacLibraryView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Script.updatedAt, order: .reverse) private var scripts: [Script]
    @EnvironmentObject private var presenter: TeleprompterPresenter

    @State private var searchText = ""
    @State private var scriptPendingDeletion: Script?

    private var filteredScripts: [Script] {
        if searchText.isEmpty {
            return scripts
        }
        return scripts.filter { script in
            script.title.localizedCaseInsensitiveContains(searchText) ||
            script.content.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var selectedScript: Script? {
        scripts.first { $0.id == presenter.selection }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $presenter.selection) {
                ForEach(filteredScripts) { script in
                    ScriptRowView(script: script)
                        .tag(script.id)
                        .contextMenu {
                            Button("Delete…", role: .destructive) {
                                scriptPendingDeletion = script
                            }
                        }
                }
            }
            .overlay {
                if !scripts.isEmpty && filteredScripts.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                }
            }
            .searchable(text: $searchText, placement: .sidebar, prompt: "Search scripts")
            .onDeleteCommand {
                scriptPendingDeletion = selectedScript
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 400)
            .toolbar {
                ToolbarItem {
                    Button(action: newScript) {
                        Label("New Script", systemImage: "plus")
                    }
                    .help("New Script (⌘N)")
                    .accessibilityIdentifier("scripts.new")
                }
            }
        } detail: {
            if let script = selectedScript {
                // The editor copies the script into its own state, so each
                // script needs its own editor.
                ScriptEditorView(script: script)
                    .id(script.id)
            } else if scripts.isEmpty {
                ContentUnavailableView {
                    Label("No Scripts", systemImage: "doc.text")
                } description: {
                    Text("Create your first script, or start with the demo.")
                } actions: {
                    Button("New Script", action: newScript)
                    Button("Add Demo Script", action: addDemoScript)
                        .accessibilityIdentifier("scripts.addDemo")
                }
            } else {
                ContentUnavailableView("No Script Selected", systemImage: "doc.text",
                                       description: Text("Choose a script in the sidebar."))
            }
        }
        .navigationTitle("VoicePrompter")
        .focusedSceneValue(\.newScriptAction, newScript)
        .confirmationDialog("Delete Script",
                            isPresented: Binding(get: { scriptPendingDeletion != nil },
                                                 set: { if !$0 { scriptPendingDeletion = nil } }),
                            presenting: scriptPendingDeletion) { script in
            Button("Delete", role: .destructive) { delete(script) }
        } message: { script in
            Text("Are you sure you want to delete “\(script.title)”? This action cannot be undone.")
        }
    }

    private func newScript() {
        insert(Script())
    }

    private func addDemoScript() {
        let demo = Script.demo
        insert(Script(title: demo.title, content: demo.content))
    }

    private func insert(_ script: Script) {
        modelContext.insert(script)
        try? modelContext.save()
        // A search that hides the new script would leave nothing selected.
        searchText = ""
        presenter.selection = script.id
    }

    private func delete(_ script: Script) {
        if presenter.selection == script.id { presenter.selection = nil }
        modelContext.delete(script)
        try? modelContext.save()
    }
}
#endif
