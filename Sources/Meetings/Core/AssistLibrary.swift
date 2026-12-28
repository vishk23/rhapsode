import Foundation

/// What the assistant may look things up in: the user's reference files and the notes of
/// earlier meetings. Plain word search (BM25), which needs no model and answers at once.
struct AssistLibrary: Sendable {
    struct Passage: Sendable, Equatable {
        /// What the user would call it: "pricing.md", or a meeting's title and date.
        let source: String
        let text: String
    }

    private struct Entry: Sendable {
        let passage: Passage
        let counts: [String: Int]
        let length: Int
    }

    private var entries: [Entry] = []
    private var documentFrequency: [String: Int] = [:]
    private var totalLength = 0

    var isEmpty: Bool { entries.isEmpty }
    var count: Int { entries.count }

    init(_ passages: [Passage] = []) {
        for passage in passages {
            // The source counts too: "what did we agree with Northwind" names a meeting.
            let terms = Self.terms(of: passage.source + "\n" + passage.text)
            guard !terms.isEmpty else { continue }
            var counts: [String: Int] = [:]
            for term in terms { counts[term, default: 0] += 1 }
            for term in counts.keys { documentFrequency[term, default: 0] += 1 }
            totalLength += terms.count
            entries.append(Entry(passage: passage, counts: counts, length: terms.count))
        }
    }

    /// Best first. Empty when nothing really matches: a weak passage misleads the model.
    func search(_ query: String, limit: Int = 4) -> [Passage] {
        let query = Set(Self.terms(of: query))
        guard !query.isEmpty, !entries.isEmpty else { return [] }
        let average = Double(totalLength) / Double(entries.count)
        let count = Double(entries.count)
        let weights = query.reduce(into: [String: Double]()) { weights, term in
            guard let frequency = documentFrequency[term] else { return }
            weights[term] = log(1 + (count - Double(frequency) + 0.5) / (Double(frequency) + 0.5))
        }
        let rare = log(1 + count / 8)
        var scored: [(score: Double, index: Int)] = []
        for (index, entry) in entries.enumerated() {
            var score = 0.0
            var matched = 0
            for (term, weight) in weights {
                guard let times = entry.counts[term].map(Double.init) else { continue }
                matched += 1
                score += weight * times * 2.2 / (times + 1.2 * (0.25 + 0.75 * Double(entry.length) / average))
            }
            // One shared word is a coincidence unless few passages have it.
            if matched >= min(2, query.count) || matched == 1 && score >= rare { scored.append((score, index)) }
        }
        scored.sort { $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score }
        guard let best = scored.first?.score else { return [] }
        return scored.prefix(limit).filter { $0.score >= best * 0.35 }.map { entries[$0.index].passage }
    }

    /// Cuts a document at blank lines into pieces of roughly `size` characters.
    static func passages(from text: String, source: String, size: Int = 700) -> [Passage] {
        var result: [Passage] = []
        var current = ""
        var heading = ""
        func close() {
            let body = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { result.append(Passage(source: source, text: body)) }
            current = ""
        }
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
        for paragraph in text.components(separatedBy: "\n\n") {
            for piece in split(paragraph.trimmingCharacters(in: .whitespacesAndNewlines), size: size) where !piece.isEmpty {
                let isHeading = piece.hasPrefix("#")
                if isHeading || current.count + piece.count > size {
                    close()
                    // A piece cut off from its heading loses its subject.
                    if !isHeading, !heading.isEmpty { current = heading + "\n" }
                }
                if isHeading { heading = String(piece.prefix { $0 != "\n" }) }
                current += piece + "\n"
            }
        }
        close()
        return result
    }

    private static func split(_ paragraph: String, size: Int) -> [String] {
        guard paragraph.count > size else { return [paragraph] }
        var result: [String] = []
        var current = ""
        for word in paragraph.split(whereSeparator: \.isWhitespace) {
            // Some languages and tables have no spaces.
            var rest = word
            while !rest.isEmpty {
                let piece = rest.prefix(size)
                rest = rest.dropFirst(size)
                if !current.isEmpty, current.count + piece.count >= size {
                    result.append(current)
                    current = ""
                }
                current += (current.isEmpty ? "" : " ") + piece
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// People ask with other words than documents use. Only pairs that matter in calls and
    /// hardly ever mean something else.
    private static let sameMeaning: [String: String] = {
        let groups = [
            ["price", "prices", "pricing", "priced", "cost", "costs", "fee", "fees", "charge", "charges", "expensive"],
            ["pilot", "pilots", "trial", "trials"],
            ["timeline", "timelines", "schedule", "deadline", "deadlines"],
            ["integration", "integrations", "integrate", "integrates", "connect", "connects", "connector"],
            ["discount", "discounts", "discounted", "cheaper"],
            ["contract", "contracts", "agreement", "agreements"],
            ["customer", "customers", "client", "clients"],
            ["security", "secure", "compliance", "compliant", "certified", "certification"],
            ["cancel", "cancels", "cancellation", "refund", "refunds"],
        ]
        return groups.reduce(into: [:]) { result, group in for word in group { result[word] = group[0] } }
    }()

    static func terms(of text: String) -> [String] {
        AssistQuestions.words(of: text).compactMap { word in
            guard !AssistQuestions.stopWords.contains(word) else { return nil }
            if let common = sameMeaning[word] { return common }
            // Enough stemming for plurals; anything cleverer merges words that differ.
            if word.count > 4, word.hasSuffix("ies") { return word.dropLast(3) + "y" }
            if word.count > 3, word.hasSuffix("s"), !word.hasSuffix("ss") { return String(word.dropLast()) }
            return word
        }
    }
}
