//
//  ScriptEditorView.swift
//  VoicePrompter
//
//  Created by jclaan on 12/21/25.
//

import SwiftUI
import SwiftData
#if os(macOS)
import AppKit
#endif

struct ScriptEditorView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @EnvironmentObject private var presenter: TeleprompterPresenter
    #endif
    
    @State private var title: String
    @State private var content: String
    @State private var isNewScript: Bool
    @State private var hasUnsavedChanges: Bool = false
    
    // Track the actual script object (will be set after first save for new scripts)
    @State private var currentScript: Script?
    
    @State private var saveTask: Task<Void, Never>?
    @State private var showingDeleteConfirmation = false
    @State private var showingTeleprompter = false
    /// Set by Cancel and by Delete. The view still gets an `onDisappear` after
    /// either, and must not write the script back then.
    @State private var isDiscarded = false
    
    init(script: Script?) {
        if let script = script {
            _title = State(initialValue: script.title)
            _content = State(initialValue: script.content)
            // The demo script is not in the database yet. Treating it as new
            // inserts it on the first save instead of editing or deleting an
            // object the model context never saw.
            _isNewScript = State(initialValue: script.isDemo)
            _currentScript = State(initialValue: script.isDemo ? nil : script)
        } else {
            _title = State(initialValue: String(localized: "Untitled Script"))
            _content = State(initialValue: "")
            _isNewScript = State(initialValue: true)
            _currentScript = State(initialValue: nil)
        }
    }
    
    var body: some View {
        VStack(spacing: 0) {
            // Title field at top
            TextField("Script Title", text: $title)
                .font(.title2.bold())
                #if os(macOS)
                .textFieldStyle(.plain)
                #endif
                .padding(.horizontal)
                .padding(.vertical, 12)
                .background(Color.editorBackground)
                .accessibilityIdentifier("editor.title")
                .onChange(of: title) { _, _ in
                    hasUnsavedChanges = true
                    if !isNewScript {
                        debouncedSave()
                    }
                }
            
            Divider()
            
            // Editor
            TextEditor(text: $content)
                .font(.system(.body, design: .monospaced))
                .padding()
                .accessibilityIdentifier("editor.content")
                .onChange(of: content) { _, _ in
                    hasUnsavedChanges = true
                    if !isNewScript {
                        debouncedSave()
                    }
                }
            
            // Stats bar
            HStack {
                Text("\(wordCount) words")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                Spacer()
                
                if hasUnsavedChanges && isNewScript {
                    Text("Unsaved")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                
                Text(formatDuration(estimatedDuration))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding()
            .background(Color.barBackground)
        }
        #if os(macOS)
        .navigationTitle(resolvedTitle)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    present()
                } label: {
                    Label("Present", systemImage: "play.fill")
                }
                .keyboardShortcut(.return, modifiers: .command)
                .help("Present (⌘↩)")
                .accessibilityIdentifier("editor.present")
                .disabled(isContentEmpty)
            }

            ToolbarItem {
                // No destructive role: with it, the toolbar button's action never fired on macOS.
                Button {
                    showingDeleteConfirmation = true
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .help("Delete Script")
                .accessibilityIdentifier("editor.delete")
            }
        }
        // Quitting does not wait for the debounce.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            saveTask?.cancel()
            saveIfNeeded()
        }
        #else
        .navigationTitle(isNewScript ? "New Script" : "Edit Script")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Done/Save button - prominent in top right
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    saveScript()
                    dismiss()
                } label: {
                    Text("Done")
                        .fontWeight(.semibold)
                }
                .accessibilityIdentifier("editor.done")
            }
            
            // Present button
            ToolbarItem(placement: .primaryAction) {
                Button {
                    present()
                } label: {
                    Image(systemName: "play.fill")
                }
                .accessibilityLabel("Present")
                .accessibilityIdentifier("editor.present")
                .disabled(isContentEmpty)
            }
            
            // Cancel/Delete button on the left
            ToolbarItem(placement: .cancellationAction) {
                if isNewScript {
                    Button("Cancel") {
                        // Cancel means discard; without this the disappearing
                        // view auto-saved the script it was asked to drop.
                        isDiscarded = true
                        dismiss()
                    }
                    .accessibilityIdentifier("editor.cancel")
                } else {
                    Button(role: .destructive) {
                        showingDeleteConfirmation = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("Delete Script")
                    .accessibilityIdentifier("editor.delete")
                }
            }
        }
        .fullScreenCover(isPresented: $showingTeleprompter) {
            TeleprompterView(content: content, title: resolvedTitle)
        }
        #endif
        .onDisappear {
            saveTask?.cancel()
            saveIfNeeded()
        }
        .onChange(of: scenePhase) { _, phase in
            // The debounce can be cut short if the app is suspended; save now.
            if phase != .active {
                saveTask?.cancel()
                saveIfNeeded()
            }
        }
        .confirmationDialog("Delete Script", isPresented: $showingDeleteConfirmation, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                deleteScript()
            }
        } message: {
            Text("Are you sure you want to delete this script? This action cannot be undone.")
        }
    }
    
    private var isContentEmpty: Bool {
        content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var resolvedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? String(localized: "Untitled Script") : title
    }

    private var wordCount: Int {
        let plainText = MarkdownParser.extractPlainText(from: content)
        return plainText.split(whereSeparator: { $0.isWhitespace }).count
    }
    
    private var estimatedDuration: TimeInterval {
        let wordsPerSecond = 150.0 / 60.0
        return TimeInterval(wordCount) / wordsPerSecond
    }
    
    private func formatDuration(_ duration: TimeInterval) -> String {
        // "2m 5s", written the way the user's language abbreviates it.
        Duration.seconds(Int(duration)).formatted(.units(allowed: [.minutes, .seconds], width: .narrow))
    }

    private func present() {
        // Save before presenting
        if hasUnsavedChanges || isNewScript {
            saveScript()
        }
        #if os(macOS)
        // The window switches from the library to the teleprompter.
        presenter.present(title: resolvedTitle, content: content)
        #else
        showingTeleprompter = true
        #endif
    }
    
    /// Auto-save if there are changes and it's not a brand new empty script
    private func saveIfNeeded() {
        if hasUnsavedChanges && (!isNewScript || !isContentEmpty) {
            saveScript()
        }
    }

    private func debouncedSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000) // 2 seconds
            if !Task.isCancelled {
                await MainActor.run {
                    saveScript()
                }
            }
        }
    }
    
    private func saveScript() {
        guard !isDiscarded else { return }
        if let script = currentScript {
            // The script may have been deleted elsewhere while this editor was
            // still open (the Mac sidebar); a deleted model must not be written.
            guard !script.isDeleted, script.modelContext != nil else { return }
            // Update existing script
            script.title = resolvedTitle
            script.content = content
            script.updatedAt = Date()
        } else {
            // Create new script ONCE
            let newScript = Script(title: resolvedTitle, content: content)
            modelContext.insert(newScript)
            currentScript = newScript
            isNewScript = false
        }
        
        try? modelContext.save()
        hasUnsavedChanges = false
    }
    
    private func deleteScript() {
        guard let script = currentScript else { return }
        // A pending or later auto-save would write to the deleted script.
        saveTask?.cancel()
        isDiscarded = true
        modelContext.delete(script)
        try? modelContext.save()
        #if !os(macOS)
        dismiss()
        #endif
    }
}

#if !os(macOS)
#Preview {
    NavigationStack {
        ScriptEditorView(script: nil)
            .modelContainer(for: Script.self, inMemory: true)
    }
}
#endif
