import AppKit
import SwiftUI

/// Connecting Claude and Codex, and the briefs they prepared.
struct ConnectSettings: View {
    @ObservedObject var assistant: MeetingAssistant
    @State private var copied: String?

    private var helper: String { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rhapsode-mcp").path }

    private var claudeCommand: String { "claude mcp add --scope user rhapsode -- \"\(helper)\" --max-wait 1500" }

    private var codexSettings: String {
        """
        [mcp_servers.rhapsode]
        command = "\(helper)"
        args = ["--max-wait", "1500"]
        tool_timeout_sec = 1600
        """
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Connect your chats", isOn: $assistant.isConnectable)
            Text("Claude and Codex can then prepare a call with you, practise it, and look things up while you talk. They can read your saved meetings. They see a live call only if you allow it on the panel.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if assistant.isConnectable {
                row("Claude Code", "Run this once in Terminal", "Copy Command", claudeCommand)
                row("ChatGPT and Codex", "Add this to ~/.codex/config.toml, then restart the app", "Copy Settings", codexSettings)
                Text("Then ask a new chat to \u{201C}prepare a call with Rhapsode\u{201D}, \u{201C}practise my interview\u{201D} or \u{201C}follow my call\u{201D}.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !assistant.briefs.isEmpty {
                Text("Briefs").font(.subheadline.weight(.semibold)).padding(.top, 2)
                ForEach(assistant.briefs.prefix(20)) { brief in BriefRow(brief: brief) { assistant.deleteBrief(brief.id) } }
            }
        }
    }

    private func row(_ title: String, _ hint: String, _ button: String, _ text: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(copied == title ? "Copied" : button) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = title
            }
            .help(text)
        }
    }
}

private struct BriefRow: View {
    let brief: MeetingBrief
    let onDelete: () -> Void
    @State private var isOpen = false

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(lines.enumerated()), id: \.offset) { Text($0.element) }
                Button("Move to Trash", role: .destructive, action: onDelete).controlSize(.small).padding(.top, 4)
            }
            .font(.caption)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 4)
        } label: {
            HStack {
                Text(brief.title).lineLimit(1)
                Spacer()
                Text(brief.updatedAt, style: .date).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var lines: [String] {
        brief.items.map { item in
            let lead = switch item.kind {
            case .say: "Get across: "
            case .expect: "They should mention: "
            default: "Find out: "
            }
            return lead + item.text
        }
            + brief.facts.map { "Fact\($0.confirmed ? "" : ", not confirmed"): \($0.text)" }
            + brief.answers.map { "If asked \u{201C}\($0.question)\u{201D}: \(([$0.say] + $0.cues).filter { !$0.isEmpty }.joined(separator: " / "))" }
            + brief.avoid.map { "Don\u{2019}t say: \($0)" }
    }
}
