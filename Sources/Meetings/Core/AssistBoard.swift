import Foundation

/// One thing the assistant shows.
struct AssistCard: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// Words for the user to say to a question they were asked.
        case answer
        /// A question worth asking.
        case suggestion
        /// Something the user asked the assistant.
        case asked
        /// From the brief: something that should have come up by now.
        case reminder
        /// Sent to, or posted by, the user's own chat.
        case chat
    }
    enum State: Equatable, Sendable { case working, done, failed(String) }

    var id = UUID()
    var kind: Kind
    /// The question.
    var title: String
    var text = ""
    var sources: [String] = []
    var state: State = .done
    /// Meeting time.
    var time: TimeInterval
    /// The checklist item a reminder is about.
    var goal: UUID?
    var startedAt = Date()
}

/// The cards on show and the rules for adding and dropping them.
struct AssistBoard: Equatable {
    private static let maxCards = 40
    /// More than this and they stop being read.
    private static let maxSuggestions = 2
    /// A suggestion about something said this long ago has been overtaken.
    private static let suggestionLife: TimeInterval = 240
    /// An answer is being read out for about this long: nothing may push it down.
    private static let readingTime: TimeInterval = 30

    /// Newest first.
    private(set) var cards: [AssistCard] = []
    /// Every question ever suggested or answered here, dismissed or not.
    private(set) var history: [String] = []

    /// False if the same thing was there before.
    mutating func add(_ card: AssistCard) -> Bool {
        if card.kind == .answer || card.kind == .suggestion {
            guard !history.contains(where: { AssistQuestions.isSame($0, card.title) }) else { return false }
            history.append(card.title)
        }
        insert(card, now: card.time)
        let extra = [AssistCard.Kind.suggestion, .reminder].flatMap { kind in
            cards.filter { $0.kind == kind }.dropFirst(Self.maxSuggestions).map(\.id)
        }
        cards.removeAll { extra.contains($0.id) }
        if cards.count > Self.maxCards { cards.removeLast(cards.count - Self.maxCards) }
        return true
    }

    private mutating func insert(_ card: AssistCard, now: TimeInterval) {
        let isUrgent = card.kind == .answer || card.kind == .asked
        let isReading = cards.first.map { $0.kind == .answer && now - $0.time < Self.readingTime } ?? false
        cards.insert(card, at: isReading && !isUrgent ? 1 : 0)
    }

    /// Brings a card that has news back into view.
    mutating func raise(_ id: UUID, now: TimeInterval) {
        guard let card = cards.first(where: { $0.id == id }), cards.first?.id != id else { return }
        cards.removeAll { $0.id == id }
        insert(card, now: now)
    }

    mutating func update(_ id: UUID, _ change: (inout AssistCard) -> Void) {
        guard let index = cards.firstIndex(where: { $0.id == id }) else { return }
        change(&cards[index])
    }

    mutating func remove(_ id: UUID) { cards.removeAll { $0.id == id } }

    /// Forgets a question as well, so it can be answered when it comes up again.
    mutating func withdraw(_ id: UUID) {
        guard let card = cards.first(where: { $0.id == id }) else { return }
        remove(id)
        history.removeAll { $0 == card.title }
    }

    /// Drops suggestions the user has just asked, and old ones.
    mutating func tidy(now: TimeInterval, saidByUser: String, settled: Set<UUID> = []) {
        let sentences = AssistQuestions.sentences(of: saidByUser)
        cards.removeAll { card in
            if let goal = card.goal, settled.contains(goal) { return true }
            guard card.kind == .suggestion || card.kind == .reminder else { return false }
            if card.kind == .reminder { return sentences.contains { AssistQuestions.isSame($0, card.title) } }
            return now - card.time > Self.suggestionLife
                || sentences.contains { AssistQuestions.isSame($0, card.title) }
        }
    }
}

/// Decides when a look at the conversation is worth a request. Entry-level plans allow
/// about a hundred requests a day, so some are always kept for questions.
struct AssistPacer: Equatable {
    static let minimumInterval: TimeInterval = 40
    static let minimumWords = 35
    /// Requests left alone for answers.
    static let reserve = 20
    /// How much more meeting the rest of the day's requests should last for.
    static let horizon: TimeInterval = 2 * 3600

    private var lastRun: TimeInterval?
    private var wordsAtLastRun = 0
    /// Requests left today, when the service says.
    var remaining: Int?
    private var blockedUntil: TimeInterval = 0

    var isSavingRequests: Bool { remaining.map { $0 <= Self.reserve } ?? false }

    var interval: TimeInterval {
        guard let remaining else { return Self.minimumInterval }
        return max(Self.minimumInterval, min(180, Self.horizon / Double(max(1, remaining - Self.reserve))))
    }

    /// `now` is any steady clock; `words` counts everything said so far.
    func shouldRun(now: TimeInterval, words: Int) -> Bool {
        guard now >= blockedUntil, !isSavingRequests, words - wordsAtLastRun >= Self.minimumWords else { return false }
        return lastRun.map { now - $0 >= interval } ?? true
    }

    mutating func started(now: TimeInterval, words: Int) {
        lastRun = now
        wordsAtLastRun = words
    }

    mutating func block(until time: TimeInterval) { blockedUntil = max(blockedUntil, time) }
}
