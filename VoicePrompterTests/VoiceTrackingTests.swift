import Foundation
import XCTest
import WhisperKit
@testable import VoicePrompter

final class MarkdownParserTests: XCTestCase {
    func testPunctuationOnlyWordsKeepDisplayAndTokensAligned() {
        let text = "Hello — world. Take a breath... then \u{2013} continue!"
        let display = MarkdownParser.splitForDisplay(text)
        let tokens = MarkdownParser.tokenize(text)

        XCTAssertEqual(display.count, tokens.count)
        XCTAssertEqual(tokens, ["hello", "", "world", "take", "a", "breath", "then", "", "continue"])
    }

    func testDashGluedToWordsIsSplitOff() {
        let display = MarkdownParser.splitForDisplay("pause—then go")
        XCTAssertEqual(display, ["pause", "—", "then", "go"])
        XCTAssertEqual(MarkdownParser.tokenize("pause—then go"), ["pause", "", "then", "go"])
    }

    func testSmartApostropheMatchesStraightApostrophe() {
        XCTAssertEqual(MarkdownParser.tokenize("Don\u{2019}t stop"), ["don't", "stop"])
        XCTAssertEqual(MarkdownParser.tokenizeTranscription("don't stop"), ["don't", "stop"])
    }

    func testHorizontalRulesAndCommentsAreNotSpoken() {
        let markdown = "Intro\n\n---\n\n<!-- remember to smile -->\nOutro ~~cut~~ kept"
        XCTAssertEqual(MarkdownParser.extractPlainText(from: markdown), "Intro\nOutro cut kept")
    }

    func testUnderscoresInsideWordsAreNotEmphasis() {
        XCTAssertEqual(MarkdownParser.extractPlainText(from: "Open file_name and the other_file now"),
                       "Open file_name and the other_file now")
        XCTAssertEqual(MarkdownParser.extractPlainText(from: "This is _really_ important, __truly__."),
                       "This is really important, truly.")
    }

    func testLineBreakMarkersSurviveTokenizing() {
        let tokens = MarkdownParser.tokenize("First line\nSecond line")
        XCTAssertEqual(tokens, ["first", "line", "\n", "second", "line"])
    }
}

// Test methods here are async on purpose: with this toolchain, releasing a
// main-actor class from a synchronous XCTest method crashes inside the Swift
// runtime's isolated-deinit path (XCTest binds a task-local around sync tests).
@MainActor
final class TextMatcherTests: XCTestCase {
    private let gettysburg = "Four score and seven years ago our fathers brought forth on this continent, a new nation."

    func testMatchReportsLastSpokenWord() async {
        let matcher = TextMatcher()
        matcher.loadScript(gettysburg)

        let first = matcher.findMatch(transcribedText: "Four score and seven")
        XCTAssertEqual(first?.startIndex, 0)
        XCTAssertEqual(first?.endIndex, 3)
        XCTAssertEqual(matcher.getCurrentPosition(), 4)

        let second = matcher.findMatch(transcribedText: "years ago our fathers")
        XCTAssertEqual(second?.startIndex, 4)
        XCTAssertEqual(second?.endIndex, 7)
    }

    func testPunctuationAndLineBreaksAreSkippedWhileMatching() async {
        let matcher = TextMatcher()
        matcher.loadScript("Hello — world.\nGoodbye, friends!")
        // tokens: hello, "", world, "\n", goodbye, friends

        let match = matcher.findMatch(transcribedText: "hello world goodbye friends")
        XCTAssertEqual(match?.startIndex, 0)
        XCTAssertEqual(match?.endIndex, 5)
        XCTAssertEqual(match?.matchedWords, 4)
    }

    func testTrailingPunctuationDoesNotBlockExactMatches() async {
        let matcher = TextMatcher()
        matcher.configure(for: .strict)
        matcher.loadScript("all men are created equal. Now we are engaged")

        let match = matcher.findMatch(transcribedText: "all men are created equal")
        XCTAssertEqual(match?.confidence, 1.0)
        XCTAssertEqual(match?.endIndex, 4)
    }

    func testOverlappingWindowResumesFromLastWord() async {
        let matcher = TextMatcher()
        matcher.loadScript(gettysburg)

        XCTAssertNotNil(matcher.findMatch(transcribedText: "four score and seven years"))
        // The next audio window repeats the tail of the previous one.
        let next = matcher.findMatch(transcribedText: "seven years ago our fathers")
        XCTAssertEqual(next?.endIndex, 7)
    }
}

