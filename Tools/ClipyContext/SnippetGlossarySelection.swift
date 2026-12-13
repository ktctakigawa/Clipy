import Foundation
import NaturalLanguage

struct SnippetNameMatcher {
    private let text: String
    private let source: NSString
    private let wordBoundaries: Set<Int>

    init(_ text: String) {
        self.text = text
        source = text as NSString
        var boundaries: Set<Int> = [0, source.length]
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        tokenizer.setLanguage(.japanese)
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let match = NSRange(range, in: text)
            boundaries.insert(match.location)
            boundaries.insert(NSMaxRange(match))
            return true
        }
        wordBoundaries = boundaries
    }

    func contains(_ name: String) -> Bool {
        contains(name, where: { _ in true })
    }

    private func contains(_ name: String, where matches: (Range<String.Index>) -> Bool) -> Bool {
        guard !name.isEmpty else { return false }
        let latinName = name.unicodeScalars.contains(where: Self.latinLetter)
        var start = 0
        while start < source.length {
            let extent = NSRange(location: start, length: source.length - start)
            let match = source.range(of: name, options: .literal, range: extent)
            guard match.location != NSNotFound else { return false }
            if let range = Range(match, in: text), text[range].utf8.elementsEqual(name.utf8) {
                let end = NSMaxRange(match)
                if latinName {
                    if !continuesLatinWord(at: match.location - 1) && !continuesLatinWord(at: end) && matches(range) { return true }
                } else if wordBoundaries.contains(match.location) && wordBoundaries.contains(end) && matches(range) {
                    return true
                }
            }
            start = match.location + 1
        }
        return false
    }

    func containsAnnotatedName(_ name: String) -> Bool {
        if text.range(of: "（\(name)）", options: .literal) != nil ||
            text.range(of: "(\(name))", options: .literal) != nil { return true }
        let explanatoryAnnotation = contains(name) { range in
            text[range.upperBound...].prefixMatch(of: /(?:[ \t]*（[^（）\r\n]+）|[ \t]*\([^()\r\n]+\))/) != nil
        }
        return explanatoryAnnotation || (name.unicodeScalars.contains(where: Self.latinLetter) &&
            name.split(whereSeparator: \.isWhitespace).count > 1 && contains(name))
    }

    private func continuesLatinWord(at index: Int) -> Bool {
        guard index >= 0 && index < source.length else { return false }
        let character = source.substring(with: source.rangeOfComposedCharacterSequence(at: index))
        return character.unicodeScalars.contains { scalar in
            scalar == "_" || CharacterSet.decimalDigits.contains(scalar) || Self.latinLetter(scalar)
        }
    }

    private static func latinLetter(_ scalar: Unicode.Scalar) -> Bool {
        ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar) || scalar.properties.name?.hasPrefix("LATIN ") == true
    }
}

enum SnippetSolutionGrounding {
    private static let generalWords: Set<String> = [
        "機能", "仕組み", "内容", "方法", "日時", "日付", "翌日", "当日", "後日",
        "昨日", "今日", "明日", "時刻", "時点", "時間", "可能", "場合", "検討"
    ]

    static func hasRelevantDefinition(for action: String, term: GlossaryTerm) -> Bool {
        let proposalWords = contentWords(action)
        let meaning = term.meaning
        guard !meaning.isEmpty else { return false }
        let definitionWords = contentWords(meaning)
        return proposalWords.count < 3 || definitionWords.count < 3 ||
            proposalWords.intersection(definitionWords).count >= 2
    }

    private static func contentWords(_ text: String) -> Set<String> {
        var words: Set<String> = []
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        tokenizer.setLanguage(.japanese)
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let token = text[range]
            let word = String(token)
            if word.count >= 2, !generalWords.contains(word),
               token.unicodeScalars.contains(where: { $0.properties.isIdeographic || (0x30A1...0x30FA).contains($0.value) }) {
                words.insert(word)
            }
            return true
        }
        return words
    }
}

enum SnippetGlossarySelection {
    static func ranked(_ terms: [GlossaryTerm], for original: String) -> [GlossaryTerm] {
        let query = normalized(original)
        let names = SnippetNameMatcher(query)
        let queryPairs = bigrams(in: query)
        var frequencies: [UInt64: Int] = [:]
        for term in terms {
            let name = bigrams(in: normalized(term.name), limitedTo: queryPairs)
            let definition = bigrams(in: normalized(term.matchingText), limitedTo: queryPairs)
            for pair in Set(name.keys).union(definition.keys) { frequencies[pair, default: 0] += 1 }
        }

        let importance = frequencies.mapValues { frequency in
            let ratio = (Double(terms.count - frequency) + 0.5) / (Double(frequency) + 0.5)
            return Int((1024 * log1p(ratio)).rounded())
        }
        func weight(_ hits: [UInt64: Int]) -> Int {
            hits.reduce(0) { total, hit in
                total + importance[hit.key, default: 0] * min(hit.value, queryPairs[hit.key, default: 0])
            }
        }

        let scored = terms.compactMap { term -> (term: GlossaryTerm, explicit: Bool, score: Int)? in
            let name = normalized(term.name)
            let explicit = names.contains(name)
            let score = 3 * weight(bigrams(in: name, limitedTo: queryPairs))
                + weight(bigrams(in: normalized(term.matchingText), limitedTo: queryPairs))
            return explicit || score > 0 ? (term, explicit, score) : nil
        }
        return scored.sorted {
            if $0.explicit != $1.explicit { return $0.explicit }
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.term.name < $1.term.name
        }.map(\.term)
    }

    private static let japanese = Locale(identifier: "ja_JP")

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: japanese)
    }

    private static func bigrams(in text: String, limitedTo features: [UInt64: Int]? = nil) -> [UInt64: Int] {
        var counts: [UInt64: Int] = [:]
        var previous: UInt64?
        for scalar in text.unicodeScalars {
            guard CharacterSet.alphanumerics.contains(scalar) else { previous = nil; continue }
            let current = UInt64(scalar.value)
            if let previous {
                let pair = previous << 21 | current
                if features == nil || features?[pair] != nil {
                    counts[pair] = min(3, counts[pair, default: 0] + 1)
                }
            }
            previous = current
        }
        return counts
    }
}
