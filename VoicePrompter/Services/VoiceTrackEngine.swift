//
//  VoiceTrackEngine.swift
//  VoicePrompter
//
//  Created by jclaan on 12/21/25.
//

import Foundation
import Combine

enum VoiceTrackState: Equatable {
    case idle
    case loadingModel
    case listening
    case matched
    case paused
    case interrupted
    case error(String)
}

struct TranscriptionLogEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let text: String
    let matchedIndex: Int?
    let wordsHeard: [String]
}

@MainActor
class VoiceTrackEngine: ObservableObject {
    @Published var state: VoiceTrackState = .idle
    @Published var currentWordIndex: Int = 0
    @Published var micLevel: Float = 0.0
    @Published var lastTranscription: String = ""
    @Published var isModelReady: Bool = false
    @Published var transcriptionLog: [TranscriptionLogEntry] = []
    @Published var lastMatchDebug: String = ""
    @Published var currentInputSource: AudioInputSource?
    @Published var availableInputSources: [AudioInputSource] = []
    /// True when the last startup failed because microphone access is denied,
    /// so the UI can offer the Settings app instead of a retry that cannot succeed.
    @Published private(set) var isMicrophoneDenied = false

    private let audioCapture: any AudioCapturing
    let whisperService: WhisperService
    private let textMatcher = TextMatcher()
    
    private var audioBuffer: Data = Data()
    private var transcriptionTask: Task<Void, Never>?
    private var isRunning = false
    private var startupTask: Task<Void, Error>?
    /// Set while `prepareModel()` is running. A start or stop in the meantime
    /// clears it and takes over the status.
    private var preparationID: UUID?
    /// Bumped whenever capture stops so a transcription that finishes late
    /// cannot touch a newer session.
    private var sessionGeneration = 0
    private var consecutiveMisses = 0
    private var consecutiveErrors = 0
    /// The language the script is in, and so the one to listen for.
    private(set) var language: ScriptLanguage = .english
    
    // Audio goes to Whisper in short windows with a little overlap. A new window
    // waits for the running transcription instead of cancelling it: cancelling
    // threw away every result on devices where inference takes longer than one
    // window, which made VoiceTrack look dead on older phones.
    private let chunkDuration: TimeInterval = 1.5
    private let overlapDuration: TimeInterval = 0.45
    /// If inference falls behind, keep only the newest audio so matches stay
    /// near what is being said now instead of drifting further behind.
    private let maxBacklogDuration: TimeInterval = 3.0
    private let sampleRate: Double = 16000.0
    private let bytesPerSample = MemoryLayout<Float32>.size
    private let maxLogEntries = 20
    private let missesBeforePause = 2
    private let errorsBeforeStop = 3

    /// Phrases Whisper tends to invent for near-silent audio. A window that is
    /// nothing but one of these is ignored rather than matched or counted as a miss.
    private static let hallucinationPhrases: [ScriptLanguage: [String]] = [
        .english: [
            "thank you", "thanks", "thank you for watching", "thanks for watching",
            "thanks for listening", "thank you for listening", "please subscribe",
            "subscribe", "like and subscribe", "you", "bye", "the end", "see you next time",
        ],
        .spanish: [
            "gracias", "muchas gracias", "gracias por ver el vídeo", "gracias por ver",
            "subtítulos realizados por la comunidad de Amara.org", "suscríbete",
            "suscríbete al canal", "hasta la próxima", "adiós",
        ],
        .french: [
            "merci", "merci beaucoup", "merci d'avoir regardé cette vidéo", "merci d'avoir regardé",
            "sous-titres réalisés par la communauté d'Amara.org", "sous-titrage Société Radio-Canada",
            "abonnez-vous", "à bientôt", "au revoir",
        ],
        .german: [
            "danke", "vielen dank", "vielen dank fürs zuschauen", "danke fürs zuschauen",
            "Untertitel der Amara.org-Community", "Untertitel im Auftrag des ZDF für funk",
            "bis zum nächsten mal", "tschüss",
        ],
        .japanese: [
            "ご視聴ありがとうございました", "ありがとうございました", "ありがとうございます",
            "最後までご視聴いただきありがとうございます", "チャンネル登録をお願いいたします",
            "チャンネル登録お願いします", "おやすみなさい",
        ],
        .korean: [
            "감사합니다", "시청해주셔서 감사합니다", "시청해 주셔서 감사합니다",
            "구독과 좋아요 부탁드립니다", "다음 영상에서 만나요", "안녕히 계세요",
        ],
        .chinese: [
            "谢谢", "谢谢大家", "谢谢观看", "感谢观看", "谢谢收看", "字幕由Amara.org社区提供",
            "请不吝点赞 订阅 转发 打赏支持明镜与点点栏目", "请订阅", "再见",
        ],
    ]

