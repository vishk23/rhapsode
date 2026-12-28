import AppKit
import SwiftUI

/// The assistant's floating panel: what the user needs to find out, then what it has to say.
struct AssistantView: View {
    @ObservedObject var assistant: MeetingAssistant
    @ObservedObject var session: AssistSession
    @State private var question = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            AssistGoals(session: session, previous: assistant.isSample ? [] : assistant.previousGoals)
                .padding(12)
            Divider()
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
                        AssistCardView(card: card, onRetry: { session.retry(card.id) }, onDismiss: { session.dismiss(card.id) })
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

    private var footer: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                quick("What do I say?", "Something to say to what they said last", session.whatToSay)
                quick("Catch me up", "What is being discussed right now", session.catchUp)
            }
            TextField("Ask about this meeting", text: $question)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                .onSubmit {
                    session.ask(question)
                    question = ""
                }
        }
        .padding(10)
    }

    private func quick(_ title: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .medium)).frame(maxWidth: .infinity).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.08)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct AssistGoals: View {
    @ObservedObject var session: AssistSession
    let previous: [MeetingGoal]
    @State private var draft = ""
    @State private var hovered: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Find out").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            // A long list scrolls by itself, so new answers below always stay in view.
            if !session.goals.isEmpty {
                ViewThatFits(in: .vertical) {
                    list.frame(maxWidth: .infinity, alignment: .leading)
                    ScrollView { list }
                }
                .frame(maxHeight: 130)
                .fixedSize(horizontal: false, vertical: session.goals.count <= 3)
            }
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
            if session.goals.isEmpty, !previous.isEmpty {
                Button("Use the \(previous.count == 1 ? "question" : "\(previous.count) questions") from last time") {
                    session.addGoals(previous.map(\.text).joined(separator: "\n"))
                }
                .buttonStyle(.link)
                .font(.system(size: 12))
                .help(previous.map(\.text).joined(separator: "\n"))
            }
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(session.goals) { goal in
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
    let onRetry: () -> Void
    let onDismiss: () -> Void
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // For a suggestion the question is the message; elsewhere it is only the subject.
                Text(card.kind == .suggestion ? "Worth asking" : card.title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Button(action: onDismiss) { Image(systemName: "xmark").font(.system(size: 9)).foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .opacity(isHovered ? 1 : 0)
                    .accessibilityLabel("Dismiss")
            }
            switch card.state {
            case .working:
                ProgressView().controlSize(.small)
            case .failed(let message):
                HStack(alignment: .firstTextBaseline) {
                    Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
                    Button("Try again", action: onRetry).buttonStyle(.link).font(.system(size: 12))
                }
            case .done where card.kind == .suggestion:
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
            card.kind == .suggestion ? Color.accentColor.opacity(0.1) : Color.primary.opacity(0.05)))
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
