import XCTest
@testable import MeetingKit

private func interview() throws -> MeetingBrief {
    try MeetingBrief.parse([
        "title": "Interview", "role": "answering", "minutes": 40,
        "facts": [
            ["id": "f1", "text": "Moved 40 nightly pipelines to dbt", "confirmed": true],
            ["id": "f2", "text": "Nightly run went from 6 hours to 90 minutes", "confirmed": true],
            ["id": "f3", "text": "Led a team of 12", "confirmed": false],
        ],
        "answers": [[
            "question": "Why did you leave your last job?", "variants": ["What made you leave?"],
            "say": "The project I joined for was finished.", "cues": ["Shipped the migration", "Want to build again"],
        ]],
        "items": [["kind": "ask", "text": "Who owns data quality?"], ["kind": "say", "text": "Real users on the prototype"]],
    ]).brief
}

final class BriefTests: XCTestCase {
    func testParsesWarnsAndRoundTrips() throws {
        let (brief, warnings) = try MeetingBrief.parse([
            "id": "Client-1", "title": " Marlowe ", "role": "answering", "facts": [["text": "Led a team of 5", "confirmed": false], ["text": "Cut costs 20%", "confirmed": true]],
            "items": [["kind": "expect", "text": "Manual edits", "surface_by_min": 22]],
            "answers": [["question": "How big was the team?", "say": "Five people, saving 30%.", "cues": []]],
        ])
        XCTAssertEqual(brief.id, "client-1")
        XCTAssertEqual(brief.title, "Marlowe")
        XCTAssertEqual(brief.items[0].surfaceBy, 22)
        XCTAssertEqual(brief.confirmedFacts.map(\.id), ["f2"])
        XCTAssertEqual(warnings.count, 3, "\(warnings)")
        XCTAssertTrue(warnings.contains { $0.contains("30") }, "a number no confirmed fact has")
        XCTAssertEqual(try MeetingBrief.parse(brief.json).brief.answers, brief.answers)
        for bad: [String: Any] in [
            [:], ["title": "x"], ["title": "x", "role": "boss"], ["title": "x", "role": "asking"],
            ["title": "x", "role": "asking", "items": "none"], ["title": "x", "role": "asking", "items": [["kind": "owe", "text": "a"]]],
        ] { XCTAssertThrowsError(try MeetingBrief.parse(bad)) }
        // An id becomes a file name.
        XCTAssertNil(MeetingBrief.fileSafe("../../etc/passwd"))
        XCTAssertNil(MeetingBrief.fileSafe(""))
    }

    func testPreparedAnswersMatchOnlyTheirQuestion() throws {
        let brief = try interview()
        XCTAssertNotNil(brief.answer(to: "So, why did you leave your last job then?"))
        XCTAssertNotNil(brief.answer(to: "What made you leave?"))
        XCTAssertNil(brief.answer(to: "Why did you choose dbt for the job?"))
        XCTAssertNil(brief.answer(to: "Tell me about a time you failed."))
        XCTAssertNil(brief.answer(to: ""))
    }

