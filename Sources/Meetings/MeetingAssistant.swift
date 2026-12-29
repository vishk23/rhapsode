import Combine
import Foundation

/// Runs the assistant alongside a recording: starts and ends its sessions, feeds them the
/// live transcript and keeps the user's goals with the meeting.
@MainActor
final class MeetingAssistant: ObservableObject {
    static let shared = MeetingAssistant(controller: .shared)

    static let enabledKey = "meeting_assistant_enabled"
    static let answersKey = "meeting_assistant_answers"
    static let folderKey = "meeting_assistant_folder"
    static let connectKey = "meeting_assistant_connect"

    /// Set while a meeting is recorded or the sample call plays.
    @Published private(set) var session: AssistSession?
    @Published private(set) var isSample = false

    /// Prepared calls, newest first.
    @Published private(set) var briefs: [MeetingBrief] = []
    /// The user's Claude and Codex chats.
    let desk = ConnectDesk()

    private let briefStore: BriefStore
    private var listener: ConnectListener?
    private let socketPath: String
    private let controller: MeetingController
    private let send: AssistSession.Send
    private var meetingID: UUID?
    private var subscriptions: Set<AnyCancellable> = []
    private var preparing: Task<Void, Never>?
    private var sample: Task<Void, Never>?

    init(controller: MeetingController, send: @escaping AssistSession.Send = { try await AssistService.send($0, $1) }) {
        self.controller = controller
        self.send = send
        briefStore = BriefStore(baseDirectory: controller.baseDirectory)
        socketPath = controller.baseDirectory.appendingPathComponent("connect.sock").path
        isOn = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
        isConnectable = UserDefaults.standard.bool(forKey: Self.connectKey)
        briefs = briefStore.loadAll()
        desk.panel(isOpen: isOn)
    }

    /// Whether the panel is open. Closed also means that nothing is sent.
    @Published var isOn: Bool {
        didSet {
            guard isOn != oldValue else { return }
            UserDefaults.standard.set(isOn, forKey: Self.enabledKey)
            if !isSample { session?.isActive = isOn }
            desk.panel(isOpen: isOn)
            loadLibrary()
        }
    }

    /// What the panel's close button does. Closing the sample changes no setting.
    func close() {
        if isSample { stopSample() } else { isOn = false }
    }

    /// Whether chats can reach the app at all. Off until the user turns it on.
    @Published var isConnectable: Bool {
        didSet {
            guard isConnectable != oldValue else { return }
            UserDefaults.standard.set(isConnectable, forKey: Self.connectKey)
            listen()
        }
    }

    private func listen() {
        listener?.stop()
        listener = nil
        desk.isConnectable = isConnectable
        guard isConnectable else { return }
        let listener = ConnectListener(path: socketPath) { [weak self] in await self?.handle($0) ?? .error("Rhapsode is closing.") }
        listener.start()
        self.listener = listener
    }

    func start() {
        guard subscriptions.isEmpty else { return }
        listen()
        controller.$activeMeetingID.removeDuplicates().sink { [weak self] in
            self?.meetingChanged(to: $0)
        }.store(in: &subscriptions)
        controller.$liveSegments.removeDuplicates().sink { [weak self] segments in
            guard let self, self.meetingID != nil else { return }
            self.session?.heard(segments)
        }.store(in: &subscriptions)
    }

    private func meetingChanged(to id: UUID?) {
        // No meeting before and none now: a sample call may be playing.
        guard id != meetingID else { return }
        stopSample()
        end()
        guard let id else { return }
        meetingID = id
        let meeting = controller.meetings.first { $0.id == id }
        let session = makeSession(goals: meeting?.goals ?? [], brief: meeting?.brief) { [weak controller] in
            let meeting = controller?.meetings.first { $0.id == id }
            return (meeting?.title ?? "", meeting?.userNotes ?? "")
        }
        session.onGoalsChange = { [weak controller] in controller?.setGoals($0, for: id) }
        self.session = session
        desk.meetingStarted(
            session, title: { [weak controller] in controller?.meetings.first { $0.id == id }?.title ?? "" },
            segments: { [weak controller] in controller?.liveSegments ?? [] })
        loadLibrary()
        // After a crash, the talk so far counts too.
        session.heard(controller.liveSegments)
    }

