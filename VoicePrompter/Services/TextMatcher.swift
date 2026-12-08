//
//  TextMatcher.swift
//  VoicePrompter
//
//  Created by jclaan on 12/21/25.
//

import Foundation

struct MatchingConfig {
    var maxFuzzyDistance: Int
    var maxSingleWordJump: Int
    var maxPhraseJump: Int
    var acceptanceThreshold: Double
    var minPhraseConfidence: Double
    var lookForwardWindow: Int

    static func forMode(_ mode: TrackingMode) -> MatchingConfig {
        switch mode {
        case .strict:
            return MatchingConfig(
                maxFuzzyDistance: 1,
                maxSingleWordJump: 2,
                maxPhraseJump: 8,
                acceptanceThreshold: 0.55,
                minPhraseConfidence: 0.75,
                lookForwardWindow: 12
            )
        case .mix:
            return MatchingConfig(
                maxFuzzyDistance: 2,
                maxSingleWordJump: 5,
                maxPhraseJump: 15,
                acceptanceThreshold: 0.4,
                minPhraseConfidence: 0.6,
                lookForwardWindow: 20
            )
        case .loose:
            return MatchingConfig(
                maxFuzzyDistance: 3,
                maxSingleWordJump: 10,
                maxPhraseJump: 30,
                acceptanceThreshold: 0.25,
                minPhraseConfidence: 0.4,
                lookForwardWindow: 35
            )
        }
    }
}

struct MatchDebugInfo {
    let transcribedWords: [String]
    let bestMatchIndex: Int?
    let bestConfidence: Double
    let searchRange: ClosedRange<Int>
    let scriptWordsInRange: [String]
    let proximityBonus: Double
}

/// Where a transcribed phrase landed in the script.
struct MatchResult: Equatable {
    /// First script word of the matched phrase.
    let startIndex: Int
    /// Last script word that matched: the word the speaker has reached.
    let endIndex: Int
    let confidence: Double
    let matchedWords: Int
}

class TextMatcher {
    private var scriptWords: [String] = []      // Normalized words for matching
    private var displayWords: [String] = []     // Original words for display (same count)
    private var wordIndex: [String: [Int]] = [:] // Script positions of each normalized word
    private var currentPosition: Int = 0
    private var consecutiveMisses = 0
    private var language: ScriptLanguage = .english
    private var trackingMode: TrackingMode = .mix
    var lastDebugInfo: MatchDebugInfo?

    // Configuration (defaults to Mix mode)
    private var config = MatchingConfig.forMode(.mix)
    private var minPhraseWordsForJump = 2  // Need at least this many matching words to jump

    // After this many windows with no match near the current position, the
    // speaker has probably skipped ahead or gone back; search the whole script
    // but only accept a long, confident phrase.
    private let missesBeforeGlobalSearch = 2
    private var globalMinMatchedWords = 3
    /// Japanese morphemes and Chinese characters are shorter than words: a
    /// second and a half of speech holds about twice as many, and each one
    /// says less about where the speaker is. Distances and the evidence asked
    /// for are doubled for them.
    private var unitScale = 1
    private let globalMinConfidence = 0.75

    /// Markers keep the display and match arrays aligned but are never spoken:
    /// "\n" is a line break and "" is a punctuation-only word such as "—".
    static func isMarker(_ word: String) -> Bool {
        word == "\n" || word.isEmpty
    }

    func configure(for mode: TrackingMode) {
        trackingMode = mode
        unitScale = language.isWrittenWithoutSpaces ? 2 : 1
        var scaled = MatchingConfig.forMode(mode)
        scaled.maxSingleWordJump *= unitScale
        scaled.maxPhraseJump *= unitScale
        scaled.lookForwardWindow *= unitScale
        // Korean is compared letter by letter inside each syllable block, and a
        // word has about twice as many of those as an English word has letters.
        if language == .korean { scaled.maxFuzzyDistance += 1 }
        config = scaled
        minPhraseWordsForJump = 2 * unitScale
        globalMinMatchedWords = language.isWrittenWithoutSpaces ? 5 : 3
        print("🎛️ TextMatcher configured for \(mode.rawValue) mode")
    }
    
