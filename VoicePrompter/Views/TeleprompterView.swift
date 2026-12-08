//
//  TeleprompterView.swift
//  VoicePrompter
//
//  Created by jclaan on 12/21/25.
//

import SwiftUI
import Combine

struct TeleprompterView: View {
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif
    @ObservedObject private var settings = AppSettings.shared
    @StateObject private var voiceTrack = VoiceTrackEngine()
    @StateObject private var recorder: CameraRecorder
    
    /// The script's Markdown, as it was when the presentation opened.
    private let content: String
    /// Names a recording made during this presentation.
    private let title: String
    /// On the Mac the teleprompter takes over the library's window; this hands it back.
    private let onClose: (() -> Void)?
    // Parsed once per language. The parser runs several regexes over the whole
    // script and this view re-renders on every mic level update.
    @State private var script: ParsedScript
    
    @State private var showingSettings = false
    @State private var isVoiceTrackActive = false
    @State private var isAutoScrolling = false
    // The clock counts only while playing, across pause and resume.
    @State private var elapsedBeforePause: TimeInterval = 0
    @State private var resumedAt: Date?
    @State private var showDebugPanel = false
    @State private var showDownloadConfirmation = false
    @State private var showModelWarning = false
    @State private var startupTask: Task<Void, Never>?
    @State private var startupID: UUID?
    /// The setup on screen only prepares the speech model; it does not go on to listen.
    @State private var isPreparingOnly = false
    @State private var recordCheckTask: Task<Void, Never>?

    init(script: Script) {
        self.init(content: script.content, title: script.title)
    }

    /// - Parameter recorder: Supplied by tests; the view otherwise makes its own.
    init(content: String, title: String = "", recorder: CameraRecorder? = nil, onClose: (() -> Void)? = nil) {
        self.content = content
        self.title = title
        self.onClose = onClose
        _recorder = StateObject(wrappedValue: recorder ?? CameraRecorder())
        _script = State(initialValue: ParsedScript(content: content,
                                                   languageSetting: AppSettings.shared.scriptLanguage))
    }

    private var paragraphs: [[WordItem]] { script.paragraphs }
    private var scriptWords: [String] { script.words }

    private var scrollMode: ScrollMode { settings.scrollMode }

    /// Controls are drawn in whichever of black or white shows on the chosen background.
    private var chrome: Color { settings.chromeColor }

    private var setupError: String? {
        if case .error(let message) = voiceTrack.state { return message }
        return nil
    }

    private var showsSetup: Bool {
        voiceTrack.state == .loadingModel || setupError != nil
    }

    /// Only VoiceTrack moves the highlight; the other modes show plain text.
    private var highlightedWordIndex: Int {
        scrollMode == .voiceTrack ? voiceTrack.currentWordIndex : -1
    }

    /// Fixed Speed is set in lines per second. Convert using the line pitch that
    /// WordFlowView produces for the current font settings.
    private var autoScrollPointsPerSecond: Double {
        let linePitch = settings.fontSize * 1.2 + 6 + settings.fontSize * settings.lineSpacing * 0.5
        return settings.fixedScrollSpeed * linePitch
    }
    
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // Background
                settings.backgroundColor
                    .ignoresSafeArea()

                // The live camera picture: behind the script, or as a small
                // window in the corner. It is one view that only moves, and it
                // stays in place (hidden) while the camera is off, so switching
                // never has to wait for the camera.
                if let session = recorder.previewSession {
                    CameraPictureView(
                        session: session,
                        cameraID: recorder.isSessionRunning ? recorder.currentCameraID : nil,
                        isVisible: settings.showCamera && recorder.isSessionRunning,
                        isMinimized: settings.cameraMinimized,
                        isRecording: recorder.isRecording,
                        dimColor: settings.backgroundColor,
                        dimming: settings.cameraDimming,
                        miniSize: cameraWindowSize(in: geometry.size),
                        containerSize: geometry.size,
                        miniPosition: UnitPoint(x: settings.cameraWindowX, y: settings.cameraWindowY),
                        onMove: { position in
                            settings.cameraWindowX = position.x
                            settings.cameraWindowY = position.y
                        },
                        onExpand: { settings.cameraMinimized = false }
                    )
                    // The small window sits on top of the script; the full picture under it.
                    .zIndex(settings.cameraMinimized ? 1 : 0)
                }
                
                if scrollMode == .fixedSpeed {
                    FixedSpeedScrollView(
                        isScrolling: isAutoScrolling,
                        pointsPerSecond: autoScrollPointsPerSecond,
                        viewportHeight: geometry.size.height,
                        onReachedEnd: { stopAutoScroll() }
                    ) {
                        scriptContent(viewportHeight: geometry.size.height)
                    }
                } else {
                    // Content with word highlighting - scrollable with per-word IDs
                    ScrollViewReader { proxy in
                        ScrollView {
                            scriptContent(viewportHeight: geometry.size.height)
                        }
                        .onChange(of: voiceTrack.currentWordIndex) { _, newIndex in
                            guard scrollMode == .voiceTrack else { return }
                            withAnimation(.easeInOut(duration: 0.3)) {
                                proxy.scrollTo("word-\(newIndex)", anchor: UnitPoint(x: 0.5, y: 0.35))
                            }
                        }
                    }
                }