    /// The phrases as the matcher sees them, worked out once per language.
    private static var hallucinationTokens: [ScriptLanguage: Set<String>] = [:]

    static func isLikelyHallucination(_ words: [String], language: ScriptLanguage = .english) -> Bool {
        let known: Set<String>
        if let cached = hallucinationTokens[language] {
            known = cached
        } else {
            known = Set((hallucinationPhrases[language] ?? []).map {
                MarkdownParser.tokenizeTranscription($0, language: language).joined(separator: " ")
            })
            hallucinationTokens[language] = known
        }
        return known.contains(words.joined(separator: " "))
    }

    private var chunkBytes: Int { Int(chunkDuration * sampleRate) * bytesPerSample }
    private var overlapBytes: Int { Int(overlapDuration * sampleRate) * bytesPerSample }
    private var maxBufferBytes: Int { Int(maxBacklogDuration * sampleRate) * bytesPerSample }
    
    convenience init() {
        self.init(whisperService: .shared, audioCapture: AudioCaptureService())
    }

    init(whisperService: WhisperService, audioCapture: any AudioCapturing) {
        self.whisperService = whisperService
        self.audioCapture = audioCapture
        audioCapture.onAudioBuffer = { [weak self] data in
            Task { @MainActor [weak self] in
                self?.handleAudioBuffer(data)
            }
        }
        
        audioCapture.onMicLevel = { [weak self] level in
            Task { @MainActor [weak self] in
                self?.micLevel = level
            }
        }

        audioCapture.onInterruption = { [weak self] event in
            self?.handleInterruption(event)
        }

        audioCapture.onRouteChange = { [weak self] in
            self?.refreshInputSources()
        }
    }
    
    func loadScript(content: String, trackingMode: TrackingMode = .mix, language: ScriptLanguage = .english) {
        let plainText = MarkdownParser.extractPlainText(from: content)
        self.language = language
        // Chosen now, so asking whether a download is needed asks about the right model.
        whisperService.select(language: language)
        textMatcher.configure(for: trackingMode)
        textMatcher.loadScript(plainText, language: language)
        currentWordIndex = 0
        consecutiveMisses = 0
        state = .idle
        transcriptionLog = []
        lastMatchDebug = ""
    }

    /// Apply a tracking mode change without losing the current position.
    func updateTrackingMode(_ trackingMode: TrackingMode) {
        textMatcher.configure(for: trackingMode)
    }

    /// Re-sync to a word the user tapped; tracking continues from there.
    func jump(toWord index: Int) {
        let lastIndex = max(0, textMatcher.wordCount - 1)
        let clamped = max(0, min(index, lastIndex))
        textMatcher.setPosition(clamped)
        currentWordIndex = clamped
        consecutiveMisses = 0
        if isRunning, state == .matched || state == .paused {
            state = .listening
        }
    }
    
    /// Apply the microphone settings. Mic boost takes effect at once. Voice
    /// isolation is part of how capture is set up, so a running session is
    /// restarted on the spot instead of silently keeping the old value.
    func configureAudio(micBoost: Float, voiceIsolation: Bool) {
        audioCapture.micBoost = micBoost
        let isolationChanged = audioCapture.voiceIsolation != voiceIsolation
        audioCapture.voiceIsolation = voiceIsolation
        guard isolationChanged, isRunning, state != .interrupted else { return }
        audioCapture.stop()
        do {
            try audioCapture.start()
            audioBuffer = Data()
            refreshInputSources()
        } catch {
            failSession(error.localizedDescription)
        }
    }

    /// Refresh available audio input sources
    func refreshInputSources() {
        availableInputSources = audioCapture.getAvailableInputs()
        currentInputSource = audioCapture.getCurrentInput()
    }