    func loadScript(_ plainText: String, language: ScriptLanguage = .english) {
        self.language = language
        configure(for: trackingMode)
        // One pass gives the display words and their match tokens, index for index.
        let units = MarkdownParser.units(in: plainText, language: language)
        displayWords = units.map(\.display)
        scriptWords = units.map(\.token)
        currentPosition = 0
        
        // Verify alignment
        if displayWords.count != scriptWords.count {
            print("⚠️ Word count mismatch! Display: \(displayWords.count), Match: \(scriptWords.count)")
            // Fallback to simpler tokenization
            scriptWords = displayWords.map { $0.lowercased() }
        }
        
        wordIndex = [:]
        for (index, word) in scriptWords.enumerated() where !Self.isMarker(word) {
            wordIndex[word, default: []].append(index)
        }
        consecutiveMisses = 0

        print("📜 Loaded script with \(scriptWords.count) words")
        print("📜 First 10 words: \(scriptWords.prefix(10).joined(separator: ", "))")
    }
    
    /// Find best match for transcribed text in the script
    /// Uses proximity-weighted scoring to prevent jumping ahead
    func findMatch(transcribedText: String) -> MatchResult? {
        let transcribedWords = MarkdownParser.tokenizeTranscription(transcribedText, language: language)
        guard !transcribedWords.isEmpty else {
            print("⚠️ No transcribed words to match")
            return nil
        }
        
        print("🔍 Matching transcribed words: \(transcribedWords)")
        print("🔍 Current position: \(currentPosition)")
        
        // Search window: look back a bit and forward
        let lookBack = 3 * unitScale
        let lookForward = config.lookForwardWindow
        let startIndex = max(0, currentPosition - lookBack)
        let endIndex = min(scriptWords.count, currentPosition + lookForward)
        
        guard startIndex < endIndex else {
            print("⚠️ Invalid search range: \(startIndex)..<\(endIndex)")
            return nil
        }
        
        let scriptWordsInRange = Array(scriptWords[startIndex..<endIndex])
        print("🔍 Searching script words [\(startIndex)...\(endIndex-1)]: \(scriptWordsInRange.prefix(10).joined(separator: ", "))...")
        
        var bestMatch: (start: Int, end: Int, confidence: Double, matchedWords: Int, proximityBonus: Double)? = nil
        
        // Score each potential starting position (skip markers)
        for scriptIndex in startIndex..<endIndex {
            if Self.isMarker(scriptWords[scriptIndex]) {
                continue
            }
            
            let result = scoreMatch(
                transcribedWords: transcribedWords,
                scriptStartIndex: scriptIndex
            )
            
            // One fuzzy hit out of several heard words is noise, not position:
            // with the proximity bonus it used to be enough to creep forward
            // while the speaker was improvising.
            guard result.matchedWords >= requiredMatches(heard: transcribedWords.count) else { continue }
            
            // Calculate proximity bonus - positions closer to current get bonus
            let distance = abs(scriptIndex - currentPosition)
            let proximityBonus = calculateProximityBonus(distance: distance, matchedWords: result.matchedWords)
            
            // Check if this jump is allowed
            let jumpDistance = scriptIndex - currentPosition
            let isAllowedJump = isJumpAllowed(
                jumpDistance: jumpDistance,
                matchedWords: result.matchedWords,
                confidence: result.confidence
            )
            
            guard isAllowedJump else {
                print("🚫 Jump to \(scriptIndex) rejected (distance: \(jumpDistance), matched: \(result.matchedWords))")
                continue
            }
            
            // Final score combines match confidence with proximity
            let finalScore = result.confidence + proximityBonus
            
            if finalScore > 0.3 {
                print("📊 Position \(scriptIndex): conf=\(String(format: "%.2f", result.confidence)), prox=\(String(format: "%.2f", proximityBonus)), final=\(String(format: "%.2f", finalScore)), words=\(result.matchedWords)")
            }
            
            if bestMatch == nil || finalScore > (bestMatch!.confidence + bestMatch!.proximityBonus) {
                bestMatch = (scriptIndex, result.lastMatchedIndex, result.confidence, result.matchedWords, proximityBonus)
            }
        }
        
        // Update debug info
        lastDebugInfo = MatchDebugInfo(
            transcribedWords: transcribedWords,
            bestMatchIndex: bestMatch?.start,
            bestConfidence: bestMatch?.confidence ?? 0.0,
            searchRange: startIndex...max(startIndex, endIndex-1),
            scriptWordsInRange: scriptWordsInRange,
            proximityBonus: bestMatch?.proximityBonus ?? 0.0
        )
        
        // Accept match if confidence + proximity is good enough
        if let match = bestMatch {
            let finalScore = match.confidence + match.proximityBonus
            if finalScore > config.acceptanceThreshold {
                print("✅ Best match at index \(match.start)...\(match.end) (conf: \(String(format: "%.2f", match.confidence)), prox: \(String(format: "%.2f", match.proximityBonus)), words: \(match.matchedWords))")
                // Resume after the last word actually heard, not after a count of
                // matches: unmatched words and markers in between were still passed.
                consecutiveMisses = 0
                currentPosition = match.end + 1
                return MatchResult(startIndex: match.start, endIndex: match.end,
                                   confidence: match.confidence, matchedWords: match.matchedWords)
            }
        }

        if consecutiveMisses >= missesBeforeGlobalSearch,
           let resync = globalMatch(transcribedWords: transcribedWords) {
            print("🧭 Re-synced to \(resync.startIndex)...\(resync.endIndex) after \(consecutiveMisses) misses")
            consecutiveMisses = 0
            currentPosition = resync.endIndex + 1
            return resync
        }

        consecutiveMisses += 1
        print("❌ No match found above threshold")
        return nil
    }

