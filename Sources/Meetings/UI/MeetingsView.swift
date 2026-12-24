import SwiftUI

/// The Meetings tab: the list, and beside it (or instead of it, in a small window) one meeting.
struct MeetingsView: View {
    private enum Focus { case search, list }

    @ObservedObject var model: MeetingUIModel
    @State private var query: String
    /// Meetings matching the query; nil when not searching.
    @State private var matches: Set<UUID>?
    @FocusState private var focus: Focus?

    init(model: MeetingUIModel, query: String = "") {
        self.model = model
        _query = State(initialValue: query)
    }

    private var openRow: UIMeetingRow? { model.rows.first { $0.id == model.openID } }

    var body: some View {
        GeometryReader { proxy in
            let isWide = proxy.size.width >= 780
            Group {
                if model.isRecording, let id = model.activeMeetingID, model.openID == id {
                    MeetingRecordingView(id: id, model: model) { model.openID = nil }.id(id)
                } else if model.rows.isEmpty {
                    emptyState
                } else if isWide {
                    HStack(spacing: 0) {
                        list.frame(width: 290)
                        Divider()
                        if let openRow {
                            detail(openRow.id, onBack: nil)
                        } else {
                            Text("Choose a meeting to see its notes.")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                } else if let openRow {
                    detail(openRow.id) { model.openID = nil }
                } else {
                    list
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .onAppear {
                if isWide, model.openID == nil { model.openID = model.rows.first?.id }
            }
        }
        .background(searchShortcut)
        .defaultFocus($focus, .list)
        .task(id: SearchKey(query: query, rows: model.rows)) { await search() }
    }

    private func detail(_ id: UUID, onBack: (() -> Void)?) -> some View {
        MeetingDetailView(id: id, controller: model.controller, onBack: onBack)
            .id(id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: List

    private var list: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                if model.isRecording {
                    Button { model.openID = model.activeMeetingID } label: {
                        HStack {
                            RecordingClock(state: model.recordingState, meters: model.meters)
                            Spacer()
                            Text("Open notes")
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        }
                        .padding(.vertical, 3)
                        .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                } else {
                    Button(action: model.start) {
                        Label("Start recording", systemImage: "record.circle").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    if let warning = model.warning {
                        MeetingNotice(kind: .warning, text: warning)
                    }
                }
                searchField
            }
            .padding(12)

            let days = UIMeetingDay.group(model.rows.filter { matches?.contains($0.id) ?? true })
            if days.isEmpty {
                Text("No meetings match \u{201C}\(query)\u{201D}")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(24)
                    .frame(maxHeight: .infinity, alignment: .top)
            } else {
                List(selection: $model.openID) {
                    ForEach(days) { day in
                        Section(day.title) {
                            ForEach(day.rows) { row in
                                MeetingRowView(row: row).tag(row.id).listRowSeparator(.hidden)
                            }
                        }
                        .listSectionSeparator(.hidden)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .focused($focus, equals: .list)
                .accessibilityLabel("Meetings")
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search", text: $query)
                .textFieldStyle(.plain)
                .focused($focus, equals: .search)
                .onExitCommand {
                    query = ""
                    focus = .list
                }
                .accessibilityLabel("Search meetings")
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
    }

    private var searchShortcut: some View {
        Button("Search meetings") {
            // In a small window the open meeting covers the list.
            if focus != .search, NSApp.keyWindow?.contentView.map({ $0.bounds.width < 780 }) == true { model.openID = nil }
            DispatchQueue.main.async { focus = .search }
        }
        .keyboardShortcut("f")
        .opacity(0)
        .accessibilityHidden(true)
    }

    private struct SearchKey: Equatable {
        let query: String
        let rows: [UIMeetingRow]
    }

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            matches = nil
            return
        }
        // Searching reads every transcript, so wait for a pause in typing.
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        matches = Set(model.controller.search(text).map(\.id))
    }

    // MARK: Empty

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "text.quote")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("No meetings yet").font(.system(size: 20, weight: .semibold))
            Text("Record a call or a conversation. Type what matters while you talk, and get finished notes when you stop.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(maxWidth: 360)
            Button(action: model.start) {
                Label(model.recordingState == .idle ? "Start recording" : "Starting", systemImage: "record.circle")
                    .padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.recordingState != .idle)
            .padding(.top, 6)
            if let warning = model.warning {
                MeetingNotice(kind: .warning, text: warning).frame(maxWidth: 420)
            } else {
                Text("Let the others know you're recording.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MeetingRowView: View {
    let row: UIMeetingRow

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.title)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(2)
            HStack(spacing: 5) {
                status
                Text(details).lineLimit(1)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 5)
        .help(row.title)
        .accessibilityElement(children: .combine)
    }

    private var details: String {
        let time = row.createdAt.formatted(date: .omitted, time: .shortened)
        return (row.status == .recording ? [time, row.sourceApp]
                                         : [time, UITimeText.duration(row.duration), row.sourceApp])
            .compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private var status: some View {
        switch row.status {
        case .ready:
            EmptyView()
        case .recording:
            Circle().fill(.red).frame(width: 7, height: 7).accessibilityLabel("Recording")
        case .processing(let step):
            ProgressView().controlSize(.mini).help(step).accessibilityLabel(step)
        case .failed(let message):
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .help(message).accessibilityLabel("Needs attention")
        }
    }
}
