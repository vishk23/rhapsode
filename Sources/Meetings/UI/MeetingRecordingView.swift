import SwiftUI

/// The screen for a meeting that is being recorded: your notes first, everything else around them.
struct MeetingRecordingView: View {
    let id: UUID
    @ObservedObject var model: MeetingUIModel
    let onBack: () -> Void

    @ObservedObject private var assistant = MeetingAssistant.shared
    @StateObject private var detail: MeetingDetailModel
    @AppStorage("meeting_live_transcript_hidden") private var hidesTranscript = false

    init(id: UUID, model: MeetingUIModel, onBack: @escaping () -> Void) {
        self.id = id
        self.model = model
        self.onBack = onBack
        _detail = StateObject(wrappedValue: MeetingDetailModel(id: id, controller: model.controller))
    }

    private var controller: MeetingController { model.controller }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                toolbar
                Divider()
                HStack(spacing: 0) {
                    notes
                    if !hidesTranscript {
                        Divider()
                        liveTranscript.frame(width: min(340, max(220, proxy.size.width * 0.34)))
                    }
                }
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 14) {
            Button(action: onBack) { Image(systemName: "chevron.left") }
                .help("All meetings")
                .accessibilityLabel("All meetings")
            RecordingClock(state: model.recordingState, meters: model.meters)
            Spacer(minLength: 4)
            RecordingLevels(meters: model.meters)
            Spacer(minLength: 4)
            Button { assistant.isOn.toggle() } label: {
                Label(assistant.isOn ? "Close assistant" : "Open assistant", systemImage: "sparkles")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(assistant.isOn ? Color.accentColor : Color.primary)
            }
            .help(assistant.isOn ? "Close the assistant" : "Open the assistant: it answers questions and tracks what you need to find out")
            Button {
                hidesTranscript.toggle()
            } label: {
                Label(hidesTranscript ? "Show transcript" : "Hide transcript", systemImage: "sidebar.right")
                    .labelStyle(.iconOnly)
            }
            .help(hidesTranscript ? "Show the live transcript" : "Hide the live transcript")
            Button(action: model.togglePause) {
                Label(model.recordingState == .paused ? "Resume" : "Pause",
                      systemImage: model.recordingState == .paused ? "record.circle" : "pause.fill")
            }
            .disabled(!canStop)
            Button(action: model.stop) {
                Label("Stop", systemImage: "stop.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(!canStop)
            .help("Stop and write the notes")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var canStop: Bool { model.recordingState == .recording || model.recordingState == .paused }

    private var notes: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                if let meeting = detail.meeting {
                    MeetingTitleField(title: meeting.title, size: 24) { controller.rename(id, to: $0) }
                }
                if let warning = model.warning {
                    MeetingNotice(kind: .warning, text: warning)
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity)

            MarkdownEditor(
                initialText: controller.meetings.first { $0.id == id }?.userNotes ?? "",
                placeholder: "Type your notes here"
            ) { controller.updateUserNotes($0, for: id) }
                .id(id)

            Text("Let the others know you're recording.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: 680, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
        }
    }

    private var liveTranscript: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Live transcript")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            Divider()
            LiveTranscriptView(controller: controller) { key in
                detail.meeting?.displayName(forSpeaker: key) ?? Meeting(title: "").displayName(forSpeaker: key)
            }
        }
        .background(Color.primary.opacity(0.025))
    }
}

/// Separate views, so a tick or a level change redraws just them.
struct RecordingClock: View {
    let state: MeetingController.RecordingState
    @ObservedObject var meters: MeetingMeters

    var body: some View {
        HStack(spacing: 7) {
            RecordingDot(state: state)
            switch state {
            case .starting: Text("Starting")
            case .stopping: Text("Saving")
            case .idle, .recording, .paused:
                Text(meters.clock).font(.system(size: 13, weight: .medium).monospacedDigit())
            }
        }
        .font(.system(size: 13, weight: .medium))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state == .paused ? "Paused" : state == .stopping ? "Saving" : "Recording")
        .accessibilityValue(UITimeText.spoken(TimeInterval(meters.seconds)))
    }
}

struct RecordingLevels: View {
    @ObservedObject var meters: MeetingMeters

    var body: some View {
        HStack(spacing: 14) {
            LevelMeter(label: "Me", level: meters.mic)
            LevelMeter(label: "Them", level: meters.system)
        }
    }
}
