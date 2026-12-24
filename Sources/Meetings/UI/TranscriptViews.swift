import SwiftUI

/// The finished transcript. Click a line to hear it, a name to change it.
struct TranscriptView: View {
    let rows: [UITranscriptRow]
    let name: (String) -> String
    @ObservedObject var player: MeetingPlayer
    let onRename: (_ speaker: String, _ name: String) -> Void

    @State private var renamingRow: UUID?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    TranscriptLine(
                        row: row, name: name(row.speaker), canPlay: player.duration > 0,
                        isCurrent: row.id == player.currentRowID, isRenaming: renamingRow == row.id,
                        onPlay: { player.play(from: row.start) },
                        onRename: { onRename(row.speaker, $0) },
                        setRenaming: { renamingRow = $0 ? row.id : nil }
                    )
                    .equatable()
                }
            }
            .frame(maxWidth: 720)
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct TranscriptLine: View, Equatable {
    let row: UITranscriptRow
    let name: String
    let canPlay: Bool
    let isCurrent: Bool
    let isRenaming: Bool
    let onPlay: () -> Void
    let onRename: (String) -> Void
    let setRenaming: (Bool) -> Void

    @State private var isHovered = false

    /// Only what is drawn; the closures always do the same thing for the same row.
    nonisolated static func == (left: Self, right: Self) -> Bool {
        left.row == right.row && left.name == right.name && left.canPlay == right.canPlay
            && left.isCurrent == right.isCurrent && left.isRenaming == right.isRenaming
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if row.startsTurn {
                Button { setRenaming(true) } label: { SpeakerName(speaker: row.speaker, name: name) }
                    .buttonStyle(.plain)
                    .help("Rename")
                    .accessibilityLabel(name)
                    .accessibilityHint("Renames this speaker everywhere")
                    .popover(isPresented: Binding(get: { isRenaming }, set: setRenaming), arrowEdge: .bottom) {
                        RenameSpeaker(name: name) { onRename($0); setRenaming(false) }
                    }
                    .padding(.leading, 60)
                    .padding(.top, 14)
                    .padding(.bottom, 2)
            }
            Button(action: onPlay) {
                TranscriptText(row: row, showsPlay: isHovered && canPlay)
                    .padding(.vertical, 4)
                    .padding(.trailing, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isCurrent ? Color.accentColor.opacity(0.14) : Color.primary.opacity(isHovered && canPlay ? 0.05 : 0))
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(canPlay)
            .onHover { isHovered = $0 }
            .accessibilityLabel("\(name), \(UITimeText.spoken(row.start)): \(row.text)")
            .accessibilityHint(canPlay ? "Plays from here" : "")
        }
        .contextMenu {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.text, forType: .string)
            }
            if row.startsTurn { Button("Rename \(name)…") { setRenaming(true) } }
        }
    }
}

private struct TranscriptText: View {
    let row: UITranscriptRow
    var showsPlay = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            ZStack(alignment: .trailing) {
                Text(UITimeText.clock(row.start))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .opacity(showsPlay ? 0 : 1)
                if showsPlay {
                    Image(systemName: "play.fill").font(.system(size: 10)).foregroundStyle(Color.accentColor)
                }
            }
            .frame(width: 48, alignment: .trailing)
            Text(row.text)
                .font(.system(size: 13.5))
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SpeakerName: View {
    let speaker: String
    let name: String

    /// Colour sits in the dot, not the name, so names stay readable in light and dark.
    private var color: Color {
        if speaker == TranscriptSegment.me { return .accentColor }
        let others: [Color] = [.orange, .teal, .purple, .pink, .green, .brown]
        return others[max(0, (Int(speaker.dropFirst()) ?? 1) - 1) % others.count]
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
        }
        .contentShape(Rectangle())
    }
}

private struct RenameSpeaker: View {
    @State var name: String
    let onSave: (String) -> Void
    @FocusState private var isFocused: Bool

