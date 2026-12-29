import Foundation

/// What was prepared for a call: who does the asking, what has to come up, and what the user
/// has confirmed about themselves. Usually written with the user in a Claude or Codex chat.
public struct MeetingBrief: Codable, Identifiable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable {
        /// The user finds things out: a client or discovery call.
        case asking
        /// The user is asked: an interview or a pitch.
        case answering
    }

    public struct Fact: Codable, Equatable, Sendable {
        public var id: String
        public var text: String
        /// Only facts the user confirmed are ever put in front of them as something to say.
        public var confirmed: Bool
    }

    public struct Answer: Codable, Equatable, Sendable {
        public var question: String
        /// Other ways the same thing may be asked.
        public var variants: [String]
        /// An opening line to say as it is.
        public var say: String
        /// A few words each, to talk from.
        public var cues: [String]
    }

    public var id: String
    public var title: String
    public var role: Role
    public var minutes: Int?
    public var background: String
    public var items: [MeetingGoal]
    public var facts: [Fact]
    public var answers: [Answer]
    /// Things that must not be said.
    public var avoid: [String]
    public var updatedAt: Date

    var confirmedFacts: [Fact] { facts.filter(\.confirmed) }

    /// The prepared answer to this very question, if there is one. Strict, because it is shown
    /// at once: anything less certain is left to the model.
    func answer(to question: String) -> Answer? {
        let asked = Self.subject(of: question)
        guard !asked.isEmpty else { return nil }
        let scored = answers.map { answer -> (Answer, Double) in
            let best = ([answer.question] + answer.variants).map { wording -> Double in
                let prepared = Self.subject(of: wording)
                return prepared.isEmpty ? 0 : Double(prepared.intersection(asked).count) / Double(prepared.union(asked).count)
            }.max() ?? 0
            return (answer, best)
        }
        guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= 0.6 else { return nil }
        // Two that fit equally well: neither is certain.
        return scored.filter { $0.1 == best.1 }.count == 1 ? best.0 : nil
    }

    private static func subject(of question: String) -> Set<String> {
        Set(AssistLibrary.terms(of: question)).subtracting(filler)
    }

    /// Words that say a question is coming and not what it is about.
    private static let filler: Set<String> = [
        "tell", "talk", "walk", "time", "describe", "explain", "example", "through", "give", "share", "then",
        "okay", "ok", "well", "now", "maybe", "please", "um", "uh", "you've", "you're", "let's", "bit", "little",
    ]

    /// Background and prepared answers, for looking things up when the user asks the questions.
    var passages: [AssistLibrary.Passage] {
        AssistLibrary.passages(from: background, source: "your brief")
            + confirmedFacts.map { .init(source: "your brief", text: $0.text) }
            + answers.map { .init(source: "your brief", text: "\($0.question)\n\($0.cardText)") }
    }
}

extension MeetingBrief.Answer {
    var cardText: String {
        ((say.isEmpty ? [] : [say]) + cues.map { "- " + $0 }).joined(separator: "\n")
    }
}

// MARK: - From a chat

extension MeetingBrief {
    struct Problem: Error, Equatable { let message: String }

