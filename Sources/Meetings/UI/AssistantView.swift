import AppKit
import SwiftUI

/// The assistant's floating panel: what the user needs to find out, then what it has to say.
struct AssistantView: View {
    @ObservedObject var assistant: MeetingAssistant
    @ObservedObject var session: AssistSession
    @ObservedObject var desk: ConnectDesk
    @State private var question = ""

    init(assistant: MeetingAssistant, session: AssistSession) {
        self.assistant = assistant
        self.session = session
        desk = assistant.desk
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            AssistGoals(assistant: assistant, session: session)
                .padding(12)
            Divider()
            if let chat = desk.asking { permission(chat) }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let problem = session.problem { MeetingNotice(kind: .warning, text: problem) }
                    if session.board.cards.isEmpty {
                        Text("Answers to their questions and things worth asking show up here.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(session.board.cards) { card in
                        AssistCardView(
                            card: card, chat: desk.allowed?.name, onRetry: { session.retry(card.id) },
                            onDismiss: { session.dismiss(card.id) }, onOwe: { session.owe(card.id) },
                            onSend: { desk.send(card.title, card: card.id) })
                            .transition(.opacity)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(.easeOut(duration: 0.15), value: session.board.cards.map(\.id))
            }
            Divider()
            footer
        }
        .frame(width: 320, height: 440)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .windowBackgroundColor)))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.12)))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles").font(.system(size: 11)).foregroundStyle(Color.accentColor).accessibilityHidden(true)
            Text(assistant.isSample ? "Assistant: sample call" : "Assistant").font(.system(size: 12, weight: .semibold))
            Spacer()
            Button(action: assistant.close) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(assistant.isSample ? "End the sample" : "Close. Nothing is sent while it's closed.")
            .accessibilityLabel("Close the assistant")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 34)
        .background(DragArea())
    }

    private func permission(_ chat: ConnectDesk.Chat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(chat.name) wants to follow this call. It will read the transcript and can show you results here.")
                .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Allow") { desk.answer(chat.id, allow: true) }.buttonStyle(.borderedProminent)
                Button("Not now") { desk.answer(chat.id, allow: false) }
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.1))
    }

    private func chatStatus(_ chat: ConnectDesk.Chat) -> some View {
        // Whether it is still there also depends on how long ago it was heard from.
        TimelineView(.periodic(from: .now, by: 5)) { _ in
            let (text, color): (String, Color) = switch desk.status {
            case .working: ("\(chat.name) is working", .orange)
            case .gone: ("\(chat.name) stopped listening. Tell it to go on in its chat.", .red)
            case .listening, .none: ("\(chat.name) is listening. The arrow sends it something.", .green)
            }
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(text).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if let chat = desk.allowed { chatStatus(chat) }
            HStack(spacing: 6) {
                quick("What do I say?", "Something to say to what they said last", session.whatToSay)
                quick("Catch me up", "What is being discussed right now", session.catchUp)
                quick("What\u{2019}s left?", "What on your list hasn't come up yet", session.whatsLeft)
            }
            HStack(spacing: 6) {
                TextField("Ask about this meeting", text: $question)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .onSubmit {
                        session.ask(question)
                        question = ""
                    }
                if let chat = desk.allowed {
                    Button {
                        desk.send(question)
                        question = ""
                    } label: { Image(systemName: "paperplane").font(.system(size: 12)) }
                    .buttonStyle(.plain)
                    .disabled(question.trimmingCharacters(in: .whitespaces).isEmpty)
                    .help("Send this to \(chat.name), with what was just said")
                    .accessibilityLabel("Send to \(chat.name)")
                }
            }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
        }
        .padding(10)
    }

    private func quick(_ title: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11.5, weight: .medium)).lineLimit(1).frame(maxWidth: .infinity).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.08)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct AssistGoals: View {
    @ObservedObject var assistant: MeetingAssistant
    @ObservedObject var session: AssistSession
    @State private var draft = ""
    @State private var showsQuestions = false
    @State private var hovered: UUID?

    private var previous: [MeetingGoal] { assistant.isSample ? [] : assistant.previousGoals }

    private struct Group: Identifiable {
        let title: String
        let goals: [MeetingGoal]
        var id: String { title }
    }

    /// Being interviewed, the user's own questions stay folded away until it is their turn.
    private var hidesQuestions: Bool { session.brief?.role == .answering && !session.isTurnToAsk && !showsQuestions }

    private var groups: [Group] {
        let isAnswering = session.brief?.role == .answering
        func group(_ title: String, _ belongs: (MeetingGoal.Kind) -> Bool) -> Group {
            Group(title: title, goals: session.goals.filter { belongs($0.kind ?? .ask) })
        }
        let ask = group(isAnswering ? "Ask them" : "Find out") { $0 == .ask }
        let say = group("Get across") { $0 == .say }
        let expect = group("They should mention") { $0 == .expect }
        let owe = group("You\u{2019}ll get back to them") { $0 == .owe }
        let order = isAnswering ? (hidesQuestions ? [say, owe] : [ask, say, expect, owe]) : [ask, expect, say, owe]
        return order.filter { !$0.goals.isEmpty }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if groups.isEmpty, !hidesQuestions { heading("Find out") }
            // A long list scrolls by itself, so new answers below always stay in view.
            if !groups.isEmpty {
                ViewThatFits(in: .vertical) {
                    list.frame(maxWidth: .infinity, alignment: .leading)
                    ScrollView { list }
                }
                .frame(maxHeight: 130)
                .fixedSize(horizontal: false, vertical: groups.count == 1 && groups[0].goals.count <= 3)
            }
            if hidesQuestions {
                let count = session.goals.filter { ($0.kind == .ask || $0.kind == nil || $0.kind == .expect) && !$0.isSettled }.count
                if count > 0 {
                    Button("\(count == 1 ? "1 question" : "\(count) questions") for them") { showsQuestions = true }
                        .buttonStyle(.link).font(.system(size: 12)).help("Opens by itself when they ask whether you have questions")
                }
            }
            if session.brief == nil, !assistant.isSample { briefPicker }
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "plus.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Add a question you need answered", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .onSubmit {
                        session.addGoals(draft)
                        draft = ""
                    }
            }
            .font(.system(size: 12.5))
            if session.goals.isEmpty, session.brief == nil, assistant.suggestedBrief == nil, !previous.isEmpty {
                Button("Use the \(previous.count == 1 ? "question" : "\(previous.count) questions") from last time") {
                    session.addGoals(previous.map(\.text).joined(separator: "\n"))
                }
                .buttonStyle(.link)
                .font(.system(size: 12))
                .help(previous.map(\.text).joined(separator: "\n"))
            }
        }
    }

    @ViewBuilder private var briefPicker: some View {
        if let brief = assistant.suggestedBrief {
            Button { assistant.use(brief) } label: {
                Label("Use \u{201C}\(brief.title)\u{201D}", systemImage: "doc.text").lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("The brief you prepared for this call")
        } else if !assistant.briefs.isEmpty {
            Menu("Use a brief") {
                ForEach(assistant.briefs.prefix(15)) { brief in Button(brief.title) { assistant.use(brief) } }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .font(.system(size: 12))
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(groups) { group in
                heading(group.title)
                rows(group.goals)
            }
        }
    }

    private func rows(_ goals: [MeetingGoal]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(goals) { goal in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Button { session.toggleGoal(goal.id) } label: {
                        Image(systemName: goal.isSettled ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(goal.isSettled ? Color.green : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(goal.isSettled ? "Answered: \(goal.text)" : "Open: \(goal.text)")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(goal.text).foregroundStyle(goal.isSettled ? .secondary : .primary)
                        if let answer = goal.answer { Text(answer).fontWeight(.medium) }
                        if let heard = goal.heard, !goal.isSettled {
                            Text("Vague: \(heard)").foregroundStyle(.orange)
                            if let followUp = goal.followUp { Text(followUp).fontWeight(.medium) }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button { session.removeGoal(goal.id) } label: {
                        Image(systemName: "xmark").font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .opacity(hovered == goal.id ? 1 : 0)
                    .accessibilityLabel("Remove \(goal.text)")
                }
                .font(.system(size: 12.5))
                .onHover { hovered = $0 ? goal.id : hovered == goal.id ? nil : hovered }
            }
        }
    }
}

private struct AssistCardView: View {
    let card: AssistCard
    /// The chat that things can be sent to.
    let chat: String?
    let onRetry: () -> Void
    let onDismiss: () -> Void
    let onOwe: () -> Void
    let onSend: () -> Void
    @State private var isHovered = false

    private var isPrompt: Bool { card.kind == .suggestion || card.kind == .reminder }
    private var isSummary: Bool { card.kind == .asked && (card.title == "Catch me up" || card.title == "What's left") }

    private func action(_ icon: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 18, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // For a suggestion the question is the message; elsewhere it is only the subject.
                Text(card.kind == .suggestion ? "Worth asking" : card.kind == .reminder ? "Before you finish" : card.title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                Spacer(minLength: 0)
                if !isPrompt, !isSummary {
                    if let chat, card.kind != .chat { action("paperplane", "Send to \(chat)", onSend) }
                    action("clock.arrow.circlepath", "Get back to them later", onOwe)
                }
                Button(action: onDismiss) { Image(systemName: "xmark").font(.system(size: 9)).foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .opacity(isHovered ? 1 : 0)
                    .accessibilityLabel("Dismiss")
            }
            switch card.state {
            case .working:
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    if card.kind == .chat {
                        Text(card.text.isEmpty ? "Sent" : card.text).font(.system(size: 12)).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Text(card.startedAt, style: .timer).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing).frame(width: 40)
                    }
                }
            case .failed(let message):
                HStack(alignment: .firstTextBaseline) {
                    Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
                    Button("Try again", action: onRetry).buttonStyle(.link).font(.system(size: 12))
                }
            case .done where isPrompt:
                Text(card.title).font(.system(size: 14, weight: .medium))
                if !card.text.isEmpty { Text(card.text).font(.system(size: 11.5)).foregroundStyle(.secondary) }
            case .done:
                answer
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(
            card.kind == .reminder ? Color.orange.opacity(0.14) : isPrompt ? Color.accentColor.opacity(0.1) : Color.primary.opacity(0.05)))
        .onHover { isHovered = $0 }
    }

    /// The first line is what to say, so it is the one that can be read at a glance.
    private var answer: some View {
        let lines = card.text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                let isBullet = line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("\u{2022} ")
                let text = (try? AttributedString(markdown: isBullet ? String(line.dropFirst(2)) : line)) ?? AttributedString(line)
                if isBullet {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\u{2022}").foregroundStyle(.secondary)
                        Text(text)
                    }
                    .font(.system(size: 12.5))
                } else {
                    Text(text).font(.system(size: index == 0 ? 14 : 12.5, weight: index == 0 ? .medium : .regular))
                }
            }
            if !card.sources.isEmpty {
                Text("From \(card.sources.joined(separator: ", "))")
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }
}

/// Moves the panel, as a title bar would.
private struct DragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Area() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Area: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
}

struct MeetingAssistantSettings: View {
    @ObservedObject var assistant: MeetingAssistant
    @AppStorage(MeetingAssistant.answersKey) private var answers = true
    @AppStorage(MeetingAssistant.folderKey) private var folder = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("A small panel during recorded meetings. It ticks off what you wanted to find out, suggests what to ask, and answers what you're asked. While it's open, the live transcript goes to the same service that writes your notes.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Open it when a recording starts", isOn: $assistant.isOn)
            Toggle("Answer their questions without being asked", isOn: $answers)
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reference folder")
                    Text(folder.isEmpty ? "Text, Word and PDF files it may look things up in" : (folder as NSString).abbreviatingWithTildeInPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if !folder.isEmpty { Button("Remove") { folder = "" } }
                Button("Choose\u{2026}", action: choose)
            }
            Text("Notes from your earlier meetings are always searched. Only the passages that match a question are sent. Changes apply from the next meeting.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            ConnectSettings(assistant: assistant)
            Divider()
            HStack {
                Text("See it work on a made-up call. Nothing is recorded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(assistant.isSample ? "End sample call" : "Play sample call") {
                    if assistant.isSample { assistant.stopSample() } else { assistant.playSample() }
                }
                .disabled(!assistant.isSample && assistant.session != nil)
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use Folder"
        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
    }
}