    func testNothingAboutTheUserCanBeInvented() throws {
        let brief = try interview()
        func show(_ json: String) throws -> String? { try AssistPrompt.parsePersonal(json, brief: brief)?.text }
        XCTAssertEqual(try show(#"{"facts":[2,1,2,99,-1],"missing":"your share"}"#),
                       "- Nightly run went from 6 hours to 90 minutes\n- Moved 40 nightly pipelines to dbt\nNot in your facts: your share")
        // Number 3 is the unconfirmed fact in the brief, and isn't even on the list.
        XCTAssertEqual(try show(#"{"facts":[3],"missing":"team size"}"#), "Not in your facts: team size. Say so plainly, or offer to follow up.")
        XCTAssertFalse(AssistPrompt.personal("How big was it?", AssistContext(), brief: brief).user.contains("team of 12"))
        XCTAssertEqual(try show(#"{"general":"Use a watermark\nI built this at Acme\nOur team did it\nLed a team of engineers\nYou have Spark experience\nSaves 40 percent"}"#), "- Use a watermark")
        XCTAssertEqual(try show(#"{"prepared":1}"#), brief.answers[0].cardText)
        XCTAssertNil(try show(#"{"skip":true,"facts":[1]}"#))
        XCTAssertThrowsError(try show("I led a team of 50."))
        XCTAssertEqual(try AssistPrompt.parsePersonal(#"{"general":"Use a watermark"}"#, brief: brief)?.sources, [AssistPrompt.generalSource])
    }

    func testInterviewSideRoutesStayFactual() async throws {
        let context = AssistContext(segments: [.init(start: 0, end: 4, speaker: "them", text: "The range is ninety to a hundred and ten thousand.")])
        let quoted = try AssistPrompt.parsePersonal(
            #"{"said":["the range is ninety to a hundred and ten thousand","you led a team of 50"]}"#, brief: interview(), context: context)
        XCTAssertEqual(quoted?.text, "- \u{201C}the range is ninety to a hundred and ten thousand\u{201D}")
        let brief = try interview()
        await MainActor.run {
            let session = AssistSession(brief: brief, clock: { 0 }, send: { request, use in
                XCTAssertTrue(use == .watch || request.system.contains("choose from their own lists"), "typed questions too")
                return .init(text: "{}")
            })
            session.use(brief)
            session.ask("What do I say about team size?")
            session.addGoals((0..<100).map { "Question \($0)" }.joined(separator: "\n"))
            session.ask("Later")
            session.owe(session.board.cards[0].id)
            session.addGoals("One more")
            XCTAssertEqual(session.goals.first?.text, brief.items[0].text)
            XCTAssertEqual(session.goals.last?.text, "Later", "nothing is pushed out")
        }
        try await Task.sleep(nanoseconds: 100_000_000)
    }

    func testVagueIsNotAnswered() {
        var goal = MeetingGoal(text: "How fresh must data be?")
        goal.doneWhen = "a clock time"
        let context = AssistContext(goals: [goal], segments: [.init(start: 0, end: 3, speaker: "them", text: "Morning-ish, ideally.")])
        let findings = AssistPrompt.findings(in: """
        {"settled":[{"n":1,"answer":"morning","quote":"Morning-ish, ideally"}],\
        "vague":[{"n":1,"heard":"morning-ish","follow_up":"By what time?","quote":"Morning-ish, ideally"}],"ask":[]}
        """, for: context)
        XCTAssertEqual(findings?.settled, [])
        XCTAssertEqual(findings?.vague, [.init(goal: goal.id, heard: "morning-ish", followUp: "By what time?")])
        XCTAssertTrue(AssistPrompt.watch(context, since: 0, shown: []).user.contains("a clock time"))
    }

    func testSeveralQuestionsAtOnce() {
        XCTAssertEqual(AssistQuestions.all(in: "Nice. How did you build it? And how big was the team?"), "How did you build it? And how big was the team?")
        XCTAssertNil(AssistQuestions.all(in: "Nice work."))
        XCTAssertTrue(AssistQuestions.invitesQuestions("Great. Do you have any questions for us?"))
        XCTAssertFalse(AssistQuestions.invitesQuestions("I have a few questions about SQL."))
    }

    func testStoreSurvivesADamagedFile() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = BriefStore(baseDirectory: base)
        XCTAssertEqual(store.loadAll(), [])
        let brief = try interview()
        try store.save(brief)
        try Data("{".utf8).write(to: store.directory.appendingPathComponent("bad.json"))
        XCTAssertEqual(store.loadAll().map(\.id), [brief.id])
        XCTAssertEqual(store.loadAll().first?.facts, brief.facts)
    }

    func testPromisesReachTheNotes() {
        var owed = MeetingGoal(text: "Will order IDs change?")
        owed.kind = .owe
        let input = NotesInput(meeting: Meeting(title: "a", segments: [.init(start: 0, end: 1, speaker: "me", text: "Hi")], goals: [owed]), vocabulary: [])
        let text = NotesPrompt.notes(for: input, templateID: "general").user
        XCTAssertTrue(text.contains("GET BACK TO THEM"))
        XCTAssertFalse(text.contains("QUESTIONS THE USER WANTED ANSWERED"))
    }
}

@MainActor
final class ConnectDeskTests: XCTestCase {
    private var time: TimeInterval = 0
    private var segments: [TranscriptSegment] = []
    private lazy var desk = ConnectDesk(clock: { [unowned self] in time }, pause: 0.002)

    private func session(_ brief: MeetingBrief? = nil, reply: String = "NONE") -> AssistSession {
        AssistSession(brief: brief, clock: { 0 }, send: { _, _ in .init(text: reply) })
    }
    private func call(_ tool: String = "follow_meeting", _ arguments: [String: Any] = [:], chat: String = "a") -> ConnectCall {
        ConnectCall(chatID: chat, app: "claude-code", tool: tool, arguments: arguments)
    }
    private func begin(_ session: AssistSession) {
        desk.panel(isOpen: true)
        desk.meetingStarted(session, title: { "Demo" }, segments: { [unowned self] in segments })
    }
    private func until(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(condition())
    }

    func testNothingLeavesBeforeTheUserAllowsIt() async {
        segments = [.init(start: 0, end: 2, speaker: "them", text: "Our secret plan.")]
        let session = session()
        begin(session)
        desk.send("Look it up")
        XCTAssertTrue(session.board.cards.isEmpty)
        let waiting = Task { await self.desk.follow(self.call()) }
        await until { self.desk.asking != nil }
        time = 60
        let early = await waiting.value.text
        XCTAssertFalse(early.contains("secret"))
        XCTAssertTrue(desk.post(call("post_to_panel", ["headline": "Hi"])).isError)

        desk.answer("a", allow: false)
        let declined = await desk.follow(call())
        XCTAssertTrue(declined.text.contains("didn't let"))
        XCTAssertNil(desk.asking)

        desk.answer("a", allow: true)
        let intro = await desk.follow(call())
        XCTAssertTrue(intro.text.contains("secret plan"))
    }

    func testRequestAndResult() async throws {
        let session = session(try interview())
        begin(session)
        let first = Task { await self.desk.follow(self.call()) }
        await until { self.desk.asking != nil }
        desk.answer("a", allow: true)
        let intro = await first.value.text
        XCTAssertTrue(intro.contains("Who owns data quality?"))

        let waiting = Task { await self.desk.follow(self.call()) }
        await until { self.desk.allowed?.waiting == 1 }
        XCTAssertEqual(desk.status, .listening)
        segments = [.init(start: 5, end: 9, speaker: "them", text: "How many orders last month?")]
        desk.send("How many orders last month?")
        let request = await waiting.value.text
        let card = try XCTUnwrap(session.board.cards.first)
        XCTAssertTrue(request.contains(card.id.uuidString) && request.contains("Them: How many orders"))
        XCTAssertEqual(desk.status, .working)

        func post(_ arguments: [String: Any]) -> ConnectReply {
            desk.post(call("post_to_panel", ["request_id": card.id.uuidString].merging(arguments) { $1 }))
        }
        XCTAssertFalse(post(["headline": "Checking, 20 s", "state": "working"]).isError)
        XCTAssertEqual(session.board.cards[0].state, .working)
        XCTAssertTrue(post(["headline": String(repeating: "long ", count: 60)]).isError)
        XCTAssertFalse(post(["headline": "1,212 orders", "caveat": "SAMPLE data", "source": "orders"]).isError)
        XCTAssertEqual(session.board.cards[0].state, .done)
        XCTAssertEqual(session.board.cards[0].text, "1,212 orders\n**SAMPLE data**")
        XCTAssertEqual(session.board.cards[0].sources, ["orders, via Claude"])
        XCTAssertTrue(post(["headline": "again"]).isError, "answered already")
        time = 100
        XCTAssertEqual(desk.status, .gone)
    }

    func testMeetingEndsClosedPanelAndSecondChat() async {
        begin(session())
        for chat in ["a", "b"] {
            let task = Task { await self.desk.follow(self.call(chat: chat)) }
            await until { self.desk.asking?.id == chat }
            desk.answer(chat, allow: true)
            _ = await task.value
        }
        XCTAssertEqual(desk.allowed?.id, "b", "one at a time")
        let waiting = Task { await self.desk.follow(self.call(chat: "b")) }
        await until { self.desk.allowed?.waiting == 1 }
        desk.meetingEnded()
        let over = await waiting.value.text
        XCTAssertTrue(over.contains("over"))
        XCTAssertTrue(desk.chats.isEmpty)

        begin(session())
        desk.panel(isOpen: false)
        let closed = await desk.follow(call("follow_meeting", ["wait_seconds": 0]))
        XCTAssertTrue(closed.text.contains("closed"))
        XCTAssertTrue(desk.chats.isEmpty)
        let hungUp = Task { await self.desk.follow(self.call()) }
        hungUp.cancel()
        let cancelled = await hungUp.value.text
        XCTAssertEqual(cancelled, "Cancelled.")
    }

    func testSwitchingOffCutsAnAllowedChat() async {
        segments = [.init(start: 0, end: 2, speaker: "them", text: "Our secret plan.")]
        let session = session()
        begin(session)
        let first = Task { await self.desk.follow(self.call()) }
        await until { self.desk.asking != nil }
        desk.answer("a", allow: true)
        _ = await first.value
        let waiting = Task { await self.desk.follow(self.call()) }
        await until { self.desk.allowed?.waiting == 1 }
        desk.isConnectable = false
        desk.send("Look this up")
        let end = await waiting.value.text
        XCTAssertTrue(end.contains("turned the connection"))
        XCTAssertTrue(session.board.cards.isEmpty)
        XCTAssertTrue(desk.post(call("post_to_panel", ["headline": "x"])).isError)
        desk.isConnectable = true
        XCTAssertNil(desk.allowed, "has to be allowed again")
    }

    func testAStoppedChatIsNoticed() async {
        let session = session()
        begin(session)
        let first = Task { await self.desk.follow(self.call()) }
        await until { self.desk.asking != nil }
        desk.answer("a", allow: true)
        _ = await first.value
        desk.send("One")
        _ = await desk.follow(call())
        XCTAssertEqual(desk.status, .working)
        time = 200
        XCTAssertEqual(desk.status, .gone)
        time = 0
        session.dismiss(session.board.cards[0].id)
        XCTAssertEqual(desk.status, .listening)
    }

    func testBriefInTheMeeting() async throws {
        let brief = try interview()
        let session = session(reply: #"{"facts":[1]}"#)
        session.use(brief)
        session.use(brief)
        XCTAssertEqual(session.goals.count, 2)
        session.heard([.init(start: 0, end: 3, speaker: "them", text: "So why did you leave your last job?")])
        XCTAssertEqual(session.board.cards.first?.state, .done, "there at once")
        XCTAssertEqual(session.board.cards.first?.sources, ["your prepared answer"])
        XCTAssertFalse(session.isTurnToAsk)
        session.heard([.init(start: 60, end: 63, speaker: "them", text: "Which pipelines did you move?")])
        await until { session.board.cards.first?.text == "- Moved 40 nightly pipelines to dbt" }
        session.heard([.init(start: 90, end: 93, speaker: "them", text: "Any questions for us?")])
        XCTAssertTrue(session.isTurnToAsk)
    }

    func testRemindsOnceAndListsWhatIsLeft() throws {
        let brief = try MeetingBrief.parse([
            "title": "Client", "role": "asking", "minutes": 30,
            "items": [
                ["kind": "expect", "text": "Manual edits", "follow_up": "Does anyone touch the file?", "surface_by_min": 10],
                ["kind": "say", "text": "Mock-ups use sample data", "surface_by_min": 10], ["kind": "ask", "text": "Which ERP?"],
            ],
        ]).brief
        let session = session(brief)
        session.use(brief)
        func say(_ text: String, _ start: TimeInterval) { session.heard([.init(start: start, end: start + 2, speaker: "me", text: text)]) }
        say("Hello there.", 60)
        XCTAssertTrue(session.board.cards.isEmpty)
        say("Moving on now.", 610)
        XCTAssertEqual(session.board.cards.map(\.title), ["Does anyone touch the file?"])
        say("Still talking.", 620)
        XCTAssertEqual(session.board.cards.count, 1, "not two in a row")
        say("Something else.", 700)
        XCTAssertEqual(session.board.cards.count, 2)
        session.toggleGoal(brief.items[0].id)
        say("And again.", 800)
        XCTAssertEqual(session.board.cards.map(\.title), ["Mock-ups use sample data"], "settled, so gone")
        session.whatsLeft()
        session.whatsLeft()
        XCTAssertEqual(session.board.cards.filter { $0.kind == .asked }.map(\.text), ["- Not said: Mock-ups use sample data\n- Not answered: Which ERP?"])
        session.ask("Will order IDs change?")
        session.owe(session.board.cards[0].id)
        XCTAssertEqual(session.goals.last?.kind, .owe)
    }

    func testALateResultDoesNotPushDownAnAnswer() {
        var board = AssistBoard()
        _ = board.add(.init(kind: .chat, title: "Refunds?", state: .working, time: 0))
        let chat = board.cards[0].id
        _ = board.add(.init(kind: .answer, title: "Who gets access to it?", time: 50))
        board.raise(chat, now: 60)
        XCTAssertEqual(board.cards.map(\.kind), [.answer, .chat])
        board.raise(chat, now: 200)
        XCTAssertEqual(board.cards.map(\.kind), [.chat, .answer])
    }
}

final class ConnectListenerTests: XCTestCase {
    private let path = "/tmp/rhapsode-test-\(UUID().uuidString.prefix(8)).sock"

    private func ask(_ line: String) -> String? {
        guard let fd = ConnectSocket.connect(to: path) else { return nil }
        defer { close(fd) }
        ConnectSocket.setTimeout(fd, SO_RCVTIMEO, seconds: 5)
        guard ConnectSocket.writeLine(fd, Data(line.utf8)), let reply = ConnectSocket.readLine(fd) else { return nil }
        return (try? JSONSerialization.jsonObject(with: reply) as? [String: Any])?["text"] as? String
    }

    func testCallsHangUpsAndGarbage() async {
        let cancelled = expectation(description: "told that the caller hung up")
        let listener = ConnectListener(path: path) { call in
            if call.tool == "wait" {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled { cancelled.fulfill() }
            }
            return ConnectReply(text: call.tool + call.chatID)
        }
        listener.start()
        await Task.detached { [self] in
            for _ in 0..<200 where ConnectSocket.connect(to: path).map({ close($0) }) == nil { usleep(5000) }
            XCTAssertEqual(ask(#"{"tool":"x","chat":"1"}"#), "x1")
            XCTAssertNil(ask("nonsense"))
            XCTAssertNil(ask("{}"))
            // A long wait whose caller leaves.
            if let fd = ConnectSocket.connect(to: path) {
                ConnectSocket.writeLine(fd, Data(#"{"tool":"wait","chat":"1"}"#.utf8))
                usleep(100_000)
                close(fd)
            }
            // Many at once: some may be turned away, none may hang or crash.
            DispatchQueue.concurrentPerform(iterations: 60) { index in
                let reply = ask(#"{"tool":"x","chat":"\#(index)"}"#)
                XCTAssertTrue(reply == nil || reply == "x\(index)")
            }
            usleep(200_000)
            XCTAssertEqual(ask(#"{"tool":"y","chat":"2"}"#), "y2")
        }.value
        await fulfillment(of: [cancelled], timeout: 5)
        var info = stat()
        XCTAssertEqual(stat(path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        listener.stop()
        XCTAssertNotEqual(stat(path, &info), 0)
    }
}