                // Tracking line indicator (35% from top)
                Rectangle()
                    .fill(chrome.opacity(0.1))
                    .frame(height: 2)
                    .position(x: geometry.size.width / 2, y: geometry.size.height * 0.35)
                
                // Overlay controls
                VStack {
                    HStack {
                        // Status indicator
                        statusPill
                            // Hangs below the status, so nothing moves when recording starts.
                            .overlay(alignment: .bottomLeading) {
                                ZStack {
                                    if case .recording(let since) = recorder.status {
                                        RecordingBadge(since: since)
                                            .fixedSize()
                                    }
                                }
                                // Its top sits just under the status.
                                .alignmentGuide(.bottom) { $0[.top] - 8 }
                            }
                        
                        Spacer()
                        
                        // Debug toggle
                        if scrollMode == .voiceTrack {
                            Button {
                                showDebugPanel.toggle()
                            } label: {
                                Image(systemName: "ladybug.fill")
                                    .font(.title2)
                                    .foregroundColor(showDebugPanel ? .green : chrome.opacity(0.7))
                                    .padding(.vertical)
                                    .padding(.horizontal, 8)
                            }
                            .overlayButtonStyle()
                            .accessibilityLabel("Tracking Details")
                            .help("Show what VoiceTrack is hearing")
                        }
                        
                        // Where the camera picture goes: a small window, or behind the text
                        if settings.showCamera {
                            Button {
                                settings.cameraMinimized.toggle()
                            } label: {
                                Image(systemName: settings.cameraMinimized ? "pip.exit" : "pip.enter")
                                    .font(.title2)
                                    .foregroundColor(chrome.opacity(0.7))
                                    .padding(.vertical)
                                    .padding(.horizontal, 8)
                            }
                            .overlayButtonStyle()
                            .accessibilityLabel(settings.cameraMinimized ? "Show Camera Behind Text" : "Shrink Camera to a Small Window")
                            .accessibilityIdentifier("teleprompter.cameraSize")
                            .help(settings.cameraMinimized ? "Show the Camera Behind the Text" : "Shrink the Camera to a Small Window")
                        }

                        // Camera picture on or off. Recording does not depend on it.
                        Button {
                            settings.showCamera.toggle()
                        } label: {
                            Image(systemName: settings.showCamera ? "video.fill" : "video.slash.fill")
                                .font(.title2)
                                .foregroundColor(chrome.opacity(0.7))
                                .padding(.vertical)
                                .padding(.horizontal, 8)
                        }
                        .overlayButtonStyle()
                        .accessibilityLabel("Camera Picture")
                        .accessibilityValue(settings.showCamera ? "On" : "Off")
                        .accessibilityIdentifier("teleprompter.camera")
                        .help(settings.showCamera ? "Hide the Camera Picture" : "Show the Camera Picture")

                        // Settings button
                        Button {
                            showSettings()
                        } label: {
                            Image(systemName: "gearshape.fill")
                                .font(.title2)
                                .foregroundColor(chrome.opacity(0.7))
                                .padding(.vertical)
                                .padding(.horizontal, 8)
                        }
                        .overlayButtonStyle()
                        .accessibilityLabel("Settings")
                        .accessibilityIdentifier("teleprompter.settings")
                        .help("Settings")
                        
                        // Exit button
                        Button {
                            close()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.title2)
                                .foregroundColor(chrome.opacity(0.7))
                                .padding(.vertical)
                                .padding(.horizontal, 8)
                        }
                        .overlayButtonStyle()
                        .keyboardShortcut(.cancelAction)
                        .accessibilityLabel("Close")
                        .accessibilityIdentifier("teleprompter.close")
                        .help("Close (Esc)")
                    }
                    .padding()
                    
                    // Debug panel showing transcription and word log
                    if showDebugPanel && isVoiceTrackActive && scrollMode == .voiceTrack {
                        debugPanel
                    }
                    
                    Spacer()
                    