    private func makeSession(
        goals: [MeetingGoal], brief: MeetingBrief? = nil, about: @escaping () -> (title: String, notes: String)
    ) -> AssistSession {
        let session = AssistSession(goals: goals, brief: brief, vocabulary: MeetingController.vocabulary, about: about, send: send)
        session.isActive = isOn
        session.answersQuestions = UserDefaults.standard.object(forKey: Self.answersKey) as? Bool ?? true
        return session
    }

    private func end() {
        preparing?.cancel()
        preparing = nil
        desk.meetingEnded()
        session?.stop()
        session = nil
        meetingID = nil
    }

    /// The user's folder and the notes of earlier meetings. Takes a moment, so the session
    /// starts without them.
    private func loadLibrary() {
        guard isOn, preparing == nil, let session, let id = meetingID else { return }
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("dMMM")
        let notes = controller.meetings.prefix(200).filter { $0.id != id && !$0.notes.isEmpty }
            .map { (source: "\($0.title), \(formatter.string(from: $0.createdAt))", text: $0.notes) }
        let folder = UserDefaults.standard.string(forKey: Self.folderKey).flatMap { $0.isEmpty ? nil : $0 }
        preparing = Task { [weak session] in
            let work = Task.detached(priority: .utility) {
                var passages = notes.flatMap { AssistLibrary.passages(from: $0.text, source: $0.source) }
                if let folder { passages += AssistFolder.passages(in: URL(fileURLWithPath: folder)) }
                return AssistLibrary(passages)
            }
            let library = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { session?.library = library }
        }
    }

    /// The goals of the last meeting that had some, for people who ask the same things every time.
    var previousGoals: [MeetingGoal] {
        controller.meetings.first { $0.id != meetingID && $0.goals?.isEmpty == false }?.goals ?? []
    }

    // MARK: - Briefs

    /// Offered while nothing has been chosen: what was prepared lately is probably for this call.
    var suggestedBrief: MeetingBrief? {
        guard !isSample, session?.brief == nil else { return nil }
        let used = Set(controller.meetings.compactMap { $0.brief?.id })
        return briefs.first { !used.contains($0.id) && $0.updatedAt > Date().addingTimeInterval(-7 * 86400) }
    }

    func use(_ brief: MeetingBrief) {
        guard let session, let meetingID else { return }
        session.use(brief)
        controller.setBrief(brief, for: meetingID)
    }

    func deleteBrief(_ id: String) {
        do {
            try briefStore.moveToTrash(id)
            briefs.removeAll { $0.id == id }
        } catch { NSLog("Brief could not be moved to the Trash: %@", error.localizedDescription) }
    }

    // MARK: - Connected chats

