import Combine
import SwiftUI

/// The slow-moving part of the controller's state. Views watch this instead of the
/// controller, which publishes levels many times a second and would redraw everything.
@MainActor
final class MeetingUIModel: ObservableObject {
    static let shared = MeetingUIModel(controller: .shared)

    let controller: MeetingController
    let meters: MeetingMeters

    @Published private(set) var recordingState: MeetingController.RecordingState = .idle
    @Published private(set) var activeMeetingID: UUID?
    @Published private(set) var warning: String?
    @Published private(set) var detectedCallApp: String?
    /// Newest first.
    @Published private(set) var rows: [UIMeetingRow] = []
    /// The meeting on screen.
    @Published var openID: UUID?

    var isRecording: Bool { recordingState != .idle }

    init(controller: MeetingController) {
        self.controller = controller
        meters = MeetingMeters(controller: controller)
        controller.$recordingState.removeDuplicates().assign(to: &$recordingState)
        controller.$activeMeetingID.removeDuplicates().assign(to: &$activeMeetingID)
        controller.$warning.removeDuplicates().assign(to: &$warning)
        controller.$detectedCallApp.removeDuplicates().assign(to: &$detectedCallApp)
        controller.$meetings.map { $0.map(UIMeetingRow.init) }.removeDuplicates().assign(to: &$rows)
        // A new recording is always what you want to look at.
        controller.$activeMeetingID.removeDuplicates().compactMap { $0 }.map(Optional.some).assign(to: &$openID)
    }

    func start() {
        guard recordingState == .idle else { return }
        let app = detectedCallApp
        Task { await controller.startRecording(sourceApp: app) }
    }

    func stop() {
        guard recordingState == .recording || recordingState == .paused else { return }
        Task { await controller.stopRecording() }
    }

    func togglePause() {
        if recordingState == .paused { controller.resume() } else { controller.pause() }
    }
}

/// Time and levels, rounded so views only redraw for changes you can see.
@MainActor
final class MeetingMeters: ObservableObject {
    @Published private(set) var seconds = 0
    @Published private(set) var mic: Double = 0
    @Published private(set) var system: Double = 0

    var clock: String { UITimeText.clock(TimeInterval(seconds)) }

    init(controller: MeetingController) {
        controller.$elapsed.map { Int($0) }.removeDuplicates().assign(to: &$seconds)
        controller.$micLevel.map(Self.step).removeDuplicates().assign(to: &$mic)
        controller.$systemLevel.map(Self.step).removeDuplicates().assign(to: &$system)
    }

    private static func step(_ level: Float) -> Double {
        (Double(min(max(level, 0), 1)) * 12).rounded() / 12
    }
}

/// One saved meeting, for the detail screen.
@MainActor
final class MeetingDetailModel: ObservableObject {
    @Published private(set) var meeting: Meeting?
    @Published private(set) var rows: [UITranscriptRow] = []

    init(id: UUID, controller: MeetingController) {
        controller.$meetings.map { $0.first { $0.id == id } }.removeDuplicates().assign(to: &$meeting)
        controller.$meetings.map { $0.first { $0.id == id }?.segments ?? [] }
            .removeDuplicates().map(UITranscript.rows).assign(to: &$rows)
    }
}

@MainActor
final class LiveTranscriptModel: ObservableObject {
    @Published private(set) var rows: [UITranscriptRow] = []

    init(controller: MeetingController) {
        controller.$liveSegments.removeDuplicates().map(UITranscript.rows).assign(to: &$rows)
    }
}

// MARK: - Small shared pieces

struct LevelMeter: View {
    let label: String
    let level: Double

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            LevelBars(level: level)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label == "Me" ? "My microphone" : "Call audio")
        .accessibilityValue(level > 0.08 ? "Hearing sound" : "Quiet")
    }
}

struct LevelBars: View {
    let level: Double
    private static let shape: [Double] = [0.55, 0.85, 1, 0.75, 0.5]

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(Self.shape.indices, id: \.self) { index in
                Capsule()
                    .fill(level > 0.08 ? AnyShapeStyle(Color.green) : AnyShapeStyle(.quaternary))
                    .frame(width: 2.5, height: 3 + 11 * level * Self.shape[index])
            }
        }
        .frame(height: 14)
        .animation(.easeOut(duration: 0.12), value: level)
    }
}

struct RecordingDot: View {
    let state: MeetingController.RecordingState

    var body: some View {
        Group {
            if state == .paused {
                Image(systemName: "pause.fill").font(.system(size: 9)).foregroundStyle(.secondary)
            } else {
                Circle().fill(state == .recording ? Color.red : Color.secondary).frame(width: 8, height: 8)
            }
        }
        .frame(width: 10, height: 10)
        .accessibilityHidden(true)
    }
}

/// A strip across the top of a screen for progress, warnings and failures.
struct MeetingNotice<Trailing: View>: View {
    enum Kind { case progress, warning }

    let kind: Kind
    let text: String
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            switch kind {
            case .progress: ProgressView().controlSize(.small)
            case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Text(text)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(kind == .warning ? Color.orange.opacity(0.12) : Color.primary.opacity(0.05))
        )
        .accessibilityElement(children: .combine)
    }
}

extension MeetingNotice where Trailing == EmptyView {
    init(kind: Kind, text: String) {
        self.init(kind: kind, text: text) { EmptyView() }
    }
}

struct MeetingTitleField: View {
    let title: String
    let size: CGFloat
    let onRename: (String) -> Void

    @State private var draft: String
    @FocusState private var isFocused: Bool

    init(title: String, size: CGFloat, onRename: @escaping (String) -> Void) {
        self.title = title
        self.size = size
        self.onRename = onRename
        _draft = State(initialValue: title)
    }

    var body: some View {
        TextField("Title", text: $draft, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: size, weight: .bold))
            .lineLimit(1...3)
            .focused($isFocused)
            .accessibilityLabel("Meeting title")
            .onSubmit { isFocused = false }
            .onChange(of: draft) { _, new in
                // Saved as you type, so closing the window or quitting can't lose it.
                let clean = new.split(whereSeparator: \.isNewline).joined(separator: " ")
                    .trimmingCharacters(in: .whitespaces)
                if isFocused, !clean.isEmpty, clean != title { onRename(clean) }
            }
            .onChange(of: title) { _, new in
                if !isFocused { draft = new }
            }
            .onChange(of: isFocused) { _, focused in
                if !focused { draft = title }
            }
    }
}