@MainActor
final class VoiceTrackEngineTranscriptionTests: XCTestCase {
    private func makeEngine(backend: ScriptedBackend) async throws -> (VoiceTrackEngine, ScriptedAudioCapture, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let service = WhisperService(model: .base, downloadRoot: root, backend: backend)
        let audio = ScriptedAudioCapture()
        let engine = VoiceTrackEngine(whisperService: service, audioCapture: audio)
        engine.loadScript(content: "Four score and seven years ago our fathers brought forth")
        try await engine.start()
        return (engine, audio, root)
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for condition") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// 1.5 s of non-silent 16 kHz Float32 audio: one transcription window.
    private var oneWindow: Data {
        let samples = [Float](repeating: 0.1, count: 24_000)
        return samples.withUnsafeBytes { Data($0) }
    }

    func testWindowArrivingDuringInferenceIsNotDropped() async throws {
        let backend = ScriptedBackend(transcript: "Four score and seven", delayNanoseconds: 150_000_000)
        let (engine, audio, root) = try await makeEngine(backend: backend)
        defer { try? FileManager.default.removeItem(at: root) }

        // Two windows back to back, faster than inference can finish.
        audio.onAudioBuffer?(oneWindow)
        audio.onAudioBuffer?(oneWindow)

        try await waitUntil { backend.transcribeCalls == 2 && engine.transcriptionLog.count == 2 }
        XCTAssertEqual(engine.currentWordIndex, 3)
        XCTAssertEqual(engine.state, .matched)
    }

    func testSilenceDoesNotChangeState() async throws {
        let backend = ScriptedBackend(transcript: "Four score and seven")
        let (engine, audio, root) = try await makeEngine(backend: backend)
        defer { try? FileManager.default.removeItem(at: root) }

        let silence = Data(count: 24_000 * MemoryLayout<Float32>.size)
        audio.onAudioBuffer?(silence)
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(backend.transcribeCalls, 0)
        XCTAssertEqual(engine.state, .listening)
    }

    func testInterruptionPausesAndResumesListening() async throws {
        let backend = ScriptedBackend(transcript: "")
        let (engine, audio, root) = try await makeEngine(backend: backend)
        defer { try? FileManager.default.removeItem(at: root) }

        audio.onInterruption?(.began)
        XCTAssertEqual(engine.state, .interrupted)

        audio.onInterruption?(.ended(resumed: true))
        XCTAssertEqual(engine.state, .listening)

        audio.onInterruption?(.ended(resumed: false))
        guard case .error = engine.state else {
            return XCTFail("Expected an error state after a failed resume, got \(engine.state)")
        }
        XCTAssertEqual(audio.stopCalls, 1)
    }

    func testRepeatedTranscriptionFailuresStopTheSession() async throws {
        let backend = ScriptedBackend(transcript: "Four score")
        backend.transcribeError = URLError(.unknown)
        let (engine, audio, root) = try await makeEngine(backend: backend)
        defer { try? FileManager.default.removeItem(at: root) }

        for expectedCalls in 1...3 {
            audio.onAudioBuffer?(oneWindow)
            try await waitUntil { backend.transcribeCalls >= expectedCalls }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        guard case .error = engine.state else {
            return XCTFail("Expected the session to stop after repeated failures, got \(engine.state)")
        }
        XCTAssertEqual(audio.stopCalls, 1)
    }
}

@MainActor
private final class ScriptedBackend: SpeechModelBackend {
    let transcript: String
    let delayNanoseconds: UInt64
    var transcribeError: Error?
    private(set) var transcribeCalls = 0
    private(set) var unloadCalls = 0

    init(transcript: String, delayNanoseconds: UInt64 = 0) {
        self.transcript = transcript
        self.delayNanoseconds = delayNanoseconds
    }

    func download(model: SpeechModel, root: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let folder = root.appendingPathComponent("models/argmaxinc/whisperkit-coreml/\(model.name)")
        let files = [
            "config.json", "generation_config.json",
            "MelSpectrogram.mlmodelc/coremldata.bin", "MelSpectrogram.mlmodelc/model.mil",
            "AudioEncoder.mlmodelc/coremldata.bin", "AudioEncoder.mlmodelc/model.mil",
            "TextDecoder.mlmodelc/coremldata.bin", "TextDecoder.mlmodelc/model.mil",
            "AudioEncoder.mlmodelc/weights/weight.bin", "TextDecoder.mlmodelc/weights/weight.bin"
        ]
        for path in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let contents = path.hasSuffix(".json") ? Data("{\"fixture\":true}".utf8) : Data("fixture".utf8)
            try contents.write(to: url)
        }
        progress(1)
    }

    func prepare(folder: URL, tokenizerRoot: URL) async throws {
        let model: SpeechModel = folder.lastPathComponent.contains("tiny") ? .tiny : .base
        let tokenizer = tokenizerRoot.appendingPathComponent("models/\(model.tokenizerRepository)")
        try FileManager.default.createDirectory(at: tokenizer, withIntermediateDirectories: true)
        try Data("{\"model\":{}}".utf8).write(to: tokenizer.appendingPathComponent("tokenizer.json"))
        try Data("{}".utf8).write(to: tokenizer.appendingPathComponent("tokenizer_config.json"))
    }

    func prewarm() async throws {}
    func load() async throws {}
    func unload() async { unloadCalls += 1 }

    func transcribe(audioArray: [Float], decodeOptions: DecodingOptions) async throws -> [TranscriptionResult] {
        transcribeCalls += 1
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        if let transcribeError { throw transcribeError }
        return [TranscriptionResult(text: transcript, segments: [], language: "en",
                                    timings: TranscriptionTimings())]
    }
}

@MainActor
private final class ScriptedAudioCapture: AudioCapturing {
    var onAudioBuffer: (@Sendable (Data) -> Void)?
    var onMicLevel: (@Sendable (Float) -> Void)?
    var onInterruption: ((AudioInterruptionEvent) -> Void)?
    var onRouteChange: (() -> Void)?
    var micBoost: Float = 1
    var voiceIsolation = false
    var startError: Error?
    private(set) var startCalls = 0
    private(set) var stopCalls = 0