                    // Bottom controls
                    VStack(spacing: 16) {
                        // Elapsed time
                        HStack {
                            Spacer()
                            // Only this label follows the clock, so a running clock
                            // does not re-render the whole script ten times a second.
                            TimelineView(.periodic(from: .now, by: 0.25)) { context in
                                Text(formatTime(elapsed(at: context.date)))
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundColor(chrome.opacity(0.7))
                            }
                            .accessibilityIdentifier("teleprompter.elapsed")
                        }
                        .padding(.horizontal)

                        // Mic level (if enabled)
                        if settings.showMicLevel && scrollMode == .voiceTrack {
                            MicLevelView(level: voiceTrack.micLevel, trackColor: chrome.opacity(0.2))
                                .frame(height: 4)
                                .padding(.horizontal)
                        }
                    }
                    .padding(.bottom)
                }

                // Bottom corner controls: Mic source (left) and Play/Pause (right)
                VStack {
                    Spacer()
                    HStack {
                        // Mic source button (bottom left) - only when voice tracking is active
                        if scrollMode == .voiceTrack, isVoiceTrackActive,
                           let currentInput = voiceTrack.currentInputSource {
                            Menu {
                                ForEach(voiceTrack.availableInputSources) { source in
                                    Button {
                                        voiceTrack.setInputSource(source)
                                    } label: {
                                        Label(source.name, systemImage: source.icon)
                                        if source == currentInput {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            } label: {
                                Image(systemName: currentInput.icon)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 44, height: 44)
                                    .background(Color.blue.opacity(0.8))
                                    .clipShape(Circle())
                            }
                            #if os(macOS)
                            .menuStyle(.button)
                            .buttonStyle(.plain)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            #endif
                            .accessibilityLabel("Microphone")
                            .help("Choose a microphone")
                            .padding(.leading, 20)
                            .padding(.bottom, 30)
                        }

                        Spacer()

                        HStack(spacing: 14) {
                            // Record video and sound of the read-through
                            RecordButton(status: recorder.status) {
                                recordTapped()
                            }

                            // Play/Pause button (bottom right). Manual mode has nothing to start.
                            if scrollMode != .manual {
                                Button {
                                    togglePlayback()
                                } label: {
                                    Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundColor(.white)
                                        .frame(width: 44, height: 44)
                                        .background(isPlaying ? Color.red.opacity(0.8) : Color.green.opacity(0.8))
                                        .clipShape(Circle())
                                }
                                .overlayButtonStyle()
                                .keyboardShortcut(.space, modifiers: [])
                                .accessibilityLabel(isPlaying ? "Stop" : "Start")
                                .accessibilityIdentifier("teleprompter.playPause")
                                .help(isPlaying ? "Stop (Space)" : "Start (Space)")
                            }
                        }
                        .padding(.trailing, 20)
                        .padding(.bottom, 30)
                    }
                }

                // Where the recording went, or why there is none.
                if recorder.lastRecording != nil || recorder.savedToPhotos || recorder.errorMessage != nil {
                    VStack {
                        Spacer()
                        RecordingNotice(recorder: recorder)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 90)
                    }
                    .zIndex(2)
                    .transition(.opacity)
                }
                
                if showsSetup {
                    LoadingOverlayView(
                        service: voiceTrack.whisperService,
                        error: setupError,
                        showsOpenSettings: voiceTrack.isMicrophoneDenied,
                        onRetry: {
                            if isPreparingOnly { prepareModel() } else { beginVoiceTrack() }
                        },
                        onCancel: { stopVoiceTrack() }
                    )
                    .zIndex(3)
                }
            }
        }
        .onAppear {
            // A teleprompter is read hands-free; do not let the screen lock mid-script.
            Platform.setScreenAwake(true)
            voiceTrack.loadScript(content: content, trackingMode: settings.trackingMode,
                                  language: script.language)
            applyCameraSettings()
        }
        .onDisappear {
            shutDown()
        }
        // Settings can change while this view is up: in the sheet on iOS, in the
        // separate Settings window on the Mac. Apply each change as it happens.
        .onChange(of: settings.scrollModeRaw) { _, _ in
            applyScrollModeChange()
        }
        .onChange(of: settings.trackingModeRaw) { _, _ in
            voiceTrack.updateTrackingMode(settings.trackingMode)
        }
        .onChange(of: settings.scriptLanguage) { _, _ in
            applyScriptLanguageChange()
        }
        .onChange(of: settings.micBoost) { _, _ in
            applyAudioSettings()
        }
        .onChange(of: settings.voiceIsolation) { _, _ in
            applyAudioSettings()
        }
        .onChange(of: voiceTrack.state) { _, newState in
            // The engine can stop on its own mid-session (the microphone went
            // away, recognition kept failing). Stop the clock with it.
            if case .error = newState, isVoiceTrackActive {
                isVoiceTrackActive = false
                pauseClock()
            }
        }
        .onChange(of: settings.showCamera) { _, _ in
            applyCameraSettings()
        }
        .onChange(of: settings.cameraID) { _, _ in
            applyCameraSettings()
        }
        #if os(macOS)
        // Closing the window does not always run onDisappear; never leave the
        // microphone or camera open behind a closed window.
        .background(WindowObserver(onClose: { shutDown() }))
        #else
        .sheet(isPresented: $showingSettings) {
            SettingsView()
        }
        #endif
        .alert("Download Required", isPresented: $showDownloadConfirmation) {
            Button("Download") {
                beginVoiceTrack()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("VoiceTrack needs speech recognition files for this device (\(voiceTrack.whisperService.estimatedDownloadSize)). This enables automatic script scrolling based on your voice.\n\nSetup requires an internet connection. After setup, speech recognition works offline.")
        }
        .alert("Speech Model Not Ready", isPresented: $showModelWarning) {
            Button("Prepare Model") {
                prepareModel()
            }
            Button("Continue Anyway") {
                toggleRecording()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("VoiceTrack can’t follow your voice until the speech model is prepared (\(voiceTrack.whisperService.estimatedDownloadSize) download). Please prepare the model before you record, or continue anyway and scroll the script yourself.")
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private func scriptContent(viewportHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            // Spacer at top to allow first words to scroll to tracking position (35% from top)
            Color.clear
                .frame(height: viewportHeight * 0.35)
            
            // Word flow layout with individual IDs for scrolling
            WordFlowView(
                paragraphs: paragraphs,
                currentWordIndex: highlightedWordIndex,
                highlightEnabled: settings.highlightCurrentLine,
                fontSize: settings.fontSize,
                textColor: settings.textColor,
                highlightColor: .yellow,
                lineSpacing: settings.lineSpacing,
                isCompact: script.language.isWrittenWithoutSpaces,
                onWordTap: scrollMode == .voiceTrack ? { index in jumpToWord(index) } : nil
            )
            .equatable()
            .padding(.horizontal, settings.horizontalMargin)
            .scaleEffect(x: settings.mirrorMode ? -1 : 1)
            
            // Spacer at bottom to allow last words to scroll to tracking position
            Color.clear
                .frame(height: viewportHeight * 0.65)
        }
    }

    @ViewBuilder
    private var statusPill: some View {
        switch scrollMode {
        case .voiceTrack:
            VoiceTrackStatusView(state: voiceTrack.state)
        case .fixedSpeed:
            StatusPillView(color: isAutoScrolling ? .green : .gray,
                           text: isAutoScrolling ? String(localized: "Auto-scroll") : String(localized: "Paused"))
        case .manual:
            StatusPillView(color: .gray, text: String(localized: "Manual"))
        }
    }

    private var debugPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header
            HStack {
                Text("🐛 DEBUG")
                    .font(.caption.bold())
                    .foregroundColor(.green)
                Spacer()
                Text("\(script.language.nativeName) · Word: \(voiceTrack.currentWordIndex)/\(voiceTrack.wordCount)")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.7))
            }
            
            Divider().background(Color.white.opacity(0.3))
            
            // Last heard
            VStack(alignment: .leading, spacing: 2) {
                Text("🎤 Last heard:")
                    .font(.caption2.bold())
                    .foregroundColor(.yellow)
                
                Text(voiceTrack.lastTranscription.isEmpty ? String(localized: "(listening…)") : "\"\(voiceTrack.lastTranscription)\"")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.white)
                    .lineLimit(2)
            }
            
            // Current script word
            if voiceTrack.currentWordIndex < scriptWords.count {
                VStack(alignment: .leading, spacing: 2) {
                    Text("📍 Current word in script:")
                        .font(.caption2.bold())
                        .foregroundColor(.cyan)
                    
                    let startIdx = max(0, voiceTrack.currentWordIndex - 2)
                    let endIdx = min(scriptWords.count, voiceTrack.currentWordIndex + 5)
                    let contextWords = scriptWords[startIdx..<endIdx]
                    let highlightPos = voiceTrack.currentWordIndex - startIdx
                    
                    HStack(spacing: 4) {
                        ForEach(Array(contextWords.enumerated()), id: \.offset) { idx, word in
                            Text(word == "\n" ? "⏎" : (word.isEmpty ? "·" : word))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(idx == highlightPos ? .black : .white.opacity(0.7))
                                .padding(.horizontal, idx == highlightPos ? 4 : 0)
                                .background(idx == highlightPos ? Color.yellow : Color.clear)
                                .cornerRadius(2)
                        }
                    }
                }
            }
            
            // Match debug info
            if !voiceTrack.lastMatchDebug.isEmpty {
                Divider().background(Color.white.opacity(0.3))
                
                Text("🔍 Match Info:")
                    .font(.caption2.bold())
                    .foregroundColor(.orange)
                
                Text(voiceTrack.lastMatchDebug)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.white.opacity(0.8))
                    .lineLimit(4)
            }
            
            // Recent transcriptions log
            if !voiceTrack.transcriptionLog.isEmpty {
                Divider().background(Color.white.opacity(0.3))
                
                Text("📝 Recent (\(voiceTrack.transcriptionLog.count)):")
                    .font(.caption2.bold())
                    .foregroundColor(.purple)
                
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(voiceTrack.transcriptionLog.prefix(5)) { entry in
                            HStack(alignment: .top, spacing: 4) {
                                Text(entry.matchedIndex != nil ? "✅" : "❌")
                                    .font(.caption2)
                                
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(entry.wordsHeard.joined(separator: " "))
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.9))
                                        .lineLimit(1)
                                    
                                    if let idx = entry.matchedIndex {
                                        Text("→ word #\(idx)")
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundColor(.green.opacity(0.8))
                                    }
                                }
                                
                                Spacer()
                            }
                        }
                    }
                }
                .frame(maxHeight: 100)
            }
        }
        .padding()
        .background(Color.black.opacity(0.85))
        .cornerRadius(12)
        .padding(.horizontal)
    }

    // MARK: - Playback

    private var isPlaying: Bool {
        scrollMode == .fixedSpeed ? isAutoScrolling : isVoiceTrackActive
    }

    private func togglePlayback() {
        switch scrollMode {
        case .voiceTrack:
            if isVoiceTrackActive {
                stopVoiceTrack()
            } else {
                startVoiceTrack()
            }
        case .fixedSpeed:
            if isAutoScrolling {
                stopAutoScroll()
            } else {
                startAutoScroll()
            }
        case .manual:
            break
        }
    }

    private func startAutoScroll() {
        isAutoScrolling = true
        startClock()
    }

    private func stopAutoScroll() {
        guard isAutoScrolling else { return }
        isAutoScrolling = false
        pauseClock()
    }

    private func showSettings() {
        #if os(macOS)
        openSettings()
        #else
        showingSettings = true
        #endif
    }

    private func close() {
        shutDown()
        #if os(macOS)
        onClose?()
        #else
        dismiss()
        #endif
    }

    private func shutDown() {
        Platform.setScreenAwake(false)
        stopVoiceTrack()
        stopAutoScroll()
        // Finishes a recording in progress and turns the camera off.
        recorder.shutDown()
    }

    /// Moving the picture between the background and the small window is not
    /// a camera change; only showing or hiding it, or picking another camera, is.
    private func applyCameraSettings() {
        recorder.setPreview(settings.showCamera,
                            cameraID: settings.cameraID.isEmpty ? nil : settings.cameraID)
    }

    /// The small camera window: wide on the Mac and in landscape, tall in portrait.
    private func cameraWindowSize(in size: CGSize) -> CGSize {
        #if os(macOS)
        CGSize(width: 220, height: 124)
        #else
        size.height > size.width ? CGSize(width: 100, height: 178) : CGSize(width: 178, height: 100)
        #endif
    }

    /// Tapping a word re-syncs VoiceTrack there. Tapping the first word also
    /// restarts the clock.
    private func jumpToWord(_ index: Int) {
        voiceTrack.jump(toWord: index)
        if index == 0 {
            elapsedBeforePause = 0
            if resumedAt != nil { resumedAt = Date() }
        }
    }
    
    // MARK: - Recording

    /// A take recorded before the speech model is on the device would have no
    /// voice tracking, so starting one in VoiceTrack mode asks first. Stopping
    /// never asks.
    private func recordTapped() {
        guard RecordPreflight.shouldCheckModel(recorderStatus: recorder.status,
                                               scrollMode: scrollMode,
                                               voiceTrackState: voiceTrack.state) else {
            toggleRecording()
            return
        }
        guard recordCheckTask == nil else { return }
        // Checking the cached model reads files; keep that off the main thread.
        recordCheckTask = Task {
            let needsDownload = await voiceTrack.whisperService.needsDownload()
            recordCheckTask = nil
            guard !Task.isCancelled else { return }
            if needsDownload {
                showModelWarning = true
            } else {
                toggleRecording()
            }
        }
    }

    private func toggleRecording() {
        recorder.toggleRecording(title: title, microphoneID: voiceTrack.currentInputSource?.id)
    }

    /// Downloads and loads the speech model and stops there, ready for a take.
    private func prepareModel() {
        guard startupTask == nil else { return }
        let id = UUID()
        startupID = id
        isPreparingOnly = true
        startupTask = Task {
            defer {
                if startupID == id { startupTask = nil; startupID = nil }
            }
            // The engine publishes a failure; the setup screen shows it.
            try? await voiceTrack.prepareModel()
        }
    }

    private func startVoiceTrack() {
        guard startupTask == nil else { return }
        // Checking the cached model parses the tokenizer file; keep that off the main thread.
        let id = UUID()
        startupID = id
        startupTask = Task {
            let needsDownload = await voiceTrack.whisperService.needsDownload()
            // A stop while this was checking has already moved on; leave its state alone.
            guard startupID == id, !Task.isCancelled else { return }
            startupTask = nil
            startupID = nil
            if needsDownload {
                showDownloadConfirmation = true
            } else {
                beginVoiceTrack()
            }
        }
    }

    private func beginVoiceTrack() {
        guard startupTask == nil else { return }
        let id = UUID()
        startupID = id
        isPreparingOnly = false
        startupTask = Task {
            defer {
                if startupID == id { startupTask = nil; startupID = nil }
            }
            do {
                applyAudioSettings()
                try await voiceTrack.start()
                try Task.checkCancellation()
                guard startupID == id else { return }
                isVoiceTrackActive = true
                startClock()
            } catch {
                // The engine publishes startup errors, including microphone failures.
                guard startupID == id else { return }
                isVoiceTrackActive = false
                pauseClock()
            }
        }
    }

    private func stopVoiceTrack() {
        recordCheckTask?.cancel()
        recordCheckTask = nil
        startupTask?.cancel()
        startupTask = nil
        startupID = nil
        voiceTrack.stop()
        isVoiceTrackActive = false
        pauseClock()
    }

    /// Leaving a scroll mode stops whatever that mode had running.
    private func applyScrollModeChange() {
        if scrollMode != .voiceTrack, voiceTrack.state != .idle || isVoiceTrackActive {
            stopVoiceTrack()
        }
        if scrollMode != .fixedSpeed {
            stopAutoScroll()
        }
    }

    /// Another language cuts the script into different words and may need the
    /// other speech model, so tracking starts over from the top.
    private func applyScriptLanguageChange() {
        let parsed = ParsedScript(content: content, languageSetting: settings.scriptLanguage)
        guard parsed.language != script.language else { return }
        stopVoiceTrack()
        script = parsed
        voiceTrack.loadScript(content: content, trackingMode: settings.trackingMode, language: parsed.language)
    }

    private func applyAudioSettings() {
        voiceTrack.configureAudio(micBoost: Float(settings.micBoost), voiceIsolation: settings.voiceIsolation)
    }

    /// Starting a clock that is already running keeps the time it has counted.
    private func startClock() {
        guard resumedAt == nil else { return }
        resumedAt = Date()
    }

    private func pauseClock() {
        if let resumedAt {
            elapsedBeforePause += Date().timeIntervalSince(resumedAt)
        }
        resumedAt = nil
    }

    private func elapsed(at date: Date) -> TimeInterval {
        elapsedBeforePause + max(0, resumedAt.map { date.timeIntervalSince($0) } ?? 0)
    }

    private func formatTime(_ time: TimeInterval) -> String {
        let minutes = Int(time) / 60
        let seconds = Int(time) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// A script cut into the words shown on screen and the tokens speech is
/// matched against, for the language it is followed in.
struct ParsedScript {
    let language: ScriptLanguage
    let paragraphs: [[WordItem]]
    let words: [String]

    init(content: String, languageSetting: String) {
        let plainText = MarkdownParser.extractPlainText(from: content)
        let language = ScriptLanguage.resolve(setting: languageSetting, text: plainText)
        let units = MarkdownParser.units(in: plainText, language: language)
        self.language = language
        paragraphs = WordFlowView.paragraphs(from: units.map(\.display))
        words = units.map(\.token)
    }
}

/// Scrolls its content upward at a constant rate for Fixed Speed mode. Dragging
/// moves the script by hand; the play button pauses and resumes.
struct FixedSpeedScrollView<Content: View>: View {
    let isScrolling: Bool
    let pointsPerSecond: Double
    let viewportHeight: CGFloat
    var onReachedEnd: () -> Void = {}
    @ViewBuilder let content: () -> Content

    @State private var offset: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var lastTick: Date?
    @State private var dragStartOffset: CGFloat?
    // Kept in state: as a plain property the timer was thrown away and rebuilt
    // every time the parent view updated.
    @State private var ticker = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()

    private var maxOffset: CGFloat { max(0, contentHeight - viewportHeight) }

    var body: some View {
        // The script is an overlay so this view stays the size of the screen.
        // Laid out directly, the full-height script stretched the whole
        // teleprompter with it and pushed the play button off the bottom.
        Color.clear
            .overlay(alignment: .top) {
                content()
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                    .offset(y: -offset)
            }
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture()
                    .onChanged { value in
                        if dragStartOffset == nil { dragStartOffset = offset }
                        offset = clamp((dragStartOffset ?? 0) - value.translation.height)
                    }
                    .onEnded { _ in dragStartOffset = nil }
            )
            #if os(macOS)
            // There is no scroll view here, so the wheel and trackpad are read directly.
            .background(ScrollWheelReader { delta in offset = clamp(offset - delta) })
            #endif
            .onReceive(ticker) { now in
                guard isScrolling else {
                    lastTick = nil
                    return
                }
                defer { lastTick = now }
                guard let last = lastTick else { return }
                offset = clamp(offset + CGFloat(pointsPerSecond * now.timeIntervalSince(last)))
                // Nothing left to scroll: hand control back instead of "playing" a still page.
                if maxOffset > 0, offset >= maxOffset { onReachedEnd() }
            }
    }

    private func clamp(_ value: CGFloat) -> CGFloat {
        min(max(0, value), maxOffset)
    }
}