    /// Whole-script search, used only once the windowed search has failed
    /// repeatedly. Candidates are anchored on an exact hit of the first or
    /// second heard word so a long script stays cheap to scan.
    private func globalMatch(transcribedWords: [String]) -> MatchResult? {
        guard transcribedWords.count >= globalMinMatchedWords else { return nil }
        var best: (start: Int, end: Int, confidence: Double, matchedWords: Int)?

        let maxDrop = min(2, transcribedWords.count - globalMinMatchedWords + 1)
        for dropCount in 0..<maxDrop {
            let words = Array(transcribedWords.dropFirst(dropCount))
            guard let anchor = words.first, let candidates = wordIndex[anchor] else { continue }
            for start in candidates {
                let result = scoreMatch(transcribedWords: words, scriptStartIndex: start)
                guard result.matchedWords >= globalMinMatchedWords,
                      result.confidence >= globalMinConfidence else { continue }
                let isBetter: Bool
                if let current = best {
                    isBetter = result.confidence > current.confidence ||
                        (result.confidence == current.confidence &&
                         abs(start - currentPosition) < abs(current.start - currentPosition))
                } else {
                    isBetter = true
                }
                if isBetter {
                    best = (start, result.lastMatchedIndex, result.confidence, result.matchedWords)
                }
            }
        }

        guard let best else { return nil }
        return MatchResult(startIndex: best.start, endIndex: best.end,
                           confidence: best.confidence, matchedWords: best.matchedWords)
    }
    
    /// How many units have to match before a window says anything about where
    /// the speaker is. A window with fewer units than that has to match whole.
    private func requiredMatches(heard count: Int) -> Int {
        switch language {
        case .chinese:
            // Single characters compared by sound: the weakest evidence each.
            return min(4, count)
        case .japanese:
            // Three words, or two out of three: windows often end mid-word.
            return min(3, max(2, count - 1), count)
        default:
            return min(2, count)
        }
    }

