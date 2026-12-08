import Foundation
import XCTest
import WhisperKit
@testable import VoicePrompter

// Async on purpose; see the note above TextMatcherTests.
@MainActor
final class ScriptLanguageTests: XCTestCase {
    private let samples: [(ScriptLanguage, String)] = [
        (.english, "Four score and seven years ago our fathers brought forth on this continent a new nation."),
        (.spanish, "Hola a todos y muchas gracias por venir hoy a nuestra presentación."),
        (.french, "Bonjour à tous et merci beaucoup d'être venus aujourd'hui à notre présentation."),
        (.german, "Guten Tag und herzlich willkommen zu unserer heutigen Präsentation."),
        (.japanese, "本日はお集まりいただき、ありがとうございます。東京の新しい製品を紹介して下さい。"),
        (.korean, "안녕하세요 여러분 오늘 와주셔서 감사합니다. 새로운 제품을 소개하겠습니다."),
        (.chinese, "我们今天很高兴向大家介绍新产品。"),
    ]

    func testEachLanguageIsRecognisedFromItsScript() async {
        for (language, text) in samples {
            XCTAssertEqual(ScriptLanguage.detect(in: text), language, text)
            XCTAssertEqual(ScriptLanguage.resolve(setting: ScriptLanguage.automatic, text: text), language)
        }
        XCTAssertEqual(ScriptLanguage.detect(in: "我們今天很高興向大家介紹新產品。"), .chinese)
        XCTAssertNil(ScriptLanguage.detect(in: "OK"))
        XCTAssertNil(ScriptLanguage.detect(in: ""))
    }

    func testAChosenLanguageOverridesTheScript() async {
        XCTAssertEqual(ScriptLanguage.resolve(setting: "fr", text: samples[0].1), .french)
        // A setting that is not a language is read as Automatic.
        XCTAssertEqual(ScriptLanguage.resolve(setting: "xx", text: samples[1].1), .spanish)
    }

    func testDisplayWordsAndTokensLineUpInEveryLanguage() async {
        for (language, text) in samples {
            let script = text + "\n\n" + text
            let display = MarkdownParser.splitForDisplay(script, language: language)
            let tokens = MarkdownParser.tokenize(script, language: language)
            XCTAssertEqual(display.count, tokens.count, "\(language)")
            XCTAssertEqual(display.filter { $0 == "\n" }.count, 1, "\(language)")
            XCTAssertFalse(tokens.contains { $0.contains(" ") }, "\(language)")
        }
    }

    func testAccentsDoNotMatterForLatinScripts() async {
        XCTAssertEqual(MarkdownParser.tokenize("¿Cómo estás, señor?", language: .spanish), ["como", "estas", "senor"])
        XCTAssertEqual(MarkdownParser.tokenize("Déjà vu à l'école", language: .french), ["deja", "vu", "a", "l'ecole"])
        XCTAssertEqual(MarkdownParser.tokenize("Schöne Grüße aus der Straße", language: .german),
                       ["schone", "gruße", "aus", "der", "straße"])

        let matcher = TextMatcher()
        matcher.loadScript("Hola a todos. ¿Cómo están ustedes hoy? Vamos a empezar la reunión.", language: .spanish)
        // Typed without accents in the script or heard with them: the same words.
        let match = matcher.findMatch(transcribedText: "como estan ustedes hoy")
        XCTAssertEqual(match?.startIndex, 3)
        XCTAssertEqual(match?.endIndex, 6)
    }

    func testJapaneseIsCutIntoWordsWithPunctuationAttached() async {
        let text = "本日は「東京」の新しいiPhone 15を紹介します。"
        let display = MarkdownParser.splitForDisplay(text, language: .japanese)
        XCTAssertEqual(display.joined(), text.replacingOccurrences(of: " ", with: ""))
        XCTAssertTrue(display.contains("「東京」"), "\(display)")
        XCTAssertTrue(display.contains("iPhone"), "\(display)")
        XCTAssertEqual(display.last?.last, "。")
        XCTAssertFalse(display.contains { $0.first == "。" || $0.first == "」" }, "no line may start with a closing mark")
        let tokens = MarkdownParser.tokenize(text, language: .japanese)
        XCTAssertTrue(tokens.contains("toukyou"), "\(tokens)")
        XCTAssertTrue(tokens.contains("iphone"), "\(tokens)")
        XCTAssertFalse(tokens.contains(""), "every unit here has something to say")
    }

