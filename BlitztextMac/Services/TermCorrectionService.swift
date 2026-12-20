import Foundation

/// Puts the user's own terms ("Eigennamen") back into a finished transcript.
///
/// Most local engines (Cohere, WhisperKit) take no vocabulary at all, so a coined word such
/// as "zentr" comes back spelled the way it sounds, as "Center". This pass compares every
/// word, and every pair of neighbouring words, with the terms by sound (Kölner Phonetik)
/// and replaces a match with the term as the user wrote it.
///
/// Sounding alike is not enough on its own: "Sender" sounds like "zentr" too. A match must
/// also be spelled close to the term, unless the term sounds like one letter and the heard
/// word is that term's first letter alone ("Q" for "queue").
enum TermCorrectionService {
    /// Largest share of characters that may differ between heard word and term.
    private static let maximumRelativeDistance = 0.4

    static func corrected(_ text: String, terms: [String]) -> String {
        let candidates = terms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.contains(" ") }
            .compactMap { term -> Candidate? in
                let code = colognePhonetics(term)
                guard !code.isEmpty else { return nil }
                return Candidate(term: term, lowercased: term.lowercased(), code: code)
            }
        guard !candidates.isEmpty else { return text }

        let words = wordRanges(in: text)
        guard !words.isEmpty else { return text }

        var replacements: [(Range<String.Index>, String)] = []
        var index = 0
        while index < words.count {
            // Two heard words first ("Zen Ter"), then one.
            if index + 1 < words.count,
               onlySpaceBetween(words[index], words[index + 1], in: text) {
                let joined = String(text[words[index]]) + String(text[words[index + 1]])
                if let term = match(joined, among: candidates, isSingleWordSpan: false) {
                    replacements.append((words[index].lowerBound..<words[index + 1].upperBound, term))
                    index += 2
                    continue
                }
            }
            let word = String(text[words[index]])
            if let term = match(word, among: candidates, isSingleWordSpan: true), term != word {
                replacements.append((words[index], term))
            }
            index += 1
        }

        var result = text
        for (range, term) in replacements.reversed() {
            result.replaceSubrange(range, with: term)
        }
        return result
    }

    // MARK: - Matching

    private struct Candidate {
        let term: String
        let lowercased: String
        let code: String
    }

    private static func match(_ heard: String, among candidates: [Candidate], isSingleWordSpan: Bool) -> String? {
        let lowered = heard.lowercased()
        if let exact = candidates.first(where: { $0.lowercased == lowered }) {
            return exact.term
        }
        let code = colognePhonetics(heard)
        guard !code.isEmpty else { return nil }

        for candidate in candidates where candidate.code == code {
            if candidate.code.count == 1 {
                // A one-sound term ("queue" → "4") only replaces its own first letter standing
                // alone ("Q"), never another letter ("Vitamin K") or a word ("Kai", "Kuh").
                if isSingleWordSpan, heard.count == 1, lowered.first == candidate.lowercased.first {
                    return candidate.term
                }
                continue
            }
            guard heard.count >= 2 else { continue }
            let distance = levenshtein(lowered, candidate.lowercased)
            let longest = max(lowered.count, candidate.lowercased.count)
            if Double(distance) / Double(longest) <= maximumRelativeDistance {
                return candidate.term
            }
        }
        return nil
    }

    private static func wordRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var start: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let isWordCharacter = text[index].isLetter || text[index].isNumber
            if isWordCharacter, start == nil {
                start = index
            } else if !isWordCharacter, let wordStart = start {
                ranges.append(wordStart..<index)
                start = nil
            }
            index = text.index(after: index)
        }
        if let wordStart = start {
            ranges.append(wordStart..<text.endIndex)
        }
        return ranges
    }

    private static func onlySpaceBetween(_ first: Range<String.Index>, _ second: Range<String.Index>, in text: String) -> Bool {
        let gap = text[first.upperBound..<second.lowerBound]
        return !gap.isEmpty && gap.allSatisfy { $0 == " " }
    }

    private static func levenshtein(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs), b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    // MARK: - Kölner Phonetik

    /// The Cologne phonetic code of a word: German-sounding spellings of the same word get
    /// the same digits ("Center" and "zentr" are both 8627).
    static func colognePhonetics(_ word: String) -> String {
        let letters: [Character] = word.uppercased().flatMap { character -> [Character] in
            switch character {
            case "Ä": return ["A"]
            case "Ö": return ["O"]
            case "Ü": return ["U"]
            case "ß": return ["S", "S"]
            default: return character.isLetter && character.isASCII ? [character] : []
            }
        }
        guard !letters.isEmpty else { return "" }

        var digits: [Character] = []
        for (index, letter) in letters.enumerated() {
            let previous: Character? = index > 0 ? letters[index - 1] : nil
            let next: Character? = index + 1 < letters.count ? letters[index + 1] : nil
            switch letter {
            case "A", "E", "I", "J", "O", "U", "Y":
                digits.append("0")
            case "H":
                continue
            case "B":
                digits.append("1")
            case "P":
                digits.append(next == "H" ? "3" : "1")
            case "D", "T":
                digits.append(next.map { "CSZ".contains($0) } == true ? "8" : "2")
            case "F", "V", "W":
                digits.append("3")
            case "G", "K", "Q":
                digits.append("4")
            case "C":
                if let previous {
                    let afterSibilant = "SZ".contains(previous)
                    let hardFollows = next.map { "AHKOQUX".contains($0) } ?? false
                    digits.append(!afterSibilant && hardFollows ? "4" : "8")
                } else {
                    digits.append(next.map { "AHKLOQRUX".contains($0) } == true ? "4" : "8")
                }
            case "X":
                if let previous, "CKQ".contains(previous) {
                    digits.append("8")
                } else {
                    digits.append(contentsOf: ["4", "8"])
                }
            case "L":
                digits.append("5")
            case "M", "N":
                digits.append("6")
            case "R":
                digits.append("7")
            case "S", "Z":
                digits.append("8")
            default:
                continue
            }
        }

        var collapsed: [Character] = []
        for digit in digits where collapsed.last != digit {
            collapsed.append(digit)
        }
        return String(collapsed.enumerated().compactMap { index, digit in
            digit == "0" && index > 0 ? nil : digit
        })
    }
}
