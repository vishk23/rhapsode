import AppKit
import Combine
import SwiftUI

/// The recording pill and the call prompt. Both float over other apps, including
/// full-screen calls, and never take the keyboard away from them.
@MainActor
final class MeetingPanels {
    static let shared = MeetingPanels()

    private static let pillOriginKey = "meeting_pill_origin"
    private static let assistantOriginKey = "meeting_assistant_origin"
    private let model = MeetingUIModel.shared
    private let assistant = MeetingAssistant.shared
    private var assistantPanel: NSPanel?
    private var assistantMoves: AnyCancellable?
    private var pill: NSPanel?
    private var prompt: NSPanel?
    private var promptTimer: Timer?
    private var pillMoves: AnyCancellable?
    private var isPlacingPill = false
    private var subscriptions: Set<AnyCancellable> = []

    func start(openNotes: @escaping () -> Void) {
        guard subscriptions.isEmpty else { return }
        model.$recordingState.map { $0 != .idle }.removeDuplicates().sink { [weak self] recording in
            if recording { self?.showPill(openNotes: openNotes) } else { self?.hidePill() }
        }.store(in: &subscriptions)

        model.$detectedCallApp.combineLatest(model.$recordingState.map { $0 == .idle })
            .map { app, isIdle in isIdle ? app : nil }
            .removeDuplicates()
            .sink { [weak self] app in
                if let app { self?.showPrompt(app: app) } else { self?.hidePrompt() }
            }.store(in: &subscriptions)

        assistant.start()
        assistant.$session.combineLatest(assistant.$isOn, assistant.$isSample).map { $1 || $2 ? $0 : nil }
            .removeDuplicates { $0 === $1 }
            .sink { [weak self] session in
                self?.hideAssistant()
                if let session { self?.showAssistant(session) }
            }.store(in: &subscriptions)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                self?.placePill()
                self?.placeAssistant()
            }.store(in: &subscriptions)
    }

    // MARK: Pill

    private func showPill(openNotes: @escaping () -> Void) {
        guard pill == nil else { return }
        let panel = Self.makePanel(RecordingPill(model: model, openNotes: openNotes))
        pill = panel
        placePill()
        pillMoves = NotificationCenter.default.publisher(for: NSWindow.didMoveNotification, object: panel).sink { [weak self] _ in
            guard let self, !self.isPlacingPill, let origin = self.pill?.frame.origin else { return }
            UserDefaults.standard.set(NSStringFromPoint(origin), forKey: Self.pillOriginKey)
        }
        panel.orderFrontRegardless()
    }

    private func placePill() {
        guard let pill, let main = NSScreen.main ?? NSScreen.screens.first else { return }
        isPlacingPill = true
        pill.setFrameOrigin(UIPanelPlacement.origin(
            saved: UserDefaults.standard.string(forKey: Self.pillOriginKey).map(NSPointFromString),
            size: pill.frame.size, screens: NSScreen.screens.map(\.visibleFrame), main: main.visibleFrame
        ))
        isPlacingPill = false
    }

    private func hidePill() {
        pillMoves = nil
        pill?.close()
        pill = nil
    }

    // MARK: Assistant

    private func showAssistant(_ session: AssistSession) {
        let panel = Self.makePanel(AssistantView(assistant: assistant, session: session), takesTyping: true)
        // Left out of screen sharing where macOS still allows an app to ask for that.
        panel.sharingType = .none
        assistantPanel = panel
        placeAssistant()
        assistantMoves = NotificationCenter.default.publisher(for: NSWindow.didMoveNotification, object: panel).sink { [weak self] _ in
            guard let self, !self.isPlacingPill, let origin = self.assistantPanel?.frame.origin else { return }
            UserDefaults.standard.set(NSStringFromPoint(origin), forKey: Self.assistantOriginKey)
        }
        panel.orderFrontRegardless()
    }

    private func placeAssistant() {
        guard let assistantPanel, let main = NSScreen.main ?? NSScreen.screens.first else { return }
        isPlacingPill = true
        let area = main.visibleFrame, size = assistantPanel.frame.size
        let saved = UserDefaults.standard.string(forKey: Self.assistantOriginKey).map(NSPointFromString)
            ?? NSPoint(x: area.maxX - size.width - 16, y: area.midY - size.height / 2)
        assistantPanel.setFrameOrigin(UIPanelPlacement.origin(
            saved: saved, size: size, screens: NSScreen.screens.map(\.visibleFrame), main: area))
        isPlacingPill = false
    }

    private func hideAssistant() {
        assistantMoves = nil
        assistantPanel?.close()
        assistantPanel = nil
    }

    // MARK: Prompt

    private func showPrompt(app: String) {
        hidePrompt()
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let panel = Self.makePanel(CallPrompt(app: app, onRecord: { [model] in model.start() },
                                              onDismiss: { [model] in model.controller.dismissDetectedCall() }))
        let area = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: area.maxX - panel.frame.width - 16, y: area.maxY - panel.frame.height - 12))
        panel.orderFrontRegardless()
        prompt = panel
        promptTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hidePrompt()
                self?.model.controller.dismissDetectedCall()
            }
        }
    }

    private func hidePrompt() {
        promptTimer?.invalidate()
        promptTimer = nil
        prompt?.close()
        prompt = nil
    }

    private static func makePanel<Content: View>(_ content: Content, takesTyping: Bool = false) -> NSPanel {
        let host = FirstClickHostingView(rootView: content)
        let panel = (takesTyping ? TypingPanel.self : NSPanel.self).init(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        // Below the dictation overlay, which must stay readable if the two ever meet.
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        return panel
    }
}