    func testJapaneseMatchesBySoundWhateverTheSpelling() async {
        let matcher = TextMatcher()
        matcher.loadScript(samples[4].1, language: .japanese)
        let words = MarkdownParser.splitForDisplay(samples[4].1, language: .japanese)

        let first = matcher.findMatch(transcribedText: "本日はお集まりいただきありがとうございます")
        XCTAssertEqual(first?.startIndex, 0)
        // The script has 下さい in kanji; speech recognition wrote it in kana.
        let second = matcher.findMatch(transcribedText: "東京の新しい製品を紹介してください")
        XCTAssertEqual(second?.endIndex, words.count - 1)
        XCTAssertEqual(second?.confidence ?? 0, 1, accuracy: 0.001)
    }

    func testChineseIsOneUnitPerCharacterMatchedByPinyin() async {
        let text = samples[6].1
        let display = MarkdownParser.splitForDisplay(text, language: .chinese)
        XCTAssertEqual(display, ["我", "们", "今", "天", "很", "高", "兴", "向", "大", "家", "介", "绍", "新", "产", "品。"])
        XCTAssertEqual(MarkdownParser.tokenize(text, language: .chinese),
                       ["wo", "men", "jin", "tian", "hen", "gao", "xing", "xiang", "da", "jia", "jie", "shao", "xin", "chan", "pin"])
        XCTAssertEqual(MarkdownParser.splitForDisplay("全新iPhone 15，2026年发布", language: .chinese),
                       ["全", "新", "iPhone", "15，", "2026", "年", "发", "布"])

        // Traditional characters and a homophone (像 for 向) sound the same as the script.
        for heard in ["我們今天很高興向大家介紹新產品", "我们今天很高兴像大家介绍新产品"] {
            let matcher = TextMatcher()
            matcher.loadScript(text, language: .chinese)
            let match = matcher.findMatch(transcribedText: heard)
            XCTAssertEqual(match?.startIndex, 0, heard)
            XCTAssertEqual(match?.endIndex, 14, heard)
            XCTAssertEqual(match?.confidence ?? 0, 1, accuracy: 0.001, heard)
        }
    }

    func testChineseDoesNotJumpOnASingleSharedCharacter() async {
        let matcher = TextMatcher()
        matcher.loadScript("我们今天很高兴向大家介绍新产品。这个产品非常好用，大家都会喜欢。", language: .chinese)
        XCTAssertNotNil(matcher.findMatch(transcribedText: "我们今天很高兴"))
        let position = matcher.getCurrentPosition()
        // Only 大 is in the script nearby; the rest is improvised.
        XCTAssertNil(matcher.findMatch(transcribedText: "嗯那个大概就是这样吧"))
        XCTAssertEqual(matcher.getCurrentPosition(), position)
    }

    func testKoreanToleratesASyllableThatIsOneLetterOff() async {
        let matcher = TextMatcher()
        matcher.loadScript(samples[5].1, language: .korean)
        // 감사함니다 for 감사합니다: one letter inside one syllable block.
        let match = matcher.findMatch(transcribedText: "안녕하세요 여러분 오늘 와주셔서 감사함니다")
        XCTAssertEqual(match?.startIndex, 0)
        XCTAssertEqual(match?.endIndex, 4)
        XCTAssertEqual(match?.matchedWords, 5)
    }

