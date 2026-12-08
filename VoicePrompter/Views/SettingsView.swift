//
//  SettingsView.swift
//  VoicePrompter
//
//  Created by jclaan on 12/21/25.
//

import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = AppSettings.shared
    @State private var cameras: [CameraDevice] = []

    private static var defaultCameraName: LocalizedStringKey {
        #if os(macOS)
        "System Default"
        #else
        "Front Camera"
        #endif
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        if let build = info?["CFBundleVersion"] as? String {
            return "\(version) (\(build))"
        }
        return version
    }
    
    var body: some View {
        #if os(macOS)
        // Shown in the app's Settings window (⌘,), which has its own title and close button.
        form
            .formStyle(.grouped)
            .frame(width: 480, height: 640)
        #else
        NavigationStack {
            form
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            dismiss()
                        }
                        .accessibilityIdentifier("settings.done")
                    }
                }
        }
        #endif
    }

    private var form: some View {
        Form {
            Section("Display") {
                VStack(alignment: .leading) {
                    Text("Font Size: \(Int(settings.fontSize))pt")
                    Slider(value: $settings.fontSize, in: 18...72, step: 1)
                }

                ColorPicker("Text Color", selection: $settings.textColor)
                ColorPicker("Background Color", selection: $settings.backgroundColor)

                VStack(alignment: .leading) {
                    Text("Line Spacing: \(String(format: "%.1f", settings.lineSpacing))")
                    Slider(value: $settings.lineSpacing, in: 1.0...2.5, step: 0.1)
                }

                VStack(alignment: .leading) {
                    Text("Horizontal Margin: \(Int(settings.horizontalMargin))pt")
                    Slider(value: $settings.horizontalMargin, in: 20...100, step: 5)
                }

                Toggle("Highlight Current Line", isOn: $settings.highlightCurrentLine)
                Toggle("Mirror Mode", isOn: $settings.mirrorMode)
            }

            Section("VoiceTrack") {
                Picker("Scroll Mode", selection: $settings.scrollMode) {
                    ForEach(ScrollMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }

                if settings.scrollMode == .fixedSpeed {
                    VStack(alignment: .leading) {
                        Text("Scroll Speed: \(String(format: "%.1f", settings.fixedScrollSpeed)) lines/sec")
                        Slider(value: $settings.fixedScrollSpeed, in: 0.5...5.0, step: 0.1)
                    }
                }

                Picker("Tracking Mode", selection: $settings.trackingMode) {
                    ForEach(TrackingMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Text(settings.trackingMode.description)
                    .font(.caption)
                    .foregroundColor(.secondary)

                Picker("Script Language", selection: $settings.scriptLanguage) {
                    Text("Automatic").tag(ScriptLanguage.automatic)
                    ForEach(ScriptLanguage.allCases) { language in
                        // Each language under its own name, whatever language the app is in.
                        Text(verbatim: language.nativeName).tag(language.rawValue)
                    }
                }
                Text("The language VoiceTrack listens for. Automatic goes by the language each script is written in. Languages other than English use a separate speech download.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Toggle("Show Mic Level", isOn: $settings.showMicLevel)
            }

            Section("Microphone") {
                VStack(alignment: .leading) {
                    HStack {
                        Text("Mic Boost")
                        Spacer()
                        Text("\(String(format: "%.1f", settings.micBoost))x")
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $settings.micBoost, in: 1.0...4.0, step: 0.5)
                    Text("Increase for distant speaking. May introduce noise at high levels.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                #if os(iOS)
                Toggle("Voice Isolation", isOn: $settings.voiceIsolation)
                Text("Reduces background noise and focuses on speech.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                #endif
            }

            Section("Recording") {
                Toggle("Show Camera", isOn: $settings.showCamera)
                if settings.showCamera {
                    Picker("Camera Picture", selection: $settings.cameraMinimized) {
                        Text("Behind Text").tag(false)
                        Text("Small Window").tag(true)
                    }
                    .pickerStyle(.segmented)

                    if !settings.cameraMinimized {
                        VStack(alignment: .leading) {
                            Text("Dim Camera: \(Int((settings.cameraDimming * 100).rounded()))%")
                            Slider(value: $settings.cameraDimming, in: 0...0.85, step: 0.05)
                            Text("Lays the background colour over the picture so the text stays readable.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                Text("Showing the camera only changes what you see. Recording works with the picture behind the text, in a small window, or hidden, and never includes the script.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Picker("Camera", selection: $settings.cameraID) {
                    Text(Self.defaultCameraName).tag("")
                    ForEach(cameras) { camera in
                        Text(camera.name).tag(camera.id)
                    }
                    // A chosen camera that is unplugged stays selectable, so the choice is not lost.
                    if !settings.cameraID.isEmpty, !cameras.contains(where: { $0.id == settings.cameraID }) {
                        Text("Unavailable Camera").tag(settings.cameraID)
                    }
                }

                #if os(macOS)
                LabeledContent("Recordings") {
                    HStack {
                        Text("Movies › \(RecordingFile.folderName)")
                            .foregroundColor(.secondary)
                        Button("Show in Finder") {
                            if let folder = try? RecordingFile.directory() {
                                NSWorkspace.shared.open(folder)
                            }
                        }
                    }
                }
                #else
                LabeledContent("Recordings") {
                    Text("Saved to Photos")
                        .foregroundColor(.secondary)
                }
                #endif
            }
            .onAppear { cameras = AVCaptureBackend.availableCameras() }
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                // Cameras come and go (Continuity Camera, USB); refresh when the window is looked at.
                cameras = AVCaptureBackend.availableCameras()
            }
            #endif

            Section("About") {
                HStack {
                    Text("Version")
                    Spacer()
                    Text(appVersion)
                        .foregroundColor(.secondary)
                }
            }
        }
    }
}

#Preview {
    SettingsView()
}

