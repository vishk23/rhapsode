import XCTest
@testable import ShortcutCore

final class DoubleTapTests: XCTestCase {
    private typealias Controller = DictationShortcutSessionController
    private var controller = Controller()

    override func setUp() {
        controller = Controller()
    }

    private func send(
        _ event: ShortcutEvent,
        at time: TimeInterval,
        transcribing: Bool = false,
        enabled: Bool = true
    ) -> DictationShortcutAction? {
        controller.handle(event: event, isTranscribing: transcribing, doubleTapEnabled: enabled, time: time)
    }

    private var awaiting: DictationShortcutAction { .awaitSecondTap(Controller.secondTapWindow) }

    private func lockByDoubleTap() {
        _ = send(.holdActivated, at: 0)
        _ = send(.holdDeactivated, at: 0.1)
        _ = send(.holdActivated, at: 0.3)
        _ = send(.holdDeactivated, at: 0.4)
    }

    func testNormalHoldStartsOnPressAndStopsOnRelease() {
        XCTAssertEqual(send(.holdActivated, at: 0), .start(.hold))
        XCTAssertEqual(send(.holdDeactivated, at: 2), .stop)
        XCTAssertNil(controller.activeMode)
    }

    func testShortUtteranceJustOverTapLengthIsTranscribed() {
        _ = send(.holdActivated, at: 0)
        XCTAssertEqual(send(.holdDeactivated, at: Controller.maxTapDuration + 0.01), .stop)
    }

    func testDisabledTapStopsAsBefore() {
        _ = send(.holdActivated, at: 0, enabled: false)
        XCTAssertEqual(send(.holdDeactivated, at: 0.1, enabled: false), .stop)
    }

    func testLoneTapIsDiscardedOnlyAfterTheWindow() {
        _ = send(.holdActivated, at: 0)
        XCTAssertEqual(send(.holdDeactivated, at: 0.1), awaiting)
        XCTAssertNil(controller.expireSecondTap(at: 0.3))
        XCTAssertEqual(controller.expireSecondTap(at: 0.46), .discard)
        XCTAssertNil(controller.activeMode)
        XCTAssertNil(controller.expireSecondTap(at: 1))
    }

    func testDoubleTapLocksAndSurvivesRelease() {
        _ = send(.holdActivated, at: 0)
        _ = send(.holdDeactivated, at: 0.1)
        XCTAssertEqual(send(.holdActivated, at: 0.44), .switchedToToggle)
        XCTAssertTrue(controller.holdShortcutStops)
        XCTAssertNil(send(.holdDeactivated, at: 0.55))
        XCTAssertNil(controller.expireSecondTap(at: 1))
        XCTAssertEqual(controller.activeMode, .toggle)
    }

    func testPressAfterLockStops() {
        lockByDoubleTap()
        XCTAssertEqual(send(.holdActivated, at: 30), .stop)
        XCTAssertNil(send(.holdDeactivated, at: 30.1))
        XCTAssertNil(controller.activeMode)
    }

    func testLongSecondPressStillLocks() {
        _ = send(.holdActivated, at: 0)
        _ = send(.holdDeactivated, at: 0.1)
        _ = send(.holdActivated, at: 0.2)
        XCTAssertNil(send(.holdDeactivated, at: 3))
        XCTAssertEqual(controller.activeMode, .toggle)
    }

    func testToggleShortcutAlsoStopsALockedRecording() {
        lockByDoubleTap()
        XCTAssertEqual(send(.toggleActivated, at: 5), .stop)
    }

    func testSlowDoubleTapIsTwoLoneTaps() {
        _ = send(.holdActivated, at: 0)
        _ = send(.holdDeactivated, at: 0.1)
        XCTAssertEqual(controller.expireSecondTap(at: 0.6), .discard)
        XCTAssertEqual(send(.holdActivated, at: 0.6), .start(.hold))
        XCTAssertEqual(send(.holdDeactivated, at: 0.7), awaiting)
    }

    func testStaleTimerDoesNotCutANewerWindowShort() {
        _ = send(.holdActivated, at: 0)
        _ = send(.holdDeactivated, at: 0.05)
        controller.reset() // Escape
        _ = send(.holdActivated, at: 0.2)
        _ = send(.holdDeactivated, at: 0.3)
        XCTAssertNil(controller.expireSecondTap(at: 0.41))
    }