/// Can be typed in without bringing Rhapsode in front of the call.
private final class TypingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// These panels are never the key window, so without this the first click would only focus them.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct RecordingPill: View {
    @ObservedObject var model: MeetingUIModel
    @ObservedObject var assistant = MeetingAssistant.shared
    let openNotes: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                if model.warning != nil {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.orange)
                }
                RecordingClock(state: model.recordingState, meters: model.meters)
                    .frame(minWidth: 62, alignment: .leading)
                PillLevels(meters: model.meters)
            }
            .padding(.leading, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .overlay(ClickOrDrag(onClick: openNotes))
            .help(model.warning ?? "Open notes")
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Opens your notes")
            .accessibilityAction(.default, openNotes)

            Button { assistant.isOn.toggle() } label: {
                Image(systemName: "sparkles")
                    .font(.system(size: 12))
                    .foregroundStyle(assistant.isOn ? Color.accentColor : Color.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 4)
            .help(assistant.isOn ? "Close the assistant" : "Open the assistant")
            .accessibilityLabel(assistant.isOn ? "Close the assistant" : "Open the assistant")

            Button(action: model.stop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(.red))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(model.recordingState != .recording && model.recordingState != .paused)
            .padding(.trailing, 6)
            .help("Stop recording")
            .accessibilityLabel("Stop recording")
        }
        // A fixed width: the panel doesn't resize as the time grows.
        .frame(width: 222, height: 38)
        .background(Capsule(style: .circular).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(Capsule(style: .circular).strokeBorder(Color.primary.opacity(0.12)))
    }
}

private struct PillLevels: View {
    @ObservedObject var meters: MeetingMeters

    var body: some View {
        HStack(spacing: 8) {
            LevelBars(level: meters.mic).help("Me").accessibilityHidden(true)
            LevelBars(level: meters.system).help("Them").accessibilityHidden(true)
        }
    }
}

/// Dragging moves the panel; a click without a drag opens the notes.
private struct ClickOrDrag: NSViewRepresentable {
    let onClick: () -> Void

    func makeNSView(context: Context) -> MouseView { MouseView() }
    func updateNSView(_ view: MouseView, context: Context) { view.onClick = onClick }

    final class MouseView: NSView {
        var onClick: (() -> Void)?
        private var pressed: NSEvent?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { pressed = event }

        override func mouseDragged(with event: NSEvent) {
            guard let start = pressed else { return }
            let distance = hypot(event.locationInWindow.x - start.locationInWindow.x,
                                 event.locationInWindow.y - start.locationInWindow.y)
            // A shaky click shouldn't count as a drag.
            guard distance > 3 else { return }
            pressed = nil
            window?.performDrag(with: start)
        }

        override func mouseUp(with event: NSEvent) {
            if pressed != nil { onClick?() }
            pressed = nil
        }
    }
}

struct CallPrompt: View {
    let app: String
    let onRecord: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(app) call detected")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text("Let the others know if you record.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button(action: onRecord) { Text("Record").frame(minWidth: 60) }
                        .buttonStyle(PromptButtonStyle(isMain: true))
                    Button(action: onDismiss) { Text("Not now").frame(minWidth: 60) }
                        .buttonStyle(PromptButtonStyle(isMain: false))
                }
                .padding(.top, 9)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .frame(width: 270)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.12)))
    }
}

/// Standard buttons look disabled in a panel that is never the key window.
private struct PromptButtonStyle: ButtonStyle {
    let isMain: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(isMain ? Color.white : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(isMain ? Color.accentColor : Color.primary.opacity(0.08)))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