    func handle(_ call: ConnectCall) async -> ConnectReply {
        guard isConnectable else { return .error("The user has turned the connection to chats off.") }
        func text(_ key: String) -> String { (call.arguments[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        // One being recorded is only shared through the panel, where the user allows it.
        let meetings = controller.meetings.filter { $0.status != .recording && $0.id != meetingID }
        switch call.tool {
        case "save_brief": return save(call.arguments)
        case "list_briefs":
            return ConnectReply(text: briefs.isEmpty ? "No briefs yet." : briefs.map {
                "\($0.id) | \(ConnectText.day($0.updatedAt)) | \($0.role.rawValue) | \($0.title)"
            }.joined(separator: "\n"))
        case "get_brief":
            guard let brief = text("id").isEmpty ? briefs.first : briefs.first(where: { $0.id == text("id").lowercased() }) else {
                return .error("There is no such brief.")
            }
            guard let data = try? JSONSerialization.data(withJSONObject: brief.json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
                return .error("The brief could not be read.")
            }
            return ConnectReply(text: String(decoding: data, as: UTF8.self))
        case "list_meetings":
            let query = text("query"), limit = (call.arguments["limit"] as? NSNumber)?.intValue ?? 20
            // Years of transcripts take a moment to go through.
            return ConnectReply(text: await Task.detached { ConnectText.list(meetings, query: query, limit: limit) }.value)
        case "get_meeting":
            guard let meeting = text("id").isEmpty ? meetings.first : meetings.first(where: { $0.id.uuidString == text("id").uppercased() }) else {
                return .error("There is no such meeting, or it is still being recorded. For a live one use follow_meeting.")
            }
            return ConnectReply(text: ConnectText.meeting(meeting, transcript: call.arguments["transcript"] as? Bool ?? false))
        case "follow_meeting": return await desk.follow(call)
        case "post_to_panel": return desk.post(call)
        default: return .error("Unknown tool.")
        }
    }

    private func save(_ json: [String: Any]) -> ConnectReply {
        do {
            let (brief, warnings) = try MeetingBrief.parse(json)
            let isNew = !briefs.contains { $0.id == brief.id }
            guard !isNew || briefs.count < BriefStore.limit else { return .error("There are too many briefs. Ask the user to delete some in Settings.") }
            try briefStore.save(brief)
            briefs.removeAll { $0.id == brief.id }
            briefs.insert(brief, at: 0)
            var reply = "Saved as \(brief.id). When a recording starts, the assistant panel offers it."
            if session?.brief?.id == brief.id { reply = "Saved as \(brief.id). The call going on now keeps the version it started with." }
            if !warnings.isEmpty { reply += "\n\nTell the user:\n" + warnings.map { "- " + $0 }.joined(separator: "\n") }
            return ConnectReply(text: reply)
        } catch let problem as MeetingBrief.Problem {
            return .error(problem.message)
        } catch {
            return .error("The brief could not be saved: \(error.localizedDescription)")
        }
    }

    // MARK: - Sample call

    /// Plays a made-up call through the real assistant, so it can be tried without a call.
    /// Nothing is recorded or saved.
    func playSample() {
        guard meetingID == nil, sample == nil, controller.recordingState == .idle else { return }
        let session = makeSession(goals: AssistSample.goals) { ("Sample call: warehouse tool", "") }
        session.isActive = true
        session.answersQuestions = true
        session.library = AssistLibrary(AssistSample.passages)
        isSample = true
        self.session = session
        sample = Task { [weak self] in
            var segments: [TranscriptSegment] = []
            var time: TimeInterval = 0
            for line in AssistSample.lines {
                // About the speed of speech, a little hurried.
                let length = max(1.5, Double(line.text.split(separator: " ").count) / 3.6)
                try? await Task.sleep(nanoseconds: UInt64(length * 1_000_000_000))
                guard !Task.isCancelled, self?.session === session else { return }
                segments.append(TranscriptSegment(start: time, end: time + length, speaker: line.speaker, text: line.text))
                time += length
                session.heard(segments)
            }
        }
    }

    func stopSample() {
        guard isSample else { return }
        sample?.cancel()
        sample = nil
        isSample = false
        end()
    }
}

enum AssistSample {
    static let goals = [
        MeetingGoal(text: "Which system do they use today?"),
        MeetingGoal(text: "Who approves the budget?"),
        MeetingGoal(text: "When do they need it running?"),
    ]
    static let passages = [
        AssistLibrary.Passage(source: "pricing.md (sample)", text: "Pricing: the Standard plan is $400 per warehouse per month, billed yearly. Setup is included."),
        AssistLibrary.Passage(source: "pilots.md (sample)", text: "Pilots: a pilot takes four weeks in one warehouse. Week one is the data import, weeks two to four run next to the old process."),
    ]
    static let lines: [(speaker: String, text: String)] = [
        ("me", "Thanks for making the time. Could you start with how you count stock today?"),
        ("them", "Sure. We run three warehouses, and every Friday two people count everything by hand and put it in a spreadsheet. On Monday somebody types all of that into NetSuite."),
        ("me", "And how often are the numbers wrong?"),
        ("them", "Often enough that sales stopped trusting them. Last month we sold forty pallets we didn't have."),
        ("them", "So how long would a pilot take?"),
        ("me", "Good question."),
        ("them", "And what does it cost for three warehouses?"),
        ("me", "Let me get to that in a second."),
        ("them", "Fine. We'd want it live before the spring season, so by the middle of March at the latest."),
        ("them", "The budget isn't really mine, to be honest. There's a process for that. But I like what I've seen."),
        ("me", "That makes sense. Tell me a little more about the spring season."),
        ("them", "It's sixty percent of our year. If the counts are off in April we feel it until autumn, and we tried another tool last year that didn't work out."),
    ]
}