struct StatusPillView: View {
    let color: Color
    let text: String
    var showsSpinner = false

    var body: some View {
        HStack(spacing: 8) {
            if showsSpinner {
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                    .scaleEffect(0.7)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 12, height: 12)
            }
            
            Text(text)
                .font(.caption)
                .foregroundColor(.white.opacity(0.9))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // Dark enough to carry the white label on a light background too.
        .background(Color.black.opacity(0.6))
        .cornerRadius(20)
    }
}

struct VoiceTrackStatusView: View {
    let state: VoiceTrackState
    
    var body: some View {
        StatusPillView(color: statusColor, text: statusText, showsSpinner: state == .loadingModel)
    }
    
    private var statusColor: Color {
        switch state {
        case .idle:
            return .gray
        case .loadingModel:
            return .blue
        case .listening:
            return .yellow
        case .matched:
            return .green
        case .paused:
            return .orange
        case .interrupted:
            return .orange
        case .error:
            return .red
        }
    }
    
    private var statusText: String {
        switch state {
        case .idle:
            return String(localized: "Idle")
        case .loadingModel:
            return String(localized: "Loading…")
        case .listening:
            return String(localized: "Listening")
        case .matched:
            return String(localized: "Tracking")
        case .paused:
            return String(localized: "Off-script")
        case .interrupted:
            return String(localized: "Interrupted")
        case .error(let message):
            return String(localized: "Error: \(message)")
        }
    }
}

