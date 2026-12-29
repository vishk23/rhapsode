import Foundation

/// Spots a question the other side has just asked. Local and instant, so an answer can be
/// under way before the user has to start talking. The model may still say there is
/// nothing to answer, so this only has to be cheap and not too eager.
enum AssistQuestions {
    /// The question in the last thing said, or `nil`.
    static func latest(in text: String) -> String? {
        let sentences = sentences(of: text)
        // "How long would that take? Just roughly." The question isn't always the last sentence.
        for sentence in sentences.suffix(2).reversed() where isQuestion(sentence) { return sentence }
        return nil
    }

    /// Everything asked in one go, as one text: "How did you build it? And how big was the team?"
    static func all(in text: String) -> String? {
        guard let last = latest(in: text) else { return nil }
        let questions = sentences(of: text).filter(isQuestion).suffix(4)
        return questions.count > 1 ? questions.joined(separator: " ") : last
    }

    /// "Do you have any questions for us?"
    static func invitesQuestions(_ text: String) -> Bool {
        let plain = words(of: text).joined(separator: " ")
        return ["questions for us", "questions for me", "questions do you have", "anything you'd like to ask", "ask us anything", "want to ask us"]
            .contains(where: plain.contains)
    }

    static func isQuestion(_ sentence: String) -> Bool {
        let words = words(of: sentence)
        guard words.count >= 3 else { return false }
        let plain = words.joined(separator: " ")
        guard !smallTalk.contains(where: plain.contains) else { return false }
        if requests.contains(where: { (" " + plain).contains(" " + $0 + " ") }) { return true }
        guard sentence.hasSuffix("?") else { return false }
        // "It's on the second floor, right?" only wants a nod.
        if let last = words.last, tags.contains(last), !openers.contains(words[0]) { return false }
        return true
    }

    /// Whether two wordings ask the same thing.
    static func isSame(_ first: String, _ second: String) -> Bool {
        let first = keywords(of: first), second = keywords(of: second)
        guard !first.isEmpty, !second.isEmpty else { return first == second }
        let shared = Double(first.intersection(second).count)
        return shared / Double(first.union(second).count) >= 0.6
    }

    static func keywords(of text: String) -> Set<String> {
        Set(words(of: text)).subtracting(stopWords)
    }

    static func words(of text: String) -> [String] {
        MeetingText.folded(text)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map(String.init)
    }

    static func sentences(of text: String) -> [String] {
        var result: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, _ in
            let sentence = sentence?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !sentence.isEmpty { result.append(sentence) }
        }
        return result
    }

    private static let openers: Set<String> = [
        "what", "what's", "how", "how's", "why", "when", "where", "who", "which", "can", "could", "would",
        "will", "do", "does", "did", "is", "are", "should", "have", "has", "any",
    ]
    private static let tags: Set<String> = ["right", "yeah", "huh", "no", "okay", "ok", "correct"]
    private static let requests = [
        "tell me about", "tell us about", "walk me through", "walk us through", "talk me through",
        "curious how", "curious what", "curious whether", "wondering if", "wondering how", "wondering what",
        "what do you think", "can you explain", "could you explain",
    ]
    private static let smallTalk = [
        "can you hear me", "can everyone hear", "can you see my screen", "am i on mute", "you're on mute",
        "how are you", "how's it going", "how was your weekend", "does that make sense", "you know what i mean",
        "can you guys hear", "can you all hear", "can you see it",
    ]
    static let stopWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "of", "to", "in", "on", "at", "for", "with", "by", "from",
        "is", "are", "was", "were", "be", "been", "do", "does", "did", "have", "has", "had", "will", "would",
        "can", "could", "should", "i", "you", "we", "they", "it", "he", "she", "me", "us", "them", "my", "your",
        "our", "their", "this", "that", "these", "those", "there", "what", "how", "when", "where", "who",
        "which", "why", "if", "as", "just", "like", "about", "any", "some", "not", "no", "yes",
    ]
}