    /// Switch to a different audio input source
    func setInputSource(_ source: AudioInputSource) {
        do {
            try audioCapture.setInput(source)
            currentInputSource = source
            print("🎤 Switched to input: \(source.name)")
        } catch {
            print("❌ Failed to switch input: \(error)")
        }
    }

    func start() async throws {
        try Task.checkCancellation()
        if let previous = startupTask, previous.isCancelled {
            _ = await previous.result
            try Task.checkCancellation()
        }
        guard !isRunning else {
            // Already capturing; make sure a stale status is not left on screen.
            if case .error = state { state = .listening }
            return
        }
        let task: Task<Void, Error>
        if let existing = startupTask {
            task = existing
        } else {
            preparationID = nil
            state = .loadingModel
            isMicrophoneDenied = false
            task = Task {
                defer { self.startupTask = nil }
                do {
                    try await self.audioCapture.requestPermission()
                    try Task.checkCancellation()
                    self.whisperService.select(language: self.language)
                    try await self.whisperService.loadModel()
                    try Task.checkCancellation()
                    self.isModelReady = true
                    try self.audioCapture.start()
                    self.refreshInputSources()
                    self.sessionGeneration += 1
                    self.consecutiveMisses = 0
                    self.consecutiveErrors = 0
                    self.audioBuffer = Data()
                    self.isRunning = true
                    self.whisperService.beginSession()
                    self.state = .listening
                } catch {
                    self.audioCapture.stop()
                    self.isRunning = false
                    self.isMicrophoneDenied = (error as? AudioCaptureError) == .microphoneDenied
                    self.state = Task.isCancelled || error is CancellationError ? .idle : .error(error.localizedDescription)
                    throw error
                }
            }
            startupTask = task
        }
        try await withTaskCancellationHandler {
            try await task.value
            try Task.checkCancellation()
        } onCancel: {
            task.cancel()
        }
    }
    
    /// Downloads and loads the speech model without opening the microphone, so
    /// it is ready before a take. Shows the same loading status as a start.
    func prepareModel() async throws {
        try Task.checkCancellation()
        guard !isRunning, startupTask == nil else { return }
        let id = UUID()
        preparationID = id
        state = .loadingModel
        isMicrophoneDenied = false
        do {
            whisperService.select(language: language)
            try await whisperService.loadModel()
            try Task.checkCancellation()
            guard preparationID == id else { return }
            preparationID = nil
            isModelReady = true
            state = .idle
        } catch {
            // A start or stop since then owns the status now.
            guard preparationID == id else { throw error }
            preparationID = nil
            state = Task.isCancelled || error is CancellationError ? .idle : .error(error.localizedDescription)
            throw error
        }
    }

    func stop() {
        preparationID = nil
        startupTask?.cancel()
        whisperService.cancelLoading()
        endCapture()
        state = .idle
    }
    
    func reset() {
        textMatcher.reset()
        currentWordIndex = 0
        audioBuffer = Data()
        consecutiveMisses = 0
        transcriptionLog = []
        lastMatchDebug = ""
        if isRunning {
            state = .listening
        } else {
            state = .idle
        }
    }

    /// Stop capture but keep the model loaded, and show why.
    private func failSession(_ message: String) {
        endCapture()
        state = .error(message)
    }

    private func endCapture() {
        sessionGeneration += 1
        if isRunning { whisperService.endSession() }
        isRunning = false
        transcriptionTask?.cancel()
        transcriptionTask = nil
        audioCapture.stop()
        audioBuffer = Data()
        micLevel = 0
    }

    private func handleInterruption(_ event: AudioInterruptionEvent) {
        guard isRunning else { return }
        switch event {
        case .began:
            audioBuffer = Data()
            micLevel = 0
            state = .interrupted
        case .ended(let resumed):
            if resumed {
                audioBuffer = Data()
                consecutiveMisses = 0
                state = .listening
            } else {
                failSession(String(localized: "The microphone was interrupted and couldn’t restart. Tap Try Again to resume."))
            }
        }
    }
    
    private func handleAudioBuffer(_ data: Data) {
        guard isRunning, state != .interrupted else { return }
        
        audioBuffer.append(data)
        if audioBuffer.count > maxBufferBytes {
            audioBuffer.removeFirst(audioBuffer.count - maxBufferBytes)
        }
        processPendingAudio()
    }