// Download percentages come from the downloader. Core ML preparation has no
// reliable percentage, so it uses an indeterminate indicator and a cancel button.
struct LoadingOverlayView: View {
    @ObservedObject var service: WhisperService
    let error: String?
    var showsOpenSettings = false
    let onRetry: () -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.9).ignoresSafeArea()
            VStack(spacing: 20) {
                if let error {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.orange)
                    Text("Couldn’t Start VoiceTrack")
                        .font(.title2.bold())
                    Text(error)
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                    if showsOpenSettings {
                        // Retrying cannot grant a permission; send the user to Settings.
                        Button("Open Settings") {
                            Platform.openMicrophoneSettings()
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("Try Again", action: onRetry)
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    if service.isDownloading {
                        ProgressView(value: service.downloadProgress)
                            .tint(.green)
                        Text("\(Int(service.downloadProgress * 100))%")
                            .monospacedDigit()
                    } else {
                        ProgressView().tint(.white).scaleEffect(1.5)
                            .padding(.vertical, 10)
                    }
                    Text(service.isLoading ? service.loadingStatus : String(localized: "Starting microphone…"))
                        .font(.title3.bold())
                        .multilineTextAlignment(.center)
                    if service.isLoading && !service.loadingSubtitle.isEmpty {
                        Text(service.loadingSubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                            .multilineTextAlignment(.center)
                    }
                }
                Button(error == nil ? "Cancel" : "Close", action: onCancel)
                    .buttonStyle(.bordered)
            }
            .foregroundStyle(.white)
            .padding(28)
            .frame(maxWidth: 420)
            .background(Color.gray.opacity(0.2), in: RoundedRectangle(cornerRadius: 20))
            .padding(20)
        }
    }
}

