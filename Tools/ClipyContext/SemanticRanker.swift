import Foundation

struct SemanticRanker {
    struct Entry {
        // nil is the explicit no-match hypothesis.
        let term: String?
        let vector: [Double]
    }

    private let mean: [Double]
    private let entries: [Entry]

    init?(entries: [Entry]) {
        guard let dimension = entries.first?.vector.count, dimension > 0 else { return nil }
        let normalized: [Entry] = entries.compactMap { entry in
            guard entry.vector.count == dimension, let vector = Self.normalized(entry.vector) else { return nil }
            return Entry(term: entry.term, vector: vector)
        }
        guard !normalized.isEmpty else { return nil }

        var mean = Array(repeating: 0.0, count: dimension)
        for entry in normalized {
            for index in mean.indices { mean[index] += entry.vector[index] }
        }
        mean = mean.map { $0 / Double(normalized.count) }
        self.mean = mean
        self.entries = normalized.compactMap { entry in
            guard let vector = Self.normalized(zip(entry.vector, mean).map(-)) else { return nil }
            return Entry(term: entry.term, vector: vector)
        }
        if self.entries.isEmpty { return nil }
    }

    func candidate(for vector: [Double]) -> String? {
        guard vector.count == mean.count, let vector = Self.normalized(vector),
              let query = Self.normalized(zip(vector, mean).map(-)) else { return nil }

        var scores: [String?: Double] = [:]
        for entry in entries {
            let score = zip(query, entry.vector).map(*).reduce(0, +)
            if score > scores[entry.term, default: -.infinity] { scores[entry.term] = score }
        }
        return Self.candidate(from: scores)
    }

    static func candidate(from scores: [String?: Double]) -> String? {
        let ordered = scores.sorted { $0.value > $1.value }
        guard let first = ordered.first, let name = first.key, first.value >= 0.32 else { return nil }
        if ordered.count > 1 && first.value - ordered[1].value < 0.02 { return nil }
        return name
    }

    private static func normalized(_ values: [Double]) -> [Double]? {
        let norm = values.map { $0 * $0 }.reduce(0, +).squareRoot()
        guard norm.isFinite, norm > 1e-12 else { return nil }
        return values.map { $0 / norm }
    }
}
