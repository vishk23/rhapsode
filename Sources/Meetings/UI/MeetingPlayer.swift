import AVFoundation
import SwiftUI

/// Plays both tracks as one item, so they can't drift apart.
@MainActor
final class MeetingPlayer: ObservableObject {
    /// The time on its own, so ticking redraws the player bar and not the transcript.
    @MainActor
    final class Clock: ObservableObject {
        @Published fileprivate(set) var time: TimeInterval = 0
    }

    let clock = Clock()
    @Published private(set) var isPlaying = false
    /// Zero until there is something to play.
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var currentRowID: UUID?

    var rows: [UITranscriptRow] = [] { didSet { updateRow() } }

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var hasStarted = false

    func load(_ urls: [URL]) async {
        guard duration == 0 else { return }
        let mix = AVMutableComposition()
        for url in urls {
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            // One missing or damaged track shouldn't stop the other from playing.
            guard let source = try? await asset.loadTracks(withMediaType: .audio).first,
                  let range = try? await source.load(.timeRange), range.duration.seconds > 0,
                  let track = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            try? track.insertTimeRange(range, of: source, at: .zero)
        }
        guard !Task.isCancelled, duration == 0, mix.duration.seconds > 0 else { return }

        let item = AVPlayerItem(asset: mix)
        player.replaceCurrentItem(with: item)
        duration = mix.duration.seconds
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 5), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isPlaying = false
                self?.seek(to: 0)
            }
        }
    }

    func toggle() {
        guard duration > 0 else { return }
        if isPlaying { pause() } else { play() }
    }

    func play(from time: TimeInterval) {
        guard duration > 0 else { return }
        seek(to: time)
        play()
    }

    func seek(to time: TimeInterval) {
        let target = min(max(0, time), duration)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 16_000), toleranceBefore: .zero, toleranceAfter: .zero)
        clock.time = target
        updateRow()
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    /// The player keeps its observers, and so itself, alive until they are removed.
    func close() {
        pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        timeObserver = nil
        endObserver = nil
        player.replaceCurrentItem(with: nil)
        duration = 0
        hasStarted = false
        currentRowID = nil
    }

    private func play() {
        hasStarted = true
        player.play()
        isPlaying = true
        updateRow()
    }

    private func tick(_ time: TimeInterval) {
        guard isPlaying, time.isFinite else { return }
        clock.time = time
        updateRow()
    }

    private func updateRow() {
        let id = hasStarted ? UITranscript.rowID(at: clock.time, in: rows) : nil
        if id != currentRowID { currentRowID = id }
    }
}

struct MeetingPlayerBar: View {
    @ObservedObject var player: MeetingPlayer
    @ObservedObject var clock: MeetingPlayer.Clock
    /// Where the handle is while being dragged; seeking starts on release.
    @State private var dragged: TimeInterval?

    init(player: MeetingPlayer) {
        self.player = player
        clock = player.clock
    }

    private var time: TimeInterval { dragged ?? clock.time }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: player.toggle) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(player.isPlaying ? "Pause (Space)" : "Play (Space)")
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

            Text(UITimeText.clock(time))
                .frame(minWidth: 40, alignment: .trailing)
                .accessibilityHidden(true)
            Slider(value: Binding(get: { min(time, player.duration) }, set: { dragged = $0 }), in: 0...player.duration) {
                Text("Position")
            } onEditingChanged: { editing in
                if !editing, let target = dragged {
                    player.seek(to: target)
                    dragged = nil
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .accessibilityValue(UITimeText.spoken(time))
            Text(UITimeText.clock(player.duration))
                .foregroundStyle(.secondary)
                .frame(minWidth: 40, alignment: .leading)
                .accessibilityLabel("Length")
                .accessibilityValue(UITimeText.spoken(player.duration))
        }
        .font(.system(size: 11).monospacedDigit())
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }
}

/// Space plays and pauses, except while typing.
struct SpaceKeyHandler: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) { view.action = action }

    final class KeyView: NSView {
        var action: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      event.charactersIgnoringModifiers == " ",
                      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                      (window.firstResponder as? NSTextView)?.isEditable != true else { return event }
                // With keyboard navigation on, Space has to press the focused button instead.
                if NSApp.isFullKeyboardAccessEnabled, window.firstResponder !== window,
                   !(window.firstResponder is NSTableView) { return event }
                if !event.isARepeat { self.action?() }
                return nil
            }
        }
    }
}
