//
//  TeleprompterView.swift
//  VoicePrompter
//
//  Created by jclaan on 12/21/25.
//

import SwiftUI
import Combine
import UIKit

struct TeleprompterView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var settings = AppSettings()
    @StateObject private var voiceTrack = VoiceTrackEngine()
    
    let script: Script
    // Parsed once. The parser runs several regexes over the whole script and this
    // view re-renders on every mic level update.
    private let paragraphs: [[WordItem]]
    private let scriptWords: [String]
    
    @State private var showingSettings = false
    @State private var isVoiceTrackActive = false
    @State private var isAutoScrolling = false
    // The clock counts only while playing, across pause and resume.
    @State private var elapsedBeforePause: TimeInterval = 0
    @State private var resumedAt: Date?
    @State private var elapsedTime: TimeInterval = 0
    @State private var timer: Timer?
    @State private var showDebugPanel = false
    @State private var showDownloadConfirmation = false
    @State private var startupTask: Task<Void, Never>?
    @State private var startupID: UUID?

    init(script: Script) {
        self.script = script
        let plainText = MarkdownParser.extractPlainText(from: script.content)
        paragraphs = WordFlowView.paragraphs(from: MarkdownParser.splitForDisplay(plainText))
        scriptWords = MarkdownParser.tokenize(plainText)
    }

    private var scrollMode: ScrollMode { settings.scrollMode }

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
                
                if scrollMode == .fixedSpeed {
                    FixedSpeedScrollView(
                        isScrolling: isAutoScrolling,
                        pointsPerSecond: autoScrollPointsPerSecond,
                        viewportHeight: geometry.size.height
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
                    .fill(Color.white.opacity(0.1))
                    .frame(height: 2)
                    .position(x: geometry.size.width / 2, y: geometry.size.height * 0.35)
                
                // Overlay controls
                VStack {
                    HStack {
                        // Status indicator
                        statusPill
                        
                        Spacer()
                        
                        // Debug toggle
                        if scrollMode == .voiceTrack {
                            Button {
                                showDebugPanel.toggle()
                            } label: {
                                Image(systemName: "ladybug.fill")
                                    .font(.title2)
                                    .foregroundColor(showDebugPanel ? .green : .white.opacity(0.7))
                                    .padding()
                            }
                        }
                        
                        // Settings button
                        Button {
                            showingSettings = true
                        } label: {
                            Image(systemName: "gearshape.fill")
                                .font(.title2)
                                .foregroundColor(.white.opacity(0.7))
                                .padding()
                        }
                        
                        // Exit button
                        Button {
                            stopVoiceTrack()
                            dismiss()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.title2)
                                .foregroundColor(.white.opacity(0.7))
                                .padding()
                        }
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
                            Text(formatTime(elapsedTime))
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.7))
                        }
                        .padding(.horizontal)

                        // Mic level (if enabled)
                        if settings.showMicLevel && scrollMode == .voiceTrack {
                            MicLevelView(level: voiceTrack.micLevel)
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
                            .padding(.leading, 20)
                            .padding(.bottom, 30)
                        }

                        Spacer()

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
                            .padding(.trailing, 20)
                            .padding(.bottom, 30)
                        }
                    }
                }
                
                if showsSetup {
                    LoadingOverlayView(
                        service: voiceTrack.whisperService,
                        error: setupError,
                        showsOpenSettings: voiceTrack.isMicrophoneDenied,
                        onRetry: { beginVoiceTrack() },
                        onCancel: { stopVoiceTrack() }
                    )
                }
            }
        }
        .onAppear {
            // A teleprompter is read hands-free; do not let the screen lock mid-script.
            UIApplication.shared.isIdleTimerDisabled = true
            voiceTrack.loadScript(content: script.content, trackingMode: settings.trackingMode)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            stopVoiceTrack()
            stopAutoScroll()
        }
        .sheet(isPresented: $showingSettings, onDismiss: applySettingsChanges) {
            SettingsView()
        }
        .alert("Download Required", isPresented: $showDownloadConfirmation) {
            Button("Download") {
                beginVoiceTrack()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("VoiceTrack needs speech recognition files for this device (\(voiceTrack.whisperService.estimatedDownloadSize)). This enables automatic script scrolling based on your voice.\n\nSetup requires an internet connection. After setup, speech recognition works offline.")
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
                           text: isAutoScrolling ? "Auto-scroll" : "Paused")
        case .manual:
            StatusPillView(color: .gray, text: "Manual")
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
                Text("Word: \(voiceTrack.currentWordIndex)/\(voiceTrack.wordCount)")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.7))
            }
            
            Divider().background(Color.white.opacity(0.3))
            
            // Last heard
            VStack(alignment: .leading, spacing: 2) {
                Text("🎤 Last heard:")
                    .font(.caption2.bold())
                    .foregroundColor(.yellow)
                
                Text(voiceTrack.lastTranscription.isEmpty ? "(listening...)" : "\"\(voiceTrack.lastTranscription)\"")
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
        startTimer()
    }

    private func stopAutoScroll() {
        guard isAutoScrolling else { return }
        isAutoScrolling = false
        pauseTimer()
    }

    /// Tapping a word re-syncs VoiceTrack there. Tapping the first word also
    /// restarts the clock.
    private func jumpToWord(_ index: Int) {
        voiceTrack.jump(toWord: index)
        if index == 0 {
            elapsedBeforePause = 0
            elapsedTime = 0
            if timer != nil { resumedAt = Date() }
        }
    }
    
    private func startVoiceTrack() {
        guard startupTask == nil else { return }
        // Checking the cached model parses the tokenizer file; keep that off the main thread.
        startupTask = Task {
            let needsDownload = await voiceTrack.whisperService.needsDownload()
            startupTask = nil
            guard !Task.isCancelled else { return }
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
        startupTask = Task {
            defer {
                if startupID == id { startupTask = nil; startupID = nil }
            }
            do {
                voiceTrack.configureAudio(micBoost: Float(settings.micBoost), voiceIsolation: settings.voiceIsolation)
                try await voiceTrack.start()
                try Task.checkCancellation()
                guard startupID == id else { return }
                isVoiceTrackActive = true
                startTimer()
            } catch {
                // The engine publishes startup errors, including microphone failures.
                guard startupID == id else { return }
                isVoiceTrackActive = false
                pauseTimer()
            }
        }
    }

    private func stopVoiceTrack() {
        startupTask?.cancel()
        startupTask = nil
        startupID = nil
        voiceTrack.stop()
        isVoiceTrackActive = false
        pauseTimer()
    }

    /// Settings edited in the sheet take effect without reopening the script.
    private func applySettingsChanges() {
        voiceTrack.updateTrackingMode(settings.trackingMode)
        if scrollMode != .voiceTrack, voiceTrack.state != .idle || isVoiceTrackActive {
            stopVoiceTrack()
        }
        if scrollMode != .fixedSpeed {
            stopAutoScroll()
        }
    }

    private func startTimer() {
        timer?.invalidate()
        resumedAt = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            if let resumedAt { elapsedTime = elapsedBeforePause + Date().timeIntervalSince(resumedAt) }
        }
    }

    private func pauseTimer() {
        timer?.invalidate()
        timer = nil
        if let resumedAt {
            elapsedBeforePause += Date().timeIntervalSince(resumedAt)
        }
        resumedAt = nil
        elapsedTime = elapsedBeforePause
    }

    private func formatTime(_ time: TimeInterval) -> String {
        let minutes = Int(time) / 60
        let seconds = Int(time) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Scrolls its content upward at a constant rate for Fixed Speed mode. Dragging
/// moves the script by hand; the play button pauses and resumes.
struct FixedSpeedScrollView<Content: View>: View {
    let isScrolling: Bool
    let pointsPerSecond: Double
    let viewportHeight: CGFloat
    @ViewBuilder let content: () -> Content

    @State private var offset: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var lastTick: Date?
    @State private var dragStartOffset: CGFloat?
    private let ticker = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()

    private var maxOffset: CGFloat { max(0, contentHeight - viewportHeight) }

    var body: some View {
        content()
            .background(
                GeometryReader { geometry in
                    Color.clear.preference(key: ContentHeightPreferenceKey.self, value: geometry.size.height)
                }
            )
            .onPreferenceChange(ContentHeightPreferenceKey.self) { contentHeight = $0 }
            .offset(y: -offset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
            .onReceive(ticker) { now in
                guard isScrolling else {
                    lastTick = nil
                    return
                }
                defer { lastTick = now }
                guard let last = lastTick else { return }
                offset = clamp(offset + CGFloat(pointsPerSecond * now.timeIntervalSince(last)))
            }
    }

    private func clamp(_ value: CGFloat) -> CGFloat {
        min(max(0, value), maxOffset)
    }
}

nonisolated private struct ContentHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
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
        .background(Color.black.opacity(0.3))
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
            return "Idle"
        case .loadingModel:
            return "Loading..."
        case .listening:
            return "Listening"
        case .matched:
            return "Tracking"
        case .paused:
            return "Off-script"
        case .interrupted:
            return "Interrupted"
        case .error(let message):
            return "Error: \(message)"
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
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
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
                    Text(service.isLoading ? service.loadingStatus : "Starting microphone…")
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
    let onWordTap: ((Int) -> Void)?

    static func == (lhs: WordFlowView, rhs: WordFlowView) -> Bool {
        lhs.paragraphs == rhs.paragraphs &&
        lhs.currentWordIndex == rhs.currentWordIndex &&
        lhs.highlightEnabled == rhs.highlightEnabled &&
        lhs.fontSize == rhs.fontSize &&
        lhs.textColor == rhs.textColor &&
        lhs.highlightColor == rhs.highlightColor &&
        lhs.lineSpacing == rhs.lineSpacing &&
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
                    FlowLayout(horizontalSpacing: 8, verticalSpacing: fontSize * lineSpacing * 0.5) {
                        ForEach(paragraph) { item in
                            WordView(
                                word: item.word,
                                isHighlighted: highlightEnabled && item.index == currentWordIndex,
                                isPast: item.index < currentWordIndex,
                                fontSize: fontSize,
                                textColor: textColor,
                                highlightColor: highlightColor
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
    
    var body: some View {
        Text(word)
            .font(.system(size: fontSize, weight: .medium))
            .foregroundColor(wordColor)
            // Use fixed padding for ALL words to prevent size changes
            .padding(.horizontal, 6)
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
    
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.white.opacity(0.2))
                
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