    func requestPermission() async throws {}
    func start() throws {
        startCalls += 1
        if let startError { throw startError }
    }
    func stop() { stopCalls += 1 }
    func getAvailableInputs() -> [AudioInputSource] { [] }
    func getCurrentInput() -> AudioInputSource? { nil }
    func setInput(_ source: AudioInputSource) throws {}
}

@MainActor
final class TextMatcherNoiseTests: XCTestCase {
    func testSingleFuzzyWordAmongImprovisationDoesNotMoveThePosition() async {
        let matcher = TextMatcher()
        matcher.loadScript("Four score and seven years ago our fathers brought forth")
        XCTAssertNotNil(matcher.findMatch(transcribedText: "four score and seven"))

        // "our" is one edit from "four"; nothing else here is in the script.
        XCTAssertNil(matcher.findMatch(transcribedText: "so like you know four"))
        XCTAssertEqual(matcher.getCurrentPosition(), 4)
    }

    func testSingleHeardWordCanStillAdvance() async {
        let matcher = TextMatcher()
        matcher.loadScript("Four score and seven years ago")
        XCTAssertNotNil(matcher.findMatch(transcribedText: "four score"))
        XCTAssertEqual(matcher.findMatch(transcribedText: "and")?.endIndex, 2)
    }
}

@MainActor
final class TextMatcherResyncTests: XCTestCase {
    private let longScript = """
    Four score and seven years ago our fathers brought forth on this continent a new nation, \
    conceived in liberty and dedicated to the proposition that all men are created equal. \
    Now we are engaged in a great civil war, testing whether that nation or any nation \
    so conceived and so dedicated can long endure. We are met on a great battlefield of that war.
    """

    func testRepeatedMissesTriggerWholeScriptResync() async {
        let matcher = TextMatcher()
        matcher.loadScript(longScript)
        XCTAssertNotNil(matcher.findMatch(transcribedText: "four score and seven"))

        // Two windows of improvisation, nothing near the current position.
        XCTAssertNil(matcher.findMatch(transcribedText: "let me tell you a quick story"))
        XCTAssertNil(matcher.findMatch(transcribedText: "about something that happened"))

        // The speaker skipped far past the 20-word look-ahead window.
        let resync = matcher.findMatch(transcribedText: "we are met on a great battlefield")
        XCTAssertNotNil(resync)
        XCTAssertGreaterThan(resync?.startIndex ?? 0, 40)
        XCTAssertEqual(resync.map { $0.endIndex - $0.startIndex }, 6)
    }

    func testResyncNeedsAConfidentPhrase() async {
        let matcher = TextMatcher()
        matcher.loadScript(longScript)
        XCTAssertNotNil(matcher.findMatch(transcribedText: "four score and seven"))
        XCTAssertNil(matcher.findMatch(transcribedText: "let me tell you a quick story"))
        XCTAssertNil(matcher.findMatch(transcribedText: "about something that happened"))

        // Two words appear far ahead, but that is not enough evidence to jump.
        XCTAssertNil(matcher.findMatch(transcribedText: "great battlefield"))
        XCTAssertEqual(matcher.getCurrentPosition(), 4)
    }

