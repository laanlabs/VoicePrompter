//
//  ScriptLanguage.swift
//  VoicePrompter
//
//  The languages VoiceTrack can follow, and how a script in each one is cut
//  into the units that are shown, highlighted and matched against speech.
//

import Foundation
import NaturalLanguage

/// A language VoiceTrack can follow. The raw value is the code Whisper takes.
nonisolated enum ScriptLanguage: String, CaseIterable, Identifiable, Sendable {
    case english = "en"
    case spanish = "es"
    case french = "fr"
    case german = "de"
    case japanese = "ja"
    case korean = "ko"
    case chinese = "zh"

    var id: String { rawValue }

    /// The stored setting that means "work it out from the script".
    static let automatic = "auto"

    /// The language's own name, so it can be found whatever language the app is in.
    var nativeName: String {
        switch self {
        case .english: "English"
        case .spanish: "Español"
        case .french: "Français"
        case .german: "Deutsch"
        case .japanese: "日本語"
        case .korean: "한국어"
        case .chinese: "中文"
        }
    }

    /// English keeps the English-only speech model, which is more accurate at
    /// its size. Every other language uses the multilingual one.
    var needsMultilingualModel: Bool { self != .english }

    /// Japanese and Chinese are written without spaces between words, so a
    /// script is cut into units by a tokenizer and laid out without gaps.
    var isWrittenWithoutSpaces: Bool { self == .japanese || self == .chinese }

    /// The language to follow: the one chosen in Settings, or the script's own.
    static func resolve(setting: String, text: String) -> ScriptLanguage {
        ScriptLanguage(rawValue: setting) ?? detect(in: text) ?? fallback
    }

    /// Used when a script is too short or too mixed to tell: the language the
    /// app itself is shown in, if VoiceTrack can follow it.
    static var fallback: ScriptLanguage {
        for identifier in Bundle.main.preferredLocalizations {
            if let code = Locale(identifier: identifier).language.languageCode?.identifier,
               let language = ScriptLanguage(rawValue: code) {
                return language
            }
        }
        return .english
    }

    /// The language a script is written in, or nil when it cannot be told.
    static func detect(in text: String) -> ScriptLanguage? {
        var kana = 0, hangul = 0, han = 0, letters = 0
        for scalar in text.unicodeScalars.prefix(4_000) where scalar.properties.isAlphabetic {
            letters += 1
            if ScriptUnits.isKana(scalar) {
                kana += 1
            } else if ScriptUnits.isHangul(scalar) {
                hangul += 1
            } else if scalar.properties.isIdeographic {
                han += 1
            }
        }
        guard letters >= 4 else { return nil }

        // Scripts settle these three: only Japanese has kana, only Korean has
        // hangul, and text that is mostly Han characters with neither is Chinese.
        let eastAsian = kana + hangul + han
        if eastAsian * 2 >= letters {
            if hangul > kana, hangul * 4 >= eastAsian { return .korean }
            if kana > 0 { return .japanese }
            return .chinese
        }

        guard letters >= 12 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.english, .spanish, .french, .german]
        recognizer.processString(String(text.prefix(4_000)))
        guard let best = recognizer.languageHypotheses(withMaximum: 4).max(by: { $0.value < $1.value }),
              best.value >= 0.5 else { return nil }
        return ScriptLanguage(rawValue: best.key.rawValue)
    }
}

/// One piece of a script: a word, or for Japanese and Chinese a morpheme or
/// a character. `token` is what speech is matched against; it is empty for a
/// unit that is only punctuation.
nonisolated struct ScriptUnit: Equatable, Sendable {
    var display: String
    var token: String
}