    func testEscapeWhileAwaitingLeavesNothingBehind() {
        _ = send(.holdActivated, at: 0)
        _ = send(.holdDeactivated, at: 0.1)
        controller.reset()
        XCTAssertNil(controller.expireSecondTap(at: 1))
        XCTAssertEqual(send(.holdActivated, at: 0.2), .start(.hold))
    }

    func testEscapeWhileLockedThenPressStartsAfresh() {
        lockByDoubleTap()
        controller.reset()
        XCTAssertEqual(send(.holdActivated, at: 1), .start(.hold))
        XCTAssertEqual(send(.holdDeactivated, at: 2), .stop)
    }

    func testPressWhileTranscribingIsIgnored() {
        lockByDoubleTap()
        _ = send(.holdActivated, at: 5)
        XCTAssertNil(send(.holdDeactivated, at: 5.1, transcribing: true))
        XCTAssertNil(send(.holdActivated, at: 5.2, transcribing: true))
        XCTAssertNil(send(.holdDeactivated, at: 5.3, transcribing: true))
        XCTAssertNil(controller.activeMode)
    }

    func testKeyComboIsNotATap() {
        _ = send(.holdActivated, at: 0)
        XCTAssertNil(controller.otherKeyPressed())
        XCTAssertEqual(send(.holdDeactivated, at: 0.1), .stop)
    }

    func testTypingAfterATapDiscardsIt() {
        _ = send(.holdActivated, at: 0)
        _ = send(.holdDeactivated, at: 0.1)
        XCTAssertEqual(controller.otherKeyPressed(), .discard)
        XCTAssertNil(controller.activeMode)
    }

    func testTypingDuringALockedRecordingKeepsIt() {
        lockByDoubleTap()
        XCTAssertNil(controller.otherKeyPressed())
        XCTAssertEqual(controller.activeMode, .toggle)
    }

    func testToggleSessionIgnoresHoldShortcut() {
        XCTAssertEqual(send(.toggleActivated, at: 0), .start(.toggle))
        _ = send(.toggleDeactivated, at: 0.1)
        XCTAssertNil(send(.holdActivated, at: 1))
        XCTAssertNil(send(.holdDeactivated, at: 1.1))
        XCTAssertNil(send(.holdActivated, at: 1.2))
        XCTAssertEqual(send(.toggleActivated, at: 2), .stop)
    }

    func testToggleDuringAwaitLocksOnTheToggleShortcut() {
        _ = send(.holdActivated, at: 0)
        _ = send(.holdDeactivated, at: 0.1)
        XCTAssertEqual(send(.toggleActivated, at: 0.2), .switchedToToggle)
        XCTAssertNil(send(.holdActivated, at: 0.2))
        XCTAssertFalse(controller.holdShortcutStops)
        XCTAssertNil(send(.holdDeactivated, at: 0.3))
        XCTAssertNil(send(.toggleDeactivated, at: 0.3))
        XCTAssertEqual(send(.toggleActivated, at: 2), .stop)
    }

    /// Real key events, including autorepeat, through the matcher.
    func testDoubleTapWithKeyRepeatThroughMatcher() {
        let f5 = ShortcutPreset.f5.binding
        let configuration = ShortcutConfiguration(hold: f5, toggle: .disabled)
        var state = ShortcutInputState()
        var actions: [DictationShortcutAction] = []
        let inputs: [(TimeInterval, Bool, Bool)] = [ // time, down, repeat
            (0, true, false), (0.1, false, false), (0.2, true, false),
            (0.7, true, true), (0.75, true, true), (0.8, false, false),
            (5, true, false), (5.6, true, true), (5.7, false, false),
        ]
        for (time, isDown, isRepeat) in inputs {
            let result = ShortcutMatcher.reduce(
                state: state,
                event: .keyChanged(keyCode: f5.keyCode, isDown: isDown, isRepeat: isRepeat),
                configuration: configuration
            )
            state = result.state
            for event in result.emittedEvents {
                if let action = send(event, at: time) { actions.append(action) }
            }
        }
        XCTAssertEqual(actions, [.start(.hold), awaiting, .switchedToToggle, .stop])
    }

    func testStopHint() {
        XCTAssertEqual(RecordingStopHint.text(for: .defaultHold), "Fn to stop")
        XCTAssertEqual(RecordingStopHint.text(for: .defaultToggle), "⌘Fn to stop")
        XCTAssertEqual(RecordingStopHint.text(for: .disabled), "Locked")
    }
}