    func testWordsSpacedDifferentlyFromTheScriptStillMatch() async {
        // Korean spacing is loose: the recognizer often joins what the script separates.
        let korean = TextMatcher()
        korean.loadScript("함께해 주셔서 감사합니다. 앞으로 몇 분 동안 보여드리겠습니다.", language: .korean)
        let joined = korean.findMatch(transcribedText: "함께해주셔서 감사합니다")
        XCTAssertEqual(joined?.startIndex, 0)
        XCTAssertEqual(joined?.endIndex, 2)
        XCTAssertEqual(joined?.confidence ?? 0, 1, accuracy: 0.001)
        // And the other way round.
        let split = korean.findMatch(transcribedText: "몇 분 동안 보여 드리겠습니다")
        XCTAssertEqual(split?.endIndex, 7)
        XCTAssertEqual(split?.confidence ?? 0, 1, accuracy: 0.001)

        let english = TextMatcher()
        english.loadScript("Every one of us cannot wait to get started")
        let match = english.findMatch(transcribedText: "everyone of us can not wait")
        XCTAssertEqual(match?.startIndex, 0)
        XCTAssertEqual(match?.endIndex, 5)
    }

    func testJapaneseWindowsThatStartOrEndMidWordStillMatch() async {
        let script = "最初はとても簡単な質問から始まりました。動画の撮影を、友達と話すように自然にします。"
        let words = MarkdownParser.tokenize(script, language: .japanese)
        let matcher = TextMatcher()
        matcher.loadScript(script, language: .japanese)
        // The window opened halfway through とても.
        let first = matcher.findMatch(transcribedText: "も簡単な質問")
        XCTAssertEqual(first?.endIndex, words.firstIndex(of: "shitsumon"))
        matcher.setPosition((words.firstIndex(of: "douga") ?? 0))
        // And this one closed halfway through 撮影.
        let second = matcher.findMatch(transcribedText: "動画の差")
        XCTAssertEqual(second?.startIndex, words.firstIndex(of: "douga"))
        XCTAssertEqual(second?.matchedWords, 2)
        // One particle in common is not enough.
        matcher.setPosition(0)
        XCTAssertNil(matcher.findMatch(transcribedText: "今日は天気がいい"))
    }

    func testInventedSignOffsAreRecognisedInEachLanguage() async {
        let signOffs: [(ScriptLanguage, String)] = [
            (.english, "Thank you for watching."), (.spanish, "¡Gracias por ver el vídeo!"),
            (.french, "Merci d'avoir regardé cette vidéo."), (.german, "Vielen Dank fürs Zuschauen!"),
            (.japanese, "ご視聴ありがとうございました。"), (.korean, "시청해주셔서 감사합니다."),
            (.chinese, "謝謝觀看"),
        ]
        for (language, phrase) in signOffs {
            let words = MarkdownParser.tokenizeTranscription(phrase, language: language)
            XCTAssertTrue(VoiceTrackEngine.isLikelyHallucination(words, language: language), phrase)
        }
        let real = MarkdownParser.tokenizeTranscription("Gracias por venir hoy", language: .spanish)
        XCTAssertFalse(VoiceTrackEngine.isLikelyHallucination(real, language: .spanish))
    }
}

@MainActor
final class SpeechLanguageModelTests: XCTestCase {
    func testOnlyEnglishUsesTheEnglishModel() async {
        XCTAssertEqual(SpeechModel.base.name, "openai_whisper-base.en")
        XCTAssertEqual(SpeechModel.tiny.tokenizerRepository, "openai/whisper-tiny.en")
        XCTAssertEqual(SpeechModel.base.variant(multilingual: true).name, "openai_whisper-base")
        XCTAssertEqual(SpeechModel.tiny.variant(multilingual: true).tokenizerRepository, "openai/whisper-tiny")
        XCTAssertEqual(SpeechModel.tinyMultilingual.variant(multilingual: false), .tiny)
        for language in ScriptLanguage.allCases {
            XCTAssertEqual(language.needsMultilingualModel, language != .english)
        }
    }

    func testAnotherLanguageDownloadsAndLoadsItsOwnModelAndIsListenedFor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = LanguageBackend()
        let service = WhisperService(model: .base, downloadRoot: root, backend: backend)
        let engine = VoiceTrackEngine(whisperService: service, audioCapture: SilentAudioCapture())

        engine.loadScript(content: "Four score and seven years ago", language: .english)
        try await engine.prepareModel()
        XCTAssertEqual(backend.downloads, [.base])
        XCTAssertTrue(service.isModelLoaded)

