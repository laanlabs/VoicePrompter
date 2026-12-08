//
//  MarkdownParser.swift
//  VoicePrompter
//
//  Created by jclaan on 12/21/25.
//

import Foundation

struct MarkdownParser {
    /// Extract plain text from markdown, removing all markdown syntax
    static func extractPlainText(from markdown: String) -> String {
        var text = markdown

        // Remove HTML comments (<!-- notes that are not read aloud -->)
        text = text.replacingOccurrences(of: #"<!--[\s\S]*?-->"#, with: "", options: .regularExpression)

        // Remove code blocks (```...```)
        text = text.replacingOccurrences(of: #"```[\s\S]*?```"#, with: "", options: .regularExpression)
        
        // Remove inline code (`...`)
        text = text.replacingOccurrences(of: #"`[^`]+`"#, with: "", options: .regularExpression)
        
        // Remove images (![alt](url))
        text = text.replacingOccurrences(of: #"!\[([^\]]*)\]\([^\)]+\)"#, with: "$1", options: .regularExpression)
        
        // Extract link text only ([text](url) -> text)
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^\)]+\)"#, with: "$1", options: .regularExpression)
        
        // Process line by line for line-start patterns
        let lines = text.components(separatedBy: .newlines)
        let processedLines = lines.map { line -> String in
            var processedLine = line

            // Horizontal rules (---, ***, ___) are layout, not speech
            if processedLine.range(of: #"^\s*([-*_])(\s*\1){2,}\s*$"#, options: .regularExpression) != nil {
                return ""
            }
            
            // Remove heading markers (#, ##, ###)
            if let match = processedLine.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                processedLine = String(processedLine[match.upperBound...])
            }
            
            // Remove list markers (-, *, +)
            if let match = processedLine.range(of: #"^\s*[-*+]\s+"#, options: .regularExpression) {
                processedLine = String(processedLine[match.upperBound...])
            }
            
            // Remove numbered list markers (1., 2., etc.)
            if let match = processedLine.range(of: #"^\s*\d+\.\s+"#, options: .regularExpression) {
                processedLine = String(processedLine[match.upperBound...])
            }
            
            // Remove blockquote markers (>)
            if let match = processedLine.range(of: #"^>\s*"#, options: .regularExpression) {
                processedLine = String(processedLine[match.upperBound...])
            }
            
            return processedLine
        }
        text = processedLines.joined(separator: "\n")
        
        // Remove bold/italic markers (**text** -> text, *text* -> text)
        text = text.replacingOccurrences(of: #"\*\*([^\*]+)\*\*"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?<!\*)\*([^\*]+)\*(?!\*)"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"__([^_]+)__"#, with: "$1", options: .regularExpression)
        // Underscores only mark emphasis around a word, never inside one
        // ("file_name" and "a_b and c_d" keep theirs).
        text = text.replacingOccurrences(of: #"(?<![\w_])_([^_\n]+)_(?![\w_])"#, with: "$1", options: .regularExpression)

        // Remove strikethrough markers (~~text~~ -> text)
        text = text.replacingOccurrences(of: #"~~([^~]+)~~"#, with: "$1", options: .regularExpression)
        
        // Clean up extra whitespace
        text = text.replacingOccurrences(of: #"\n\s*\n"#, with: "\n", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        
        return text
    }
    
    /// Split text for display, keeping original formatting but consistent word boundaries
    /// This ensures display words have the same count/index as tokenized words
    /// Uses special "\n" marker to indicate line breaks
    static func splitForDisplay(_ text: String, language: ScriptLanguage = .english) -> [String] {
        units(in: text, language: language).map(\.display)
    }

    /// Tokenize plain text into word array for matching.
    /// The result has exactly one entry per `splitForDisplay` word so indexes line up:
    /// line breaks stay "\n", and a word made only of punctuation (such as "—")
    /// becomes "" rather than being dropped.
    static func tokenize(_ text: String, language: ScriptLanguage = .english) -> [String] {
        units(in: text, language: language).map(\.token)
    }

    /// The script as display words and their match tokens, one pair per unit,
    /// with a "\n" pair for each line break. Japanese and Chinese have no
    /// spaces to split on, so their lines are cut by `ScriptUnits`.
    static func units(in text: String, language: ScriptLanguage = .english) -> [ScriptUnit] {
        var result: [ScriptUnit] = []
        let lineBreak = ScriptUnit(display: "\n", token: "\n")

        // Split by lines first to preserve paragraph structure
        let lines = text.components(separatedBy: .newlines)

        for (lineIndex, line) in lines.enumerated() {
            // Skip empty lines but add a line break marker
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            if trimmedLine.isEmpty {
                // Add paragraph break marker (only if we have content before)
                if !result.isEmpty && result.last != lineBreak {
                    result.append(lineBreak)
                }
                continue
            }

            if language.isWrittenWithoutSpaces {
                result.append(contentsOf: ScriptUnits.units(inLine: trimmedLine, language: language))
            } else {
                // Split line into words. Dashes glued to words ("pause—then") become
                // their own display word so both neighbours can still be matched.
                let words = trimmedLine
                    .replacingOccurrences(of: "\u{2014}", with: " \u{2014} ")
                    .replacingOccurrences(of: "\u{2013}", with: " \u{2013} ")
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .split(separator: " ")
                    .map { String($0) }
                    .filter { !$0.isEmpty }

                result.append(contentsOf: words.map {
                    ScriptUnit(display: $0, token: normalizeWord($0, language: language))
                })
            }

            // Add line break after each non-empty line (except the last)
            if lineIndex < lines.count - 1 {
                result.append(lineBreak)
            }
        }

        // Clean up: remove trailing line breaks and consecutive line breaks
        while result.last == lineBreak {
            result.removeLast()
        }

        return result
    }

    /// Tokenize transcribed text (from Whisper) - more aggressive noise filtering
    static func tokenizeTranscription(_ text: String, language: ScriptLanguage = .english) -> [String] {
        var cleaned = text
        
        // Remove common Whisper noise/artifacts
        let noisePatterns = [
            #"^\s*\[.*?\]\s*"#,           // [music], [silence], etc.
            #"^\s*\(.*?\)\s*"#,           // (music), (silence), etc.
            #"^\s*♪.*?♪\s*"#,             // Music notes
            #"\s*\.\.\.\s*"#,             // Ellipsis
        ]
        
        for pattern in noisePatterns {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
        }
        
        // Split and normalize
        return tokenize(cleaned, language: language)
            .filter { !$0.isEmpty && $0 != "\n" }
    }

    /// Lowercase a word and strip surrounding punctuation, keeping inner apostrophes.
    /// Smart quotes typed by the iOS keyboard are folded to the straight apostrophe
    /// Whisper produces, so "don’t" in a script matches "don't" from speech.
    static func normalizeWord(_ word: String, language: ScriptLanguage = .english) -> String {
        var cleaned = word.lowercased()
        cleaned = cleaned.replacingOccurrences(of: "[\u{2018}\u{2019}\u{02BC}`´]", with: "'", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"^[^\w']+"#, with: "", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"[^\w']+$"#, with: "", options: .regularExpression)
        // A bare quote mark is punctuation, not a word
        if cleaned.allSatisfy({ $0 == "'" }) {
            return ""
        }
        switch language {
        case .english, .spanish, .french, .german:
            // A script typed without its accents ("esta" for "está") is still the same word aloud.
            cleaned = cleaned.folding(options: .diacriticInsensitive, locale: nil)
        case .korean:
            // Each syllable block is split into its letters, so a word that is
            // one letter off still counts as close, as it does in English.
            cleaned = cleaned.decomposedStringWithCanonicalMapping
        case .japanese, .chinese:
            break
        }
        return cleaned
    }
}
