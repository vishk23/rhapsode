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

    /// Set while a meeting is recorded or the sample call plays.
    @Published private(set) var session: AssistSession?
    @Published private(set) var isSample = false

    private let controller: MeetingController
    private let send: AssistSession.Send
    private var meetingID: UUID?
    private var subscriptions: Set<AnyCancellable> = []
    private var preparing: Task<Void, Never>?
    private var sample: Task<Void, Never>?

    init(controller: MeetingController, send: @escaping AssistSession.Send = { try await AssistService.send($0, $1) }) {
        self.controller = controller
        self.send = send
        isOn = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    /// Whether the panel is open. Closed also means that nothing is sent.
    @Published var isOn: Bool {
        didSet {
            guard isOn != oldValue else { return }
            UserDefaults.standard.set(isOn, forKey: Self.enabledKey)
            if !isSample { session?.isActive = isOn }
            loadLibrary()
        }
    }

    /// What the panel's close button does. Closing the sample changes no setting.
    func close() {
        if isSample { stopSample() } else { isOn = false }
    }

    func start() {
        guard subscriptions.isEmpty else { return }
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
        let goals = controller.meetings.first { $0.id == id }?.goals ?? []
        let session = makeSession(goals: goals) { [weak controller] in
            let meeting = controller?.meetings.first { $0.id == id }
            return (meeting?.title ?? "", meeting?.userNotes ?? "")
        }
        session.onGoalsChange = { [weak controller] in controller?.setGoals($0, for: id) }
        self.session = session
        loadLibrary()
        // After a crash, the talk so far counts too.
        session.heard(controller.liveSegments)
    }

    private func makeSession(
        goals: [MeetingGoal], about: @escaping () -> (title: String, notes: String)
    ) -> AssistSession {
        let session = AssistSession(goals: goals, vocabulary: MeetingController.vocabulary, about: about, send: send)
        session.isActive = isOn
        session.answersQuestions = UserDefaults.standard.object(forKey: Self.answersKey) as? Bool ?? true
        return session
    }

    private func end() {
        preparing?.cancel()
        preparing = nil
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