    func testTapJumpResumesFromTheTappedWord() async {
        let matcher = TextMatcher()
        matcher.loadScript(longScript)
        matcher.setPosition(13)
        let match = matcher.findMatch(transcribedText: "a new nation conceived in liberty")
        XCTAssertEqual(match?.startIndex, 13)
        XCTAssertEqual(match?.endIndex, 18)
    }
}

@MainActor
final class VoiceTrackEngineRecoveryTests: XCTestCase {
    private func makeEngine(backend: ScriptedBackend) async throws -> (VoiceTrackEngine, ScriptedAudioCapture, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let service = WhisperService(model: .base, downloadRoot: root, backend: backend)
        let audio = ScriptedAudioCapture()
        let engine = VoiceTrackEngine(whisperService: service, audioCapture: audio)
        engine.loadScript(content: "Four score and seven years ago our fathers brought forth")
        try await engine.start()
        return (engine, audio, root)
    }

    private var oneWindow: Data {
        let samples = [Float](repeating: 0.1, count: 24_000)
        return samples.withUnsafeBytes { Data($0) }
    }

    func testStockPhrasesOnSilenceAreIgnored() async throws {
        let backend = ScriptedBackend(transcript: "Thank you.")
        let (engine, audio, root) = try await makeEngine(backend: backend)
        defer { try? FileManager.default.removeItem(at: root) }

        for _ in 0..<3 {
            audio.onAudioBuffer?(oneWindow)
            let deadline = Date().addingTimeInterval(2)
            while engine.transcriptionLog.isEmpty, backend.transcribeCalls < 1, Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try await Task.sleep(nanoseconds: 30_000_000)
        }

        XCTAssertTrue(engine.transcriptionLog.isEmpty)
        XCTAssertEqual(engine.state, .listening, "a hallucinated window must not count as off-script")
    }

    func testJumpToWordMovesTheHighlightAndMatcher() async throws {
        let backend = ScriptedBackend(transcript: "")
        let (engine, _, root) = try await makeEngine(backend: backend)
        defer { try? FileManager.default.removeItem(at: root) }

        engine.jump(toWord: 6)
        XCTAssertEqual(engine.currentWordIndex, 6)
        engine.jump(toWord: 500)
        XCTAssertEqual(engine.currentWordIndex, 9, "clamped to the last word")
    }

    func testMicBoostAppliesWithoutRestartingCapture() async throws {
        let backend = ScriptedBackend(transcript: "")
        let (engine, audio, root) = try await makeEngine(backend: backend)
        defer { try? FileManager.default.removeItem(at: root) }

        engine.configureAudio(micBoost: 2.5, voiceIsolation: false)

        XCTAssertEqual(audio.micBoost, 2.5)
        XCTAssertEqual(audio.startCalls, 1, "a gain change must not interrupt listening")
        XCTAssertEqual(audio.stopCalls, 0)
        XCTAssertEqual(engine.state, .listening)
    }

    func testVoiceIsolationChangeRestartsARunningSession() async throws {
        let backend = ScriptedBackend(transcript: "")
        let (engine, audio, root) = try await makeEngine(backend: backend)
        defer { try? FileManager.default.removeItem(at: root) }

        engine.configureAudio(micBoost: 1, voiceIsolation: true)

        XCTAssertTrue(audio.voiceIsolation)
        XCTAssertEqual(audio.stopCalls, 1)
        XCTAssertEqual(audio.startCalls, 2, "capture is rebuilt with the new mode")
        XCTAssertEqual(engine.state, .listening)

        // If the microphone cannot come back, say so instead of showing "Listening".
        audio.startError = AudioCaptureError.inputNotFound
        engine.configureAudio(micBoost: 1, voiceIsolation: false)
        XCTAssertEqual(engine.state, .error(AudioCaptureError.inputNotFound.localizedDescription))
    }

    func testModelIsReleasedOnMemoryPressureOnlyWhenIdle() async throws {
        let backend = ScriptedBackend(transcript: "")
        let (engine, _, root) = try await makeEngine(backend: backend)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = engine.whisperService

        XCTAssertEqual(service.activeSessions, 1)
        await service.unloadIfIdle()
        XCTAssertTrue(service.isModelLoaded, "a running session keeps the model")

        engine.stop()
        XCTAssertEqual(service.activeSessions, 0)
        await service.unloadIfIdle()
        XCTAssertFalse(service.isModelLoaded)
        XCTAssertEqual(backend.unloadCalls, 1)

        // Starting again reloads from the cache.
        try await engine.start()
        XCTAssertTrue(service.isModelLoaded)
        XCTAssertEqual(engine.state, .listening)
    }
}