    /// Reads what a chat sent. Anything unusable is an error it can put right; anything the
    /// user should look at comes back as a warning.
    static func parse(_ json: [String: Any], now: Date = Date()) throws -> (brief: MeetingBrief, warnings: [String]) {
        func text(_ value: Any?, _ limit: Int) -> String {
            String((value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
        }
        func texts(_ value: Any?, _ limit: Int, _ count: Int) -> [String] {
            (value as? [Any] ?? []).prefix(count).map { text($0, limit) }.filter { !$0.isEmpty }
        }
        func objects(_ key: String, _ count: Int) throws -> [[String: Any]] {
            guard let value = json[key], !(value is NSNull) else { return [] }
            guard let list = value as? [[String: Any]] else { throw Problem(message: "\"\(key)\" must be a list of objects.") }
            guard list.count <= count else { throw Problem(message: "\"\(key)\" can hold \(count) at most. Keep the ones that matter.") }
            return list
        }
        func minutes(_ value: Any?) -> Double? {
            guard let number = (value as? NSNumber)?.doubleValue, number > 0, number <= 600 else { return nil }
            return number
        }

        let title = text(json["title"], 120)
        guard !title.isEmpty else { throw Problem(message: "The brief needs a title.") }
        guard let role = Role(rawValue: text(json["role"], 20)) else {
            throw Problem(message: "\"role\" must be \"asking\" (the user finds things out) or \"answering\" (the user is asked).")
        }
        var warnings: [String] = []

        let items = try objects("items", 40).compactMap { item -> MeetingGoal? in
            let what = text(item["text"], 300)
            guard !what.isEmpty else { return nil }
            var goal = MeetingGoal(text: what)
            guard let kind = MeetingGoal.Kind(rawValue: text(item["kind"], 10)), kind != .owe else {
                throw Problem(message: "Item \"\(what.prefix(60))\": \"kind\" must be \"ask\", \"say\" or \"expect\".")
            }
            goal.kind = kind
            goal.doneWhen = text(item["done_when"], 200).nonEmpty
            goal.followUp = text(item["follow_up"], 250).nonEmpty
            goal.surfaceBy = minutes(item["surface_by_min"])
            if kind == .expect, goal.followUp == nil {
                warnings.append("\"\(what.prefix(60))\" has no follow_up: what should the user ask if it never comes up?")
            }
            return goal
        }

        var used: Set<String> = []
        let facts = try objects("facts", 60).enumerated().compactMap { index, item -> Fact? in
            let what = text(item["text"], 200)
            guard !what.isEmpty else { return nil }
            var id = text(item["id"], 20).nonEmpty ?? "f\(index + 1)"
            while !used.insert(id).inserted { id += "'" }
            return Fact(id: id, text: what, confirmed: item["confirmed"] as? Bool ?? false)
        }
        let unconfirmed = facts.filter { !$0.confirmed }
        if !unconfirmed.isEmpty {
            warnings.append("Not confirmed by the user, so never shown in a call: \(unconfirmed.map(\.id).joined(separator: ", ")).")
        }

        let known = AssistQuestions.words(of: facts.filter(\.confirmed).map(\.text).joined(separator: " "))
        let answers = try objects("answers", 40).compactMap { item -> Answer? in
            let answer = Answer(
                question: text(item["question"], 300), variants: texts(item["variants"], 300, 8),
                say: text(item["say"], 220), cues: texts(item["cues"], 90, 4))
            guard !answer.question.isEmpty, !answer.cardText.isEmpty else { return nil }
            if role == .answering {
                let numbers = AssistQuestions.words(of: answer.cardText).filter { $0.contains(where: \.isNumber) }
                let loose = numbers.filter { !known.contains($0) }
                if !loose.isEmpty {
                    warnings.append("The answer to \"\(answer.question.prefix(60))\" says \(loose.joined(separator: ", ")), which no confirmed fact contains. Check it with the user.")
                }
            }
            return answer
        }

        if items.isEmpty, facts.isEmpty, answers.isEmpty { throw Problem(message: "The brief is empty: add items, facts or answers.") }
        if role == .answering, facts.allSatisfy({ !$0.confirmed }) {
            warnings.append("Without confirmed facts the assistant can only say \"not in your facts\" about the user.")
        }
        let brief = MeetingBrief(
            id: fileSafe(text(json["id"], 60)) ?? UUID().uuidString.lowercased(), title: title, role: role,
            minutes: minutes(json["minutes"]).map { Int($0) }, background: text(json["background"], 12000), items: items,
            facts: facts, answers: answers, avoid: texts(json["avoid"], 200, 20), updatedAt: now)
        return (brief, warnings)
    }

    /// Ids name files.
    static func fileSafe(_ id: String) -> String? {
        let clean = id.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        return clean == id.lowercased() && !clean.isEmpty ? clean : nil
    }

    /// As a chat would send it back.
    var json: [String: Any] {
        var result: [String: Any] = ["id": id, "title": title, "role": role.rawValue]
        if let minutes { result["minutes"] = minutes }
        if !background.isEmpty { result["background"] = background }
        if !avoid.isEmpty { result["avoid"] = avoid }
        result["items"] = items.map { item -> [String: Any] in
            var json: [String: Any] = ["kind": (item.kind ?? .ask).rawValue, "text": item.text]
            json["done_when"] = item.doneWhen
            json["follow_up"] = item.followUp
            json["surface_by_min"] = item.surfaceBy
            return json
        }
        result["facts"] = facts.map { ["id": $0.id, "text": $0.text, "confirmed": $0.confirmed] as [String: Any] }
        result["answers"] = answers.map {
            ["question": $0.question, "variants": $0.variants, "say": $0.say, "cues": $0.cues] as [String: Any]
        }
        return result
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// Briefs on disk, one file each, so a damaged one costs only itself.
struct BriefStore: Sendable {
    static let limit = 200
    let directory: URL

    init(baseDirectory: URL) { directory = baseDirectory.appendingPathComponent("Briefs", isDirectory: true) }

    /// Newest first.
    func loadAll() -> [MeetingBrief] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file),
                  var brief = try? JSONDecoder.meetings.decode(MeetingBrief.self, from: data) else { return nil }
            brief.id = file.deletingPathExtension().lastPathComponent
            return brief
        }
        .sorted { $0.updatedAt > $1.updatedAt }
    }

    func save(_ brief: MeetingBrief) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder.meetings.encode(brief).write(to: file(brief.id), options: .atomic)
    }

    func moveToTrash(_ id: String) throws { try FileManager.default.trashItem(at: file(id), resultingItemURL: nil) }

    private func file(_ id: String) -> URL { directory.appendingPathComponent(id + ".json") }
}