    /// Transcribes one window at a time. When a window finishes, the next one
    /// starts immediately if enough audio has accumulated meanwhile.
    private func processPendingAudio() {
        guard isRunning, transcriptionTask == nil, audioBuffer.count >= chunkBytes else { return }

        let chunk = Data(audioBuffer.prefix(chunkBytes))
        // Keep some overlap for better recognition at the window edge
        audioBuffer.removeFirst(chunkBytes - overlapBytes)

        let generation = sessionGeneration
        transcriptionTask = Task { [weak self] in
            guard let self else { return }
            await self.transcribeChunk(chunk, generation: generation)
            guard generation == self.sessionGeneration else { return }
            self.transcriptionTask = nil
            self.processPendingAudio()
        }
    }
    
    private func transcribeChunk(_ audioData: Data, generation: Int) async {
        let transcribedText: String?
        do {
            transcribedText = try await whisperService.transcribe(audioData)
        } catch is CancellationError {
            return
        } catch {
            guard generation == sessionGeneration, isRunning else { return }
            consecutiveErrors += 1
            print("❌ Transcription error \(consecutiveErrors): \(error.localizedDescription)")
            // One failed window is noise; a run of them means recognition is broken.
            if consecutiveErrors >= errorsBeforeStop {
                failSession(String(localized: "Speech recognition stopped working. \(error.localizedDescription)"))
            }
            return
        }

        guard generation == sessionGeneration, isRunning else { return }
        consecutiveErrors = 0

        // nil means silence or a dropped window
        guard let transcribedText else { return }

        // Clean up transcription (remove leading/trailing whitespace)
        let cleanedText = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        
        // Skip empty or very short transcriptions
        guard cleanedText.count > 1 else { return }
        
        // Store transcription for debug display
        lastTranscription = cleanedText
        print("🎤 Transcribed: '\(cleanedText)'")
        
        // Get the tokenized words for logging
        let heardWords = MarkdownParser.tokenizeTranscription(cleanedText, language: language)

        if Self.isLikelyHallucination(heardWords, language: language) {
            print("🙈 Ignoring likely hallucination: '\(cleanedText)'")
            return
        }
        
        // Match transcribed text against script
        let match = textMatcher.findMatch(transcribedText: cleanedText)
        
        // Create log entry
        let entry = TranscriptionLogEntry(
            timestamp: Date(),
            text: cleanedText,
            matchedIndex: match?.endIndex,
            wordsHeard: heardWords
        )
        
        // Add to log (keep limited entries)
        transcriptionLog.insert(entry, at: 0)
        if transcriptionLog.count > maxLogEntries {
            transcriptionLog.removeLast()
        }
        
        // Update debug info
        if let debugInfo = textMatcher.lastDebugInfo {
            let scriptSample = debugInfo.scriptWordsInRange.prefix(10).joined(separator: " ")
            let posInfo = "Pos: \(textMatcher.getCurrentPosition())"
            let confInfo = "Conf: \(String(format: "%.2f", debugInfo.bestConfidence))"
            let proxInfo = "Prox: \(String(format: "%.2f", debugInfo.proximityBonus))"
            lastMatchDebug = """
            Heard: \(heardWords.joined(separator: " "))
            Script[\(debugInfo.searchRange.lowerBound)...]: \(scriptSample)
            \(posInfo) | \(confInfo) | \(proxInfo)
            """
        }
        
        if let match {
            consecutiveMisses = 0
            // Highlight the last word heard, not the first word of the phrase,
            // so the marker sits where the speaker is rather than a line behind.
            currentWordIndex = match.endIndex
            state = .matched
            print("✅ Matched words \(match.startIndex)...\(match.endIndex)")
        } else {
            consecutiveMisses += 1
            print("⚠️ No match found for: \(heardWords)")
            // Show "Off-script" only after repeated misses so one bad window
            // does not flicker the status.
            if consecutiveMisses >= missesBeforePause,
               state == .matched || state == .listening {
                state = .paused
            }
        }
    }
    
    var wordCount: Int {
        textMatcher.wordCount
    }
    
    func getScriptWords() -> [String] {
        return textMatcher.getScriptWords()
    }
}