    /// Calculate how well the transcribed words match at a script position
    /// Skips markers ("\n" and punctuation-only words) when matching
    private func scoreMatch(transcribedWords: [String], scriptStartIndex: Int)
        -> (confidence: Double, matchedWords: Int, lastMatchedIndex: Int) {
        var matchScore = 0.0
        var matchedCount = 0
        var lastMatchedIndex = scriptStartIndex
        var transcribedIndex = 0
        var scriptIndex = scriptStartIndex
        
        // Match transcribed words against script words, skipping markers
        while transcribedIndex < transcribedWords.count && scriptIndex < scriptWords.count {
            let scriptWord = scriptWords[scriptIndex]
            
            if Self.isMarker(scriptWord) {
                scriptIndex += 1
                continue
            }
            
            let transcribedWord = transcribedWords[transcribedIndex]
            
            if transcribedWord == scriptWord {
                matchScore += 1.0
                matchedCount += 1
                lastMatchedIndex = scriptIndex
            } else if scriptIndex + 1 < scriptWords.count,
                      !Self.isMarker(scriptWords[scriptIndex + 1]),
                      transcribedWord == scriptWord + scriptWords[scriptIndex + 1] {
                // Heard as one word what the script writes as two: Korean
                // spacing, a compound, a word cut differently in Japanese.
                matchScore += 1.0
                matchedCount += 2
                scriptIndex += 1
                lastMatchedIndex = scriptIndex
            } else if transcribedIndex + 1 < transcribedWords.count,
                      transcribedWord + transcribedWords[transcribedIndex + 1] == scriptWord {
                // And the other way round: two heard words are one script word.
                matchScore += 2.0
                matchedCount += 2
                transcribedIndex += 1
                lastMatchedIndex = scriptIndex
            } else {
                let distance = levenshteinDistance(transcribedWord, scriptWord)
                let maxLen = max(transcribedWord.unicodeScalars.count, scriptWord.unicodeScalars.count)
                if maxLen > 0 && distance <= config.maxFuzzyDistance && distance < maxLen / 2 {
                    let wordConfidence = 1.0 - (Double(distance) / Double(maxLen))
                    matchScore += wordConfidence
                    matchedCount += 1
                    lastMatchedIndex = scriptIndex
                }
            }
            
            transcribedIndex += 1
            scriptIndex += 1
        }
        
        guard matchedCount > 0 else { return (0.0, 0, scriptStartIndex) }
        
        // Normalize by number of transcribed words
        let confidence = matchScore / Double(transcribedWords.count)
        return (confidence, matchedCount, lastMatchedIndex)
    }
    
    /// Calculate bonus for positions close to current position
    private func calculateProximityBonus(distance rawDistance: Int, matchedWords: Int) -> Double {
        let distance = rawDistance / unitScale
        // Strong bonus for being right at expected position
        if distance == 0 {
            return 0.5
        } else if distance <= 2 {
            return 0.3
        } else if distance <= 5 {
            return 0.15
        } else if distance <= 10 {
            return 0.05
        } else {
            // Penalty for being far away
            return -0.1 * Double(distance - 10) / 10.0
        }
    }
    
    /// Check if a jump of this distance is allowed given match quality
    private func isJumpAllowed(jumpDistance: Int, matchedWords: Int, confidence: Double) -> Bool {
        // Always allow backward movement (user went back)
        if jumpDistance < 0 {
            return true
        }

        // Small forward movement is always ok
        if jumpDistance <= config.maxSingleWordJump {
            return true
        }

        // Medium jump requires multiple matched words with good confidence
        if jumpDistance <= config.maxPhraseJump {
            return matchedWords >= minPhraseWordsForJump && confidence >= config.minPhraseConfidence
        }

        // Large jumps require very strong evidence
        return matchedWords >= 3 * unitScale && confidence >= 0.8
    }
    
    /// Counted in Unicode scalars, so the letters inside a Korean syllable
    /// block count one by one. For Latin text this is the same as characters.
    private func levenshteinDistance(_ s1: String, _ s2: String) -> Int {
        let s1Array = Array(s1.unicodeScalars)
        let s2Array = Array(s2.unicodeScalars)
        let m = s1Array.count
        let n = s2Array.count
        
        if m == 0 { return n }
        if n == 0 { return m }
        
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        
        for i in 0...m {
            dp[i][0] = i
        }
        for j in 0...n {
            dp[0][j] = j
        }
        
        for i in 1...m {
            for j in 1...n {
                if s1Array[i - 1] == s2Array[j - 1] {
                    dp[i][j] = dp[i - 1][j - 1]
                } else {
                    dp[i][j] = min(
                        dp[i - 1][j] + 1,      // deletion
                        dp[i][j - 1] + 1,      // insertion
                        dp[i - 1][j - 1] + 1   // substitution
                    )
                }
            }
        }
        
        return dp[m][n]
    }
    
    func reset() {
        currentPosition = 0
        consecutiveMisses = 0
        lastDebugInfo = nil
    }
    
    func setPosition(_ position: Int) {
        currentPosition = max(0, min(position, scriptWords.count))
        consecutiveMisses = 0
    }
    
    var wordCount: Int {
        scriptWords.count
    }
    
    func getScriptWords() -> [String] {
        return scriptWords
    }
    
    func getDisplayWords() -> [String] {
        return displayWords
    }
    
    func getCurrentPosition() -> Int {
        return currentPosition
    }
}