/// One display word and its index, shared by the display and the matcher.
struct WordItem: Identifiable, Equatable {
    let index: Int
    let word: String
    var id: Int { index }
}

// Word flow layout - displays words with proper horizontal wrapping and paragraph breaks.
// Equatable so SwiftUI skips re-evaluating it when only the mic level changed.
struct WordFlowView: View, Equatable {
    let paragraphs: [[WordItem]]
    let currentWordIndex: Int
    let highlightEnabled: Bool
    let fontSize: Double
    let textColor: Color
    let highlightColor: Color
    let lineSpacing: Double
    /// Japanese and Chinese are set without gaps between the units.
    var isCompact = false
    let onWordTap: ((Int) -> Void)?

    static func == (lhs: WordFlowView, rhs: WordFlowView) -> Bool {
        lhs.paragraphs == rhs.paragraphs &&
        lhs.currentWordIndex == rhs.currentWordIndex &&
        lhs.highlightEnabled == rhs.highlightEnabled &&
        lhs.fontSize == rhs.fontSize &&
        lhs.textColor == rhs.textColor &&
        lhs.highlightColor == rhs.highlightColor &&
        lhs.lineSpacing == rhs.lineSpacing &&
        lhs.isCompact == rhs.isCompact &&
        (lhs.onWordTap == nil) == (rhs.onWordTap == nil)
    }
    