    private var clean: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Who is this?").font(.system(size: 12, weight: .semibold))
            HStack {
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .focused($isFocused)
                    .onSubmit(save)
                Button("Save", action: save).disabled(clean.isEmpty)
            }
            Text("Changes the name everywhere in this meeting.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(14)
        .onAppear { isFocused = true }
    }

    private func save() {
        if !clean.isEmpty { onSave(clean) }
    }
}

// MARK: - Live

/// The rough transcript during a recording. Follows new lines unless you scrolled up.
struct LiveTranscriptView: View {
    @StateObject private var model: LiveTranscriptModel
    let name: (String) -> String
    @StateObject private var follower = ScrollFollower()

    init(controller: MeetingController, name: @escaping (String) -> String) {
        _model = StateObject(wrappedValue: LiveTranscriptModel(controller: controller))
        self.name = name
    }

    var body: some View {
        if model.rows.isEmpty {
            Text("Words show up here as people talk.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.rows) { row in
                        VStack(alignment: .leading, spacing: 3) {
                            if row.startsTurn {
                                SpeakerName(speaker: row.speaker, name: name(row.speaker)).padding(.top, 12)
                            }
                            Text(row.text)
                                .font(.system(size: 13))
                                .lineSpacing(2)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.bottom, 4)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .background(ScrollFollowerAnchor(follower: follower))
            }
            .onDisappear(perform: follower.detach)
            .overlay(alignment: .bottom) {
                if !follower.isAtBottom {
                    Button { follower.jumpToBottom() } label: {
                        Label("Latest", systemImage: "arrow.down").font(.system(size: 11, weight: .medium))
                    }
                    .controlSize(.small)
                    .padding(.bottom, 10)
                }
            }
        }
    }
}

/// Keeps a scroll view at its end as content grows, but only if it was already there.
/// AppKit tells content growth and user scrolling apart; SwiftUI on macOS 14 can't.
@MainActor
final class ScrollFollower: ObservableObject {
    @Published private(set) var isAtBottom = true
    /// The same, but always current: scrolling can happen during a layout pass, when
    /// publishing isn't allowed, so `isAtBottom` follows a moment later.
    private var isPinned = true
    private weak var scrollView: NSScrollView?
    private var observers: [NSObjectProtocol] = []
    private var knownHeights: [CGFloat] = []

    /// Content and window height. A change in either moves the end without any scrolling.
    private var heights: [CGFloat] {
        guard let scrollView, let document = scrollView.documentView else { return [] }
        return [document.frame.height, scrollView.contentView.bounds.height]
    }

    func attach(to scrollView: NSScrollView) {
        guard self.scrollView !== scrollView, let document = scrollView.documentView else { return }
        detach()
        self.scrollView = scrollView
        scrollView.contentView.postsBoundsChangedNotifications = true
        document.postsFrameChangedNotifications = true
        observers = [(NSView.boundsDidChangeNotification, scrollView.contentView),
                     (NSView.frameDidChangeNotification, document)].map { name, view in
            NotificationCenter.default.addObserver(forName: name, object: view, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.didMove() }
            }
        }
        didMove()
    }

    func detach() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        knownHeights = []
    }

    func jumpToBottom() {
        guard let scrollView, let document = scrollView.documentView else { return }
        setPinned(true)
        let end = max(0, document.frame.height - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? end : 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func didMove() {
        guard let scrollView, let document = scrollView.documentView else { return }
        if heights != knownHeights {
            knownHeights = heights
            if isPinned { jumpToBottom() }
            return
        }
        let visible = scrollView.contentView.bounds
        setPinned((document.isFlipped ? document.frame.height - visible.maxY : visible.minY) < 24)
    }

    private func setPinned(_ value: Bool) {
        guard isPinned != value else { return }
        isPinned = value
        DispatchQueue.main.async { self.isAtBottom = self.isPinned }
    }
}

private struct ScrollFollowerAnchor: NSViewRepresentable {
    let follower: ScrollFollower

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            if let scrollView = view.enclosingScrollView { follower.attach(to: scrollView) }
        }
    }
}
