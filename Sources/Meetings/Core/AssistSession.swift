import Combine
import Foundation

/// The assistant during one meeting: reads the live transcript, decides what is worth a
/// request and keeps what is on show. It only ever reads the meeting, and nothing here can
/// throw into or wait on a recording.
@MainActor
final class AssistSession: ObservableObject {
    enum Use: Sendable { case watch, answer }

    struct Reply: Sendable {
        var text: String
        /// Requests left today, when the service says.
        var remaining: Int?
    }

    enum Failure: Error, Equatable {
        case noKey, notAuthorized, offline, unavailable
        case busy(seconds: TimeInterval)

        var message: String {
            switch self {
            case .noKey: "Add an API key in Settings to use the assistant."
            case .notAuthorized: "Your API key wasn't accepted. Check it in Settings."
            case .offline: "You're offline."
            case .unavailable: "No answer came back. Try again."
            case .busy(let seconds):
                seconds < 90 ? "Usage limit reached. Try again in \(max(1, Int(seconds.rounded(.up)))) seconds."
                    : "The service's usage limit was reached. Try again later."
            }
        }

        /// Trying again won't help until the user changes something.
        var needsUser: Bool { self == .noKey || self == .notAuthorized }
    }

    typealias Send = @Sendable (NotesRequest, Use) async throws -> Reply

    @Published private(set) var board = AssistBoard()
    @Published private(set) var goals: [MeetingGoal]
    /// Why the assistant has gone quiet, if it has.
    @Published private(set) var problem: String?
    @Published private(set) var brief: MeetingBrief?
    /// In an interview the user's own questions wait until it is their turn.
    @Published private(set) var isTurnToAsk = false

    var library = AssistLibrary()
    var answersQuestions = true
    /// While false nothing is sent unless the user asks for it.
    var isActive = true {
        didSet { if isActive, !oldValue { look() } }
    }
    var onGoalsChange: (([MeetingGoal]) -> Void)?

    private let about: () -> (title: String, notes: String)
    private let vocabulary: [String]
    private let clock: () -> TimeInterval
    private let send: Send

    private var segments: [TranscriptSegment] = []
    private var pacer = AssistPacer()
    private var watchedUntil: TimeInterval = 0
    private var watch: Task<Void, Never>?
    private var isAnswering = false
    /// Pieces already looked at for a question, with the text they had then.
    private var checked: [UUID: String] = [:]
    private var requests: [UUID: AssistPrompt.Request] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var isStopped = false
    private var reminded: Set<UUID> = []
    private var lastReminder: TimeInterval = -.infinity
    private static let reminderGap: TimeInterval = 45

    /// A question older than this has been dealt with one way or another.
    private static let questionLife: TimeInterval = 25
    /// Once the user has said this much since the question, they are answering it.
    private static let answeringWords = 10

    init(
        goals: [MeetingGoal] = [], brief: MeetingBrief? = nil, vocabulary: [String] = [],
        about: @escaping () -> (title: String, notes: String) = { ("", "") },
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        send: @escaping Send
    ) {
        self.goals = goals
        self.brief = brief
        self.vocabulary = vocabulary
        self.about = about
        self.clock = clock
        self.send = send
    }

    var now: TimeInterval { segments.last?.end ?? 0 }

    /// The whole live transcript so far. Earlier lines may have changed since last time.
    func heard(_ segments: [TranscriptSegment]) {
        guard !isStopped, segments != self.segments else { return }
        self.segments = segments.sorted { $0.start < $1.start }
        var tidied = board
        tidied.tidy(now: now, saidByUser: self.segments.suffix(12).filter { $0.speaker == TranscriptSegment.me }
            .map(\.text).joined(separator: " "), settled: Set(goals.filter(\.isSettled).map(\.id)))
        if tidied != board { board = tidied }
        if brief?.role == .answering, !isTurnToAsk {
            isTurnToAsk = brief?.minutes.map { now > Double($0) * 60 - 300 } == true
                || self.segments.suffix(3).contains { $0.speaker != TranscriptSegment.me && AssistQuestions.invitesQuestions($0.text) }
        }
        look()
    }

    private func look() {
        answerNewQuestion()
        remind()
        watchIfDue()
    }

    /// Ends everything still running. The session is not used again.
    func stop() {
        isStopped = true
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        watch?.cancel()
    }

