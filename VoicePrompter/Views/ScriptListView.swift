//
//  ScriptListView.swift
//  VoicePrompter
//
//  Created by jclaan on 12/21/25.
//

import SwiftUI
import SwiftData

#if !os(macOS)
struct ScriptListView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Script.updatedAt, order: .reverse) private var scripts: [Script]
    
    @State private var searchText = ""
    @State private var showingNewScript = false
    @State private var showingSettings = false
    
    var filteredScripts: [Script] {
        if searchText.isEmpty {
            return scripts
        }
        return scripts.filter { script in
            script.title.localizedCaseInsensitiveContains(searchText) ||
            script.content.localizedCaseInsensitiveContains(searchText)
        }
    }
    
    var body: some View {
        NavigationStack {
            Group {
                if scripts.isEmpty {
                    // One list, so the demo row and the hint share a background.
                    List {
                        NavigationLink {
                            ScriptEditorView(script: .demo)
                        } label: {
                            ScriptRowView(script: .demo)
                        }

                        ContentUnavailableView(
                            "No Scripts",
                            systemImage: "doc.text",
                            description: Text("Tap + to create your first script\nOr try the demo script")
                        )
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                } else if filteredScripts.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    List {
                        ForEach(filteredScripts) { script in
                            NavigationLink {
                                ScriptEditorView(script: script)
                            } label: {
                                ScriptRowView(script: script)
                            }
                        }
                        .onDelete(perform: deleteScripts)
                    }
                }
            }
            .navigationTitle("Scripts")
            .searchable(text: $searchText, prompt: "Search scripts")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                    .accessibilityIdentifier("scripts.settings")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingNewScript = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("New Script")
                    .accessibilityIdentifier("scripts.new")
                }
            }
            .sheet(isPresented: $showingNewScript) {
                NavigationStack {
                    ScriptEditorView(script: nil)
                }
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView()
            }
        }
    }
    
    private func deleteScripts(offsets: IndexSet) {
        withAnimation {
            for index in offsets {
                modelContext.delete(filteredScripts[index])
            }
        }
    }
}

#endif

struct ScriptRowView: View {
    let script: Script
    
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(script.title)
                    .font(.headline)
                
                if script.isDemo {
                    Spacer()
                    
                    Text("DEMO")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.1))
                        .foregroundColor(.blue)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule()
                                .stroke(Color.blue.opacity(0.2), lineWidth: 1)
                        )
                }
            }
            
            HStack {
                Label("\(script.wordCount) words", systemImage: "doc.text")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                Spacer()
                
                Text(formatDuration(script.estimatedDuration))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
    
    private func formatDuration(_ duration: TimeInterval) -> String {
        // "2m 5s", written the way the user's language abbreviates it.
        Duration.seconds(Int(duration)).formatted(.units(allowed: [.minutes, .seconds], width: .narrow))
    }
}

#if !os(macOS)
#Preview {
    ScriptListView()
        .modelContainer(for: Script.self, inMemory: true)
}
#endif

