import SwiftUI
import UniformTypeIdentifiers

struct MeetingDetailView: View {
    private enum Tab: String, CaseIterable { case notes = "Notes", transcript = "Transcript" }
    private enum Editing { case notes, userNotes }

    let id: UUID
    let controller: MeetingController
    /// Set when the list isn't beside this view.
    let onBack: (() -> Void)?

    @StateObject private var model: MeetingDetailModel
    @StateObject private var player = MeetingPlayer()
    @State private var tab: Tab
    @State private var editing: Editing?
    @State private var isRewriting = false
    @State private var templateToConfirm: MeetingTemplate?
    @State private var confirmingTrash = false
    @State private var justCopied = false
    @State private var exportError: String?

    init(id: UUID, controller: MeetingController, onBack: (() -> Void)? = nil, showsTranscript: Bool = false) {
        self.id = id
        self.controller = controller
        self.onBack = onBack
        _model = StateObject(wrappedValue: MeetingDetailModel(id: id, controller: controller))
        _tab = State(initialValue: showsTranscript ? .transcript : .notes)
    }

    var body: some View {
        if let meeting = model.meeting {
            VStack(spacing: 0) {
                toolbar(meeting)
                header(meeting)
                if editing != nil {
                    editor(meeting)
                } else if tab == .notes {
                    notes(meeting)
                } else {
                    transcript(meeting)
                }
                if player.duration > 0, editing == nil, tab == .transcript || player.isPlaying {
                    Divider()
                    MeetingPlayerBar(player: player)
                }
            }
            .background(SpaceKeyHandler(action: player.toggle).accessibilityHidden(true))
            .task(id: isBusy(meeting)) { await loadAudio() }
            .onChange(of: model.rows, initial: true) { _, rows in player.rows = rows }
            .onDisappear(perform: player.close)
            .alert("Replace your edits?", isPresented: isPresented($templateToConfirm), presenting: templateToConfirm) { template in
                Button("Rewrite notes", role: .destructive) { rewrite(with: template) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("You changed these notes. Rewriting them will replace your changes. The notes you typed during the meeting are kept.")
            }
            .alert("Move this meeting to the Trash?", isPresented: $confirmingTrash) {
                Button("Move to Trash", role: .destructive) {
                    player.close()
                    controller.delete(id)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Its notes, transcript and audio go with it.")
            }
            .alert("Couldn't save the file", isPresented: isPresented($exportError), presenting: exportError) { _ in
                Button("OK") {}
            } message: { Text($0) }
        }
    }

    // MARK: Top

    private func toolbar(_ meeting: Meeting) -> some View {
        HStack(spacing: 8) {
            if let onBack {
                Button(action: onBack) { Image(systemName: "chevron.left") }
                    .help("All meetings")
                    .accessibilityLabel("All meetings")
            }
            if editing != nil {
                Text(editing == .notes ? "Editing notes" : "Editing what you typed")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { editing = nil }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Done (Command-Return)")
            } else {
                Picker("Show", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 8)
                ViewThatFits(in: .horizontal) {
                    actions(meeting, iconsOnly: false).labelStyle(.titleAndIcon)
                    actions(meeting, iconsOnly: true).labelStyle(.iconOnly)
                }
            }
        }
        .controlSize(.regular)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func actions(_ meeting: Meeting, iconsOnly: Bool) -> some View {
        HStack(spacing: 8) {
            Button { copy(meeting) } label: {
                Label(justCopied ? "Copied" : "Copy", systemImage: justCopied ? "checkmark" : "square.on.square")
            }
            .disabled(tab == .notes ? shownNotes(meeting).isEmpty : model.rows.isEmpty)
            .help(tab == .notes ? "Copy the notes" : "Copy the transcript")

            if tab == .notes, !meeting.notes.isEmpty {
                Button { editing = .notes } label: { Label("Edit", systemImage: "pencil") }
                    .disabled(isBusy(meeting))
                    .help("Edit the notes")
            }
            if !meeting.segments.isEmpty {
                Menu {
                    ForEach(MeetingTemplate.all) { template in
                        Button {
                            if meeting.notesEditedByUser { templateToConfirm = template } else { rewrite(with: template) }
                        } label: {
                            if template.id == meeting.templateID {
                                Label(template.name, systemImage: "checkmark").labelStyle(.titleAndIcon)
                            } else {
                                Text(template.name)
                            }
                        }
                    }
                } label: {
                    // A menu button squeezes an icon against its title, so it shows one or the other.
                    if iconsOnly {
                        Label("Rewrite notes", systemImage: "arrow.clockwise")
                    } else {
                        Text("Rewrite notes")
                    }
                }
                .fixedSize()
                .disabled(isBusy(meeting))
                .help("Write the notes again in a different style")
            }
            Menu {
                Button("Export Markdown…") { export(meeting) }
                Divider()
                Button("Move to Trash…", role: .destructive) { confirmingTrash = true }
            } label: {
                Label("More", systemImage: "ellipsis").labelStyle(.iconOnly)
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")
        }
        .fixedSize()
    }

    private func header(_ meeting: Meeting) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            MeetingTitleField(title: meeting.title, size: 24) { controller.rename(id, to: $0) }
            Text(details(meeting))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            switch meeting.status {
            case .processing(let step):
                MeetingNotice(kind: .progress, text: step).padding(.top, 6)
            case .failed(let message):
                MeetingNotice(kind: .warning, text: message) {
                    Button("Try again") { Task { await controller.reprocess(id) } }
                }
                .padding(.top, 6)
            case .ready, .recording:
                if isRewriting { MeetingNotice(kind: .progress, text: "Rewriting your notes").padding(.top, 6) }
            }
        }
        .frame(maxWidth: 680, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
    }

    private func details(_ meeting: Meeting) -> String {
        [meeting.createdAt.formatted(date: .abbreviated, time: .shortened),
         UITimeText.duration(meeting.duration), meeting.sourceApp]
            .compactMap { $0 }.joined(separator: "  ·  ")
    }

    // MARK: Content

    @ViewBuilder
    private func notes(_ meeting: Meeting) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if !meeting.notes.isEmpty {
                    MarkdownText(markdown: meeting.notes) { line in
                        guard !isBusy(meeting) else { return }
                        controller.updateNotes(UIMarkdown.togglingCheckbox(in: meeting.notes, line: line), for: id)
                    }
                } else if meeting.userNotes.isEmpty || meeting.status == .ready {
                    Text(isBusy(meeting) ? "Your notes will show up here." : "There are no notes for this meeting.")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                if !meeting.userNotes.isEmpty {
                    userNotes(meeting)
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
    }

    private func userNotes(_ meeting: Meeting) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("What you typed")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Edit") { editing = .userNotes }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel("Edit what you typed")
            }
            MarkdownText(markdown: meeting.userNotes) { line in
                controller.updateUserNotes(UIMarkdown.togglingCheckbox(in: meeting.userNotes, line: line), for: id)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.07)))
    }