/// Cuts text into units for the languages written without spaces.
///
/// Speech is matched by sound, not spelling: a Japanese unit's token is its
/// reading and a Chinese character's token is its pinyin without tones.
/// Whisper often writes a homophone, or kana where the script has kanji, or
/// traditional characters where the script has simplified ones. All of those
/// still sound the same, so they still match.
nonisolated enum ScriptUnits {
    /// Marks that open a quotation or bracket stay with the unit after them;
    /// every other mark stays with the unit before it, so no line starts with a full stop.
    private static let openingMarks: Set<Character> = [
        "「", "『", "（", "《", "〈", "【", "〔", "［", "｛", "“", "‘", "(", "[", "{", "¿", "¡",
    ]

    static func isKana(_ scalar: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(scalar.value) || (0x31F0...0x31FF).contains(scalar.value) ||
        (0xFF66...0xFF9F).contains(scalar.value)
    }

    static func isHangul(_ scalar: Unicode.Scalar) -> Bool {
        (0xAC00...0xD7AF).contains(scalar.value) || (0x1100...0x11FF).contains(scalar.value) ||
        (0x3130...0x318F).contains(scalar.value)
    }

    /// The units of one line of Japanese or Chinese text.
    static func units(inLine line: String, language: ScriptLanguage) -> [ScriptUnit] {
        var builder = Builder()
        if language == .japanese {
            addJapanese(line, to: &builder)
        } else {
            addChinese(line, to: &builder)
        }
        return builder.finished()
    }

    private struct Builder {
        private var units: [ScriptUnit] = []
        private var pendingPrefix = ""

        mutating func addWord(_ display: String, token: String) {
            units.append(ScriptUnit(display: pendingPrefix + display, token: token))
            pendingPrefix = ""
        }

        /// Punctuation, symbols and spaces between words. Spaces only separate.
        mutating func addFiller(_ text: String) {
            for character in text where !character.isWhitespace {
                if ScriptUnits.openingMarks.contains(character) || units.isEmpty {
                    pendingPrefix.append(character)
                } else {
                    units[units.count - 1].display += pendingPrefix + String(character)
                    pendingPrefix = ""
                }
            }
        }

        mutating func finished() -> [ScriptUnit] {
            if !pendingPrefix.isEmpty {
                if units.isEmpty {
                    units.append(ScriptUnit(display: pendingPrefix, token: ""))
                } else {
                    units[units.count - 1].display += pendingPrefix
                }
                pendingPrefix = ""
            }
            return units
        }
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    /// Lowercase letters and digits only, without accents or tone marks.
    private static func plain(_ text: String) -> String {
        String(text.precomposedStringWithCompatibilityMapping
            .folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .filter { isWordCharacter($0) })
    }

    // MARK: Japanese

    /// Morphemes from the system's Japanese tokenizer, each with its reading
    /// in Latin letters ("東京" is "toukyou").
    private static func addJapanese(_ line: String, to builder: inout Builder) {
        let text = line as NSString
        let tokenizer = CFStringTokenizerCreate(nil, text, CFRangeMake(0, text.length),
                                                kCFStringTokenizerUnitWordBoundary,
                                                Locale(identifier: "ja") as CFLocale)
        var consumed = 0
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard range.location >= consumed, range.length > 0 else { continue }
            if range.location > consumed {
                builder.addFiller(text.substring(with: NSRange(location: consumed,
                                                               length: range.location - consumed)))
            }
            consumed = range.location + range.length
            let piece = text.substring(with: NSRange(location: range.location, length: range.length))
            guard piece.contains(where: isWordCharacter) else {
                builder.addFiller(piece)
                continue
            }
            let reading = CFStringTokenizerCopyCurrentTokenAttribute(
                tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String
            let token = plain(reading ?? piece)
            builder.addWord(piece, token: token.isEmpty ? plain(piece) : token)
        }
        if consumed < text.length {
            builder.addFiller(text.substring(from: consumed))
        }
    }

    // MARK: Chinese

    /// One unit per Chinese character, matched by its pinyin. Runs of Latin
    /// letters or digits ("iPhone", "2026") stay together.
    private static func addChinese(_ line: String, to builder: inout Builder) {
        var run = ""
        func flushRun(_ builder: inout Builder) {
            guard !run.isEmpty else { return }
            builder.addWord(run, token: plain(run))
            run = ""
        }
        for character in line {
            guard isWordCharacter(character) else {
                flushRun(&builder)
                builder.addFiller(String(character))
                continue
            }
            let isIdeograph = character.unicodeScalars.contains { $0.properties.isIdeographic }
            let standsAlone = isIdeograph || character.unicodeScalars.contains { isKana($0) || isHangul($0) }
            guard standsAlone else {
                run.append(character)
                continue
            }
            flushRun(&builder)
            let single = String(character)
            let pinyin = isIdeograph ? single.applyingTransform(.mandarinToLatin, reverse: false) : nil
            let token = plain(pinyin ?? single)
            builder.addWord(single, token: token.isEmpty ? single : token)
        }
        flushRun(&builder)
    }
}