    // MARK: What the user does

    func ask(_ question: String) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        begin(.ask(question), AssistCard(kind: .asked, title: String(question.prefix(500)), state: .working, time: now))
    }

    func catchUp() {
        begin(.catchUp, AssistCard(kind: .asked, title: "Catch me up", state: .working, time: now))
    }

    /// Something to say to whatever the other side said last.
    func whatToSay() {
        let theirs = segments.last { $0.speaker != TranscriptSegment.me } ?? segments.last
        guard let theirs else { return }
        let question = AssistQuestions.all(in: theirs.text) ?? String(theirs.text.suffix(300))
        begin(.answer(question), AssistCard(kind: .asked, title: question, state: .working, time: now))
    }

    func retry(_ id: UUID) {
        guard let request = requests[id], tasks[id] == nil else { return }
        board.update(id) { $0.state = .working }
        run(request, card: id, isAutomatic: false)
    }

    func dismiss(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        requests[id] = nil
        board.remove(id)
    }

    func addGoals(_ text: String) {
        let new = MeetingGoal.parse(text).filter { goal in !goals.contains { $0.text == goal.text } }
        guard !new.isEmpty else { return }
        // What is already there is never pushed out.
        changeGoals { $0 += new.prefix(max(0, 80 - $0.count)) }
    }

    /// Takes over what the brief says has to come up. Items the user added by hand stay.
    func use(_ brief: MeetingBrief) {
        self.brief = brief
        let new = brief.items.filter { item in !goals.contains { $0.text == item.text } }
        changeGoals { $0 = new + $0 }
    }

    /// Notes that the user will come back to them about a card, and puts it away.
    func owe(_ id: UUID) {
        guard let card = board.cards.first(where: { $0.id == id }) else { return }
        if !goals.contains(where: { $0.kind == .owe && $0.text == card.title }) {
            var goal = MeetingGoal(text: card.title)
            goal.kind = .owe
            changeGoals { $0.append(goal) }
        }
        dismiss(id)
    }

    /// Everything that hasn't come up yet. Needs no request, so it is there at once.
    func whatsLeft() {
        let lines = goals.filter { !$0.isSettled }.map { goal in
            let lead = switch goal.kind {
            case .say: "Not said: "
            case .expect: "They haven't mentioned: "
            case .owe: "You'll get back to them: "
            case .ask, nil: goal.heard == nil ? "Not answered: " : "Still vague: "
            }
            return "- " + lead + goal.text + (goal.heard.map { " (only \"\($0)\")" } ?? "")
        }
        board.cards.filter { $0.title == Self.leftTitle }.forEach { board.remove($0.id) }
        _ = board.add(AssistCard(
            kind: .asked, title: Self.leftTitle,
            text: lines.isEmpty ? (goals.isEmpty ? "Nothing is on your list." : "Everything on your list came up.") : lines.joined(separator: "\n"),
            time: now))
    }

    private static let leftTitle = "What's left"

    /// One at a time, and only what the brief gave a time or what the other side should
    /// have brought up by now.
    private func remind() {
        guard isActive, !isStopped, let brief, now - lastReminder >= Self.reminderGap else { return }
        let due = goals.first { goal in
            guard !goal.isSettled, goal.kind != .owe, !reminded.contains(goal.id) else { return false }
            let expected = goal.kind == .expect ? brief.minutes.map { Double($0) * 0.75 } : nil
            return (goal.surfaceBy ?? expected).map { now >= $0 * 60 } ?? false
        }
        guard let due else { return }
        reminded.insert(due.id)
        lastReminder = now
        let reason = switch due.kind {
        case .say: "You haven't said this yet"
        case .expect: "They haven't mentioned: \(due.text)"
        default: due.heard.map { "Only a vague answer so far: \($0)" } ?? "Still open"
        }
        _ = board.add(AssistCard(kind: .reminder, title: due.followUp ?? due.text, text: reason, time: now, goal: due.id))
    }

    // MARK: The user's own chat

    /// A card for something on its way to the chat: the one it came from, or a new one.
    func sentToChat(_ text: String, card: UUID?) -> UUID {
        if let card, board.cards.contains(where: { $0.id == card }) {
            tasks.removeValue(forKey: card)?.cancel()
            requests[card] = nil
            board.update(card) {
                $0.kind = .chat
                $0.state = .working
                $0.startedAt = Date()
            }
            return card
        }
        let new = AssistCard(kind: .chat, title: String(text.prefix(500)), state: .working, time: now)
        _ = board.add(new)
        return new.id
    }

    /// False if the user has put the card away in the meantime.
    func chatReplied(to id: UUID, text: String, sources: [String], isDone: Bool) -> Bool {
        guard !isStopped, board.cards.contains(where: { $0.id == id }) else { return false }
        board.update(id) {
            $0.text = text
            $0.sources = sources
            $0.state = isDone ? .done : .working
        }
        if isDone { board.raise(id, now: now) }
        return true
    }

    func chatPosted(title: String, text: String, sources: [String]) {
        guard !isStopped else { return }
        _ = board.add(AssistCard(kind: .chat, title: title, text: text, sources: sources, time: now))
    }

    func toggleGoal(_ id: UUID) {
        changeGoals { goals in
            guard let index = goals.firstIndex(where: { $0.id == id }) else { return }
            let wasSettled = goals[index].isSettled
            goals[index].settledAt = wasSettled ? nil : now
            if wasSettled { goals[index].answer = nil }
        }
    }

    func removeGoal(_ id: UUID) { changeGoals { $0.removeAll { $0.id == id } } }

    private func changeGoals(_ change: (inout [MeetingGoal]) -> Void) {
        var changed = goals
        change(&changed)
        guard changed != goals else { return }
        goals = changed
        onGoalsChange?(changed)
    }

    // MARK: Answers

    private var context: AssistContext {
        let about = about()
        return AssistContext(
            title: about.title, goals: goals, userNotes: about.notes, segments: segments, vocabulary: vocabulary,
            brief: brief)
    }

    private func answerNewQuestion() {
        guard isActive, answersQuestions, !isStopped else { return }
        var found: String?
        for segment in segments where segment.speaker != TranscriptSegment.me && segment.end > now - Self.questionLife {
            guard checked[segment.id] != segment.text else { continue }
            // Looked at again once the answer in hand is finished.
            if isAnswering { return }
            checked[segment.id] = segment.text
            guard let question = AssistQuestions.all(in: segment.text) else { continue }
            let saidSince = segments.filter { $0.speaker == TranscriptSegment.me && $0.start >= segment.end - 0.5 }
                .reduce(0) { $0 + $1.text.split(separator: " ").count }
            if saidSince < Self.answeringWords { found = question }
        }
        guard let found else { return }
        begin(.answer(found), AssistCard(kind: .answer, title: found, state: .working, time: now), isAutomatic: true)
    }

    private func begin(_ request: AssistPrompt.Request, _ card: AssistCard, isAutomatic: Bool = false) {
        guard !isStopped, board.add(card) else { return }
        // Prepared for exactly this: there at once, with no request.
        if case .answer(let question) = request, let prepared = brief?.answer(to: question) {
            return board.update(card.id) {
                $0.text = prepared.cardText
                $0.sources = ["your prepared answer"]
                $0.state = .done
            }
        }
        requests[card.id] = request
        run(request, card: card.id, isAutomatic: isAutomatic)
    }

    private func run(_ request: AssistPrompt.Request, card id: UUID, isAutomatic: Bool) {
        if isAutomatic { isAnswering = true }
        let context = context
        let query: String
        switch request {
        case .answer(let text), .ask(let text): query = text
        case .catchUp: query = ""
        }
        let library = library
        // Asked about themselves: only what they confirmed may be shown.
        var personal: MeetingBrief?
        if let brief, brief.role == .answering {
            switch request {
            case .answer, .ask: personal = brief
            case .catchUp: break
            }
        }
        let brief = brief
        let send = send
        tasks[id] = Task { [weak self] in
            let result: Result<(text: String, sources: [String])?, Failure>
            do {
                if let personal {
                    let reply = try await send(AssistPrompt.personal(query, context, brief: personal), .answer)
                    result = .success(try AssistPrompt.parsePersonal(reply.text, brief: personal, context: context))
                } else {
                    // Off the main thread: a folder of files can be a lot of text.
                    let passages = await Task.detached(priority: .userInitiated) {
                        // The brief first: it was written for this meeting.
                        let prepared = brief.map { AssistLibrary($0.passages).search(query, limit: 3) } ?? []
                        return Array((prepared + library.search(query)).prefix(5))
                    }.value
                    let reply = try await send(AssistPrompt.reply(to: request, context, passages: passages), .answer)
                    result = .success(AssistPrompt.parseReply(reply.text, passages: passages))
                }
            } catch {
                result = .failure(error as? Failure ?? .unavailable)
            }
            guard let self, !self.isStopped else { return }
            if isAutomatic { self.isAnswering = false }
            // Dismissed while it was being written.
            guard !Task.isCancelled else { return self.answerNewQuestion() }
            self.tasks[id] = nil
            self.finish(id, result, isAutomatic: isAutomatic)
            if isAutomatic { self.answerNewQuestion() }
        }
    }

    private func finish(
        _ id: UUID, _ result: Result<(text: String, sources: [String])?, Failure>, isAutomatic: Bool
    ) {
        switch result {
        case .success(let answer?):
            problem = nil
            requests[id] = nil
            board.update(id) {
                $0.text = answer.text
                $0.sources = answer.sources
                $0.state = .done
            }
        case .success(nil) where isAutomatic:
            requests[id] = nil
            board.remove(id)
        case .success(nil):
            board.update(id) { $0.state = .failed("Nothing in there needs an answer.") }
        case .failure(let failure):
            if failure.needsUser { problem = failure.message }
            if isAutomatic {
                // Nobody asked for it, so nobody needs to hear that it failed.
                requests[id] = nil
                board.withdraw(id)
            } else {
                board.update(id) { $0.state = .failed(failure.message) }
            }
        }
    }

    // MARK: Watching

    private func watchIfDue() {
        guard isActive, !isStopped, watch == nil else { return }
        // Being interviewed with nothing left to tick off, there is nothing to look for.
        if brief?.role == .answering, !goals.contains(where: { !$0.isSettled && $0.kind != .owe }) { return }
        let time = clock()
        let words = segments.reduce(0) { $0 + $1.text.split(separator: " ").count }
        guard pacer.shouldRun(now: time, words: words) else { return }
        pacer.started(now: time, words: words)
        let context = context
        let request = AssistPrompt.watch(context, since: watchedUntil, shown: board.history)
        let until = now
        let send = send
        watch = Task { [weak self] in
            let result: Result<Reply, Failure>
            do {
                result = .success(try await send(request, .watch))
            } catch {
                result = .failure(error as? Failure ?? .unavailable)
            }
            guard let self, !self.isStopped, !Task.isCancelled else { return }
            self.watch = nil
            self.watched(result, context, until: until)
        }
    }

    private func watched(_ result: Result<Reply, Failure>, _ context: AssistContext, until: TimeInterval) {
        switch result {
        case .success(let reply):
            problem = nil
            if let remaining = reply.remaining { pacer.remaining = remaining }
            // Nonsense came back: the same stretch is read again next time.
            guard let findings = AssistPrompt.findings(in: reply.text, for: context) else { return }
            watchedUntil = until
            changeGoals { goals in
                for item in findings.settled {
                    // Unless the user ticked or removed it in the meantime.
                    guard let index = goals.firstIndex(where: { $0.id == item.goal && !$0.isSettled }) else { continue }
                    // Being interviewed, the model's wording of what the user said isn't shown.
                    goals[index].answer = context.brief?.role == .answering && goals[index].kind == .say ? nil : item.answer
                    goals[index].settledAt = until
                    goals[index].heard = nil
                }
                for item in findings.vague {
                    guard let index = goals.firstIndex(where: { $0.id == item.goal && !$0.isSettled }) else { continue }
                    let isAnswering = context.brief?.role == .answering
                    if isAnswering, goals[index].kind == .say { continue }
                    goals[index].heard = item.heard
                    if goals[index].followUp == nil, !isAnswering { goals[index].followUp = item.followUp.nonEmpty }
                }
            }
            for item in findings.suggestions {
                _ = board.add(AssistCard(kind: .suggestion, title: item.question, text: item.reason, time: now))
            }
        case .failure(let failure):
            if failure.needsUser { problem = failure.message }
            var wait: TimeInterval = failure.needsUser ? 300 : 45
            if case .busy(let seconds) = failure { wait = max(20, seconds) }
            pacer.block(until: clock() + wait)
        }
    }
}
