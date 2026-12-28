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

    /// A question older than this has been dealt with one way or another.
    private static let questionLife: TimeInterval = 25
    /// Once the user has said this much since the question, they are answering it.
    private static let answeringWords = 10

    init(
        goals: [MeetingGoal] = [], vocabulary: [String] = [],
        about: @escaping () -> (title: String, notes: String) = { ("", "") },
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        send: @escaping Send
    ) {
        self.goals = goals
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
            .map(\.text).joined(separator: " "))
        if tidied != board { board = tidied }
        look()
    }

    private func look() {
        answerNewQuestion()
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
        let question = AssistQuestions.latest(in: theirs.text) ?? String(theirs.text.suffix(300))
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
        changeGoals { $0 = Array(($0 + new).prefix(40)) }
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
            title: about.title, goals: goals, userNotes: about.notes, segments: segments, vocabulary: vocabulary)
    }

    private func answerNewQuestion() {
        guard isActive, answersQuestions, !isStopped else { return }
        var found: String?
        for segment in segments where segment.speaker != TranscriptSegment.me && segment.end > now - Self.questionLife {
            guard checked[segment.id] != segment.text else { continue }
            // Looked at again once the answer in hand is finished.
            if isAnswering { return }
            checked[segment.id] = segment.text
            guard let question = AssistQuestions.latest(in: segment.text) else { continue }
            let saidSince = segments.filter { $0.speaker == TranscriptSegment.me && $0.start >= segment.end - 0.5 }
                .reduce(0) { $0 + $1.text.split(separator: " ").count }
            if saidSince < Self.answeringWords { found = question }
        }
        guard let found else { return }
        begin(.answer(found), AssistCard(kind: .answer, title: found, state: .working, time: now), isAutomatic: true)
    }

    private func begin(_ request: AssistPrompt.Request, _ card: AssistCard, isAutomatic: Bool = false) {
        guard !isStopped, board.add(card) else { return }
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
        let send = send
        tasks[id] = Task { [weak self] in
            let result: Result<(text: String, sources: [String])?, Failure>
            do {
                // Off the main thread: a folder of files can be a lot of text.
                let passages = await Task.detached(priority: .userInitiated) { library.search(query) }.value
                let reply = try await send(AssistPrompt.reply(to: request, context, passages: passages), .answer)
                result = .success(AssistPrompt.parseReply(reply.text, passages: passages))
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
                    goals[index].answer = item.answer
                    goals[index].settledAt = until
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