        // A Japanese script: the English model no longer counts as ready.
        engine.loadScript(content: "本日はお集まりいただきありがとうございます", language: .japanese)
        XCTAssertEqual(service.model, .baseMultilingual)
        XCTAssertFalse(service.isModelLoaded)
        let needsDownload = await service.needsDownload()
        XCTAssertTrue(needsDownload)

        try await engine.prepareModel()
        XCTAssertEqual(backend.downloads, [.base, .baseMultilingual])
        XCTAssertGreaterThanOrEqual(backend.unloads, 1, "the English model is released first")
        XCTAssertTrue(service.isModelLoaded)

        let samples = [Float](repeating: 0.1, count: 24_000)
        _ = try await service.transcribe(samples.withUnsafeBytes { Data($0) })
        XCTAssertEqual(backend.languages, ["ja"])

        // Back to English: its files are still on the device, so nothing is downloaded again.
        engine.loadScript(content: "Four score and seven years ago", language: .english)
        let englishNeedsDownload = await service.needsDownload()
        XCTAssertFalse(englishNeedsDownload)
        try await engine.prepareModel()
        XCTAssertEqual(backend.downloads, [.base, .baseMultilingual])
        _ = try await service.transcribe(samples.withUnsafeBytes { Data($0) })
        XCTAssertEqual(backend.languages, ["ja", "en"])
    }
}

@MainActor
private final class LanguageBackend: SpeechModelBackend {
    private(set) var downloads: [SpeechModel] = []
    private(set) var languages: [String?] = []
    private(set) var unloads = 0
    private let models: [SpeechModel] = [.tiny, .base, .tinyMultilingual, .baseMultilingual]

    func download(model: SpeechModel, root: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        downloads.append(model)
        let folder = root.appendingPathComponent("models/argmaxinc/whisperkit-coreml/\(model.name)")
        let files = [
            "config.json", "generation_config.json",
            "MelSpectrogram.mlmodelc/coremldata.bin", "MelSpectrogram.mlmodelc/model.mil",
            "AudioEncoder.mlmodelc/coremldata.bin", "AudioEncoder.mlmodelc/model.mil",
            "TextDecoder.mlmodelc/coremldata.bin", "TextDecoder.mlmodelc/model.mil",
            "AudioEncoder.mlmodelc/weights/weight.bin", "TextDecoder.mlmodelc/weights/weight.bin",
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
        let model = models.first { $0.name == folder.lastPathComponent } ?? .base
        let tokenizer = tokenizerRoot.appendingPathComponent("models/\(model.tokenizerRepository)")
        try FileManager.default.createDirectory(at: tokenizer, withIntermediateDirectories: true)
        try Data("{\"model\":{}}".utf8).write(to: tokenizer.appendingPathComponent("tokenizer.json"))
        try Data("{}".utf8).write(to: tokenizer.appendingPathComponent("tokenizer_config.json"))
    }

    func prewarm() async throws {}
    func load() async throws {}
    func unload() async { unloads += 1 }

    func transcribe(audioArray: [Float], decodeOptions: DecodingOptions) async throws -> [TranscriptionResult] {
        languages.append(decodeOptions.language)
        return [TranscriptionResult(text: "", segments: [], language: decodeOptions.language ?? "en",
                                    timings: TranscriptionTimings())]
    }
}

@MainActor
private final class SilentAudioCapture: AudioCapturing {
    var onAudioBuffer: (@Sendable (Data) -> Void)?
    var onMicLevel: (@Sendable (Float) -> Void)?
    var onInterruption: ((AudioInterruptionEvent) -> Void)?
    var onRouteChange: (() -> Void)?
    var micBoost: Float = 1
    var voiceIsolation = false

    func requestPermission() async throws {}
    func start() throws {}
    func stop() {}
    func getAvailableInputs() -> [AudioInputSource] { [] }
    func getCurrentInput() -> AudioInputSource? { nil }
    func setInput(_ source: AudioInputSource) throws {}
}