    /// Group display words from `MarkdownParser.splitForDisplay` into paragraphs
    /// (separated by "\n" markers), keeping each word's index.
    static func paragraphs(from displayWords: [String]) -> [[WordItem]] {
        var result: [[WordItem]] = []
        var currentParagraph: [WordItem] = []
        
        for (index, word) in displayWords.enumerated() {
            if word == "\n" {
                if !currentParagraph.isEmpty {
                    result.append(currentParagraph)
                    currentParagraph = []
                }
                // Add an empty entry for the line break to maintain index
                result.append([WordItem(index: index, word: "\n")])
            } else {
                currentParagraph.append(WordItem(index: index, word: word))
            }
        }
        
        // Don't forget the last paragraph
        if !currentParagraph.isEmpty {
            result.append(currentParagraph)
        }
        
        return result
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: fontSize * 0.4) {
            ForEach(Array(paragraphs.enumerated()), id: \.offset) { paraIndex, paragraph in
                if paragraph.count == 1 && paragraph[0].word == "\n" {
                    // This is a line break - add spacing
                    Color.clear
                        .frame(height: fontSize * 0.3)
                        .id("word-\(paragraph[0].index)")
                } else {
                    // Regular paragraph with flowing words
                    FlowLayout(horizontalSpacing: isCompact ? 0 : 8, verticalSpacing: fontSize * lineSpacing * 0.5) {
                        ForEach(paragraph) { item in
                            WordView(
                                word: item.word,
                                isHighlighted: highlightEnabled && item.index == currentWordIndex,
                                isPast: item.index < currentWordIndex,
                                fontSize: fontSize,
                                textColor: textColor,
                                highlightColor: highlightColor,
                                horizontalPadding: isCompact ? 1 : 6
                            )
                            .id("word-\(item.index)")
                            .onTapGesture { onWordTap?(item.index) }
                        }
                    }
                }
            }
        }
    }
}

