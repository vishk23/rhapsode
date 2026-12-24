import Foundation

enum DictationShortcutAction: Equatable {
    case start(RecordingTriggerMode)
    case stop
    case switchedToToggle
    /// The hold shortcut was only tapped. Keep recording this long in case a
    /// second press locks it, then call `expireSecondTap`.
    case awaitSecondTap(TimeInterval)
    /// A tap that no second press followed: throw the recording away, quietly.
    case discard
}

final class DictationShortcutSessionController {
    /// A longer press is someone talking, and is transcribed on release.
    static let maxTapDuration: TimeInterval = 0.25
    static let secondTapWindow: TimeInterval = 0.35

    private(set) var activeMode: RecordingTriggerMode?
    private(set) var toggleStopArmed = false
    /// Set when a double tap locked the recording, so the hold shortcut stops it.
    private(set) var holdShortcutStops = false
    private var holdStartedAt: TimeInterval?
    private var secondTapDeadline: TimeInterval?
    /// Arms the hold shortcut as a stop only once the locking press is let go.
    private var holdStopArmed = false
    /// Fn+arrow and friends are not a tap on Fn.
    private var tapSpoiled = false

    /// `time` is when the key event happened, not when it got handled: a busy
    /// main thread must not turn a long hold into a tap.
    func handle(
        event: ShortcutEvent,
        isTranscribing: Bool,
        doubleTapEnabled: Bool = false,
        time: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> DictationShortcutAction? {
        // Paste Again is handled before this controller runs; if it ever
        // reaches here, treat as a no-op so dictation state is unaffected.
        if event == .copyAgainTriggered { return nil }

        if activeMode == nil {
            guard !isTranscribing else { return nil }
            switch event {
            case .toggleActivated:
                reset()
                activeMode = .toggle
                return .start(.toggle)
            case .holdActivated:
                reset()
                activeMode = .hold
                holdStartedAt = time
                return .start(.hold)
            case .holdDeactivated, .toggleDeactivated:
                return nil
            case .copyAgainTriggered:
                return nil
            }
        }

        guard let mode = activeMode else { return nil }

        switch mode {
        case .hold:
            switch event {
            case .toggleActivated:
                reset()
                activeMode = .toggle
                return .switchedToToggle
            case .holdDeactivated:
                if doubleTapEnabled, !tapSpoiled, secondTapDeadline == nil,
                   let holdStartedAt, time - holdStartedAt <= Self.maxTapDuration {
                    secondTapDeadline = time + Self.secondTapWindow
                    return .awaitSecondTap(Self.secondTapWindow)
                }
                reset()
                return .stop
            case .holdActivated:
                guard secondTapDeadline != nil else { return nil }
                reset()
                activeMode = .toggle
                holdShortcutStops = true
                // The toggle shortcut was never down, so its first press stops.
                toggleStopArmed = true
                return .switchedToToggle
            case .toggleDeactivated:
                return nil
            case .copyAgainTriggered:
                return nil
            }

        case .toggle:
            switch event {
            case .toggleDeactivated:
                toggleStopArmed = true
                return nil
            case .toggleActivated:
                guard toggleStopArmed else { return nil }
                reset()
                return .stop
            case .holdDeactivated:
                holdStopArmed = holdShortcutStops
                return nil
            case .holdActivated:
                guard holdStopArmed else { return nil }
                reset()
                return .stop
            case .copyAgainTriggered:
                return nil
            }
        }
    }

    /// Ends a lone tap once its window has passed. Safe to call from a stale timer.
    func expireSecondTap(at time: TimeInterval) -> DictationShortcutAction? {
        guard let secondTapDeadline, time >= secondTapDeadline else { return nil }
        reset()
        return .discard
    }

    /// A key that belongs to no shortcut: the press was part of a key combo, or
    /// the user went on to type, so no double tap is under way.
    func otherKeyPressed() -> DictationShortcutAction? {
        guard activeMode == .hold else { return nil }
        if secondTapDeadline != nil {
            reset()
            return .discard
        }
        tapSpoiled = true
        return nil
    }

    /// Starts a session without a key press (menu, button). No shortcut is held, so
    /// the very next toggle press stops it.
    func beginManual(mode: RecordingTriggerMode) {
        reset()
        activeMode = mode
        toggleStopArmed = true
    }

    func forceToggleMode() {
        reset()
        activeMode = .toggle
    }

    func reset() {
        activeMode = nil
        toggleStopArmed = false
        holdShortcutStops = false
        holdStartedAt = nil
        secondTapDeadline = nil
        holdStopArmed = false
        tapSpoiled = false
    }
}