    @ViewBuilder
    private func editor(_ meeting: Meeting) -> some View {
        if editing == .notes {
            MarkdownEditor(initialText: meeting.notes, placeholder: "Notes") { controller.updateNotes($0, for: id) }
                .id("notes")
        } else {
            MarkdownEditor(initialText: meeting.userNotes, placeholder: "What you typed") {
                controller.updateUserNotes($0, for: id)
            }
            .id("userNotes")
        }
    }

    @ViewBuilder
    private func transcript(_ meeting: Meeting) -> some View {
        if model.rows.isEmpty {
            Text(isBusy(meeting) ? "The transcript will show up here." : "There is no transcript for this meeting.")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            TranscriptView(rows: model.rows, name: meeting.displayName(forSpeaker:), player: player) { speaker, name in
                controller.setSpeakerName(name, for: speaker, in: id)
            }
        }
    }

    // MARK: Actions

    private func isBusy(_ meeting: Meeting) -> Bool {
        if case .processing = meeting.status { return true }
        return isRewriting
    }

    private func shownNotes(_ meeting: Meeting) -> String {
        meeting.notes.isEmpty ? meeting.userNotes : meeting.notes
    }

    private func copy(_ meeting: Meeting) {
        if tab == .notes {
            let notes = shownNotes(meeting)
            MarkdownRenderer.write(MarkdownRenderer.render(notes), plain: notes, to: .general)
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(
                UITranscript.plainText(model.rows, name: meeting.displayName(forSpeaker:)), forType: .string)
        }
        justCopied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            justCopied = false
        }
    }

    private func rewrite(with template: MeetingTemplate) {
        tab = .notes
        isRewriting = true
        Task {
            await controller.regenerateNotes(for: id, templateID: template.id)
            isRewriting = false
        }
    }

    private func export(_ meeting: Meeting) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = UIExport.fileName(title: meeting.title, date: meeting.createdAt)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try controller.markdownExport(for: id).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func loadAudio() async {
        let urls = [MeetingTrack.system, .mic].compactMap { controller.audioURL(for: id, track: $0) }
        await player.load(urls)
    }

    private func isPresented<Value>(_ value: Binding<Value?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }
}