// Individual word view with CONSISTENT sizing (no size change on highlight)
struct WordView: View {
    let word: String
    let isHighlighted: Bool
    let isPast: Bool
    let fontSize: Double
    let textColor: Color
    let highlightColor: Color
    var horizontalPadding: CGFloat = 6
    
    var body: some View {
        Text(word)
            .font(.system(size: fontSize, weight: .medium))
            .foregroundColor(wordColor)
            // Use fixed padding for ALL words to prevent size changes
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 3)
            .background(isHighlighted ? highlightColor : Color.clear)
            .cornerRadius(4)
    }
    
    private var wordColor: Color {
        if isHighlighted {
            return .black
        } else if isPast {
            return textColor.opacity(0.5)
        } else {
            return textColor
        }
    }
}

// Proper flow layout using Layout protocol. Subview sizes are measured once per
// layout pass and shared between sizing and placement.
struct FlowLayout: Layout {
    var horizontalSpacing: CGFloat
    var verticalSpacing: CGFloat

    struct Cache {
        var sizes: [CGSize]
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(sizes: subviews.map { $0.sizeThatFits(.unspecified) })
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.sizes = subviews.map { $0.sizeThatFits(.unspecified) }
    }
    
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let containerWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxWidth: CGFloat = 0
        
        for size in cache.sizes {
            // Wrap to next line if needed
            if currentX + size.width > containerWidth && currentX > 0 {
                currentY += lineHeight + verticalSpacing
                currentX = 0
                lineHeight = 0
            }
            
            lineHeight = max(lineHeight, size.height)
            currentX += size.width + horizontalSpacing
            maxWidth = max(maxWidth, currentX - horizontalSpacing)
        }
        
        return CGSize(width: maxWidth, height: currentY + lineHeight)
    }
    
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let containerWidth = bounds.width
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        
        for (subview, size) in zip(subviews, cache.sizes) {
            // Wrap to next line if needed
            if currentX + size.width > containerWidth && currentX > 0 {
                currentY += lineHeight + verticalSpacing
                currentX = 0
                lineHeight = 0
            }
            
            subview.place(
                at: CGPoint(x: bounds.minX + currentX, y: bounds.minY + currentY),
                proposal: ProposedViewSize(size)
            )
            
            lineHeight = max(lineHeight, size.height)
            currentX += size.width + horizontalSpacing
        }
    }
}

struct MicLevelView: View {
    let level: Float
    var trackColor = Color.white.opacity(0.2)
    
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(trackColor)
                
                Rectangle()
                    .fill(Color.green)
                    .frame(width: geometry.size.width * CGFloat(level))
            }
        }
        .cornerRadius(2)
    }
}

#Preview {
    TeleprompterView(script: Script(title: "Test", content: "# Hello\n\nThis is a test script with some words to demonstrate the voice tracking feature."))
}
