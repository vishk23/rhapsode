import CoreAudio
import Foundation
import os

/// One side of the meeting: keeps its device open through whatever happens to it, and its file
/// in step with the meeting's clock. Each track has its own queue, so a device that hangs
/// can't hold up the other one. Everything here runs on that queue.
final class CaptureTrack {
    struct Events {
        var samples: ([Float], TimeInterval) -> Void
        var level: (Float) -> Void
        var failure: (String) -> Void
    }

    private static let log = Logger(subsystem: "com.vishk23.rhapsode", category: "MeetingCapture")
    /// How long a running device may deliver nothing. Bluetooth takes a few seconds to start.
    private static let stallLimit: TimeInterval = 4
    /// Tries before the user is told. Trying goes on after that.
    private static let failuresBeforeReport = 3
    /// How often a tap that has gone quiet is replaced, after a few quick tries.
    private static let quietRetry: TimeInterval = 30
    private static let syncInterval: TimeInterval = 10

    let track: MeetingTrack
    private let source: CaptureSource
    private let events: Events
    private let origin: TimeInterval
    private let url: URL
    private let continuing: Bool
    private let queue: DispatchQueue

    private var file: CaptureTrackFile?
    private var stream: CaptureStream?
    private var systemListeners: [CoreAudioListener] = []
    private var lastSync: TimeInterval = 0
    private var timer: DispatchSourceTimer?
    private var isPaused = false
    private var pendingCheck: DispatchWorkItem?

    private var lastAudio: TimeInterval = 0
    private var openedAt: TimeInterval = 0
    private var lastSecond: TimeInterval = 0
    private var failures = 0
    private var hasReportedFailure = false
    private var hasReportedDisk = false
    private var hasReportedSilence = false
    private var stallRestarts = 0
    private var level: Float = 0
    private var judge = CaptureSilenceJudge()

    /// `origin` is the meeting's zero on `CaptureClock`.
    init(track: MeetingTrack, source: CaptureSource, url: URL, origin: TimeInterval, continuing: Bool = false, events: Events) {
        self.track = track
        self.source = source
        self.url = url
        self.origin = origin
        self.continuing = continuing
        self.events = events
        queue = DispatchQueue(label: "com.vishk23.rhapsode.meeting.\(track.rawValue)", qos: .userInitiated)
    }

    // MARK: Control, from any thread

    /// Returns why the device could not be opened, if so. The track is running either way and
    /// keeps trying, e.g. until a microphone is plugged in. Throws if its file can't be made.
    func start() async throws -> Error? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try self.begin() }) }
        }
    }

    func pause() {
        queue.async {
            guard self.file != nil, !self.isPaused else { return }
            self.isPaused = true
            // Closing the device, rather than ignoring it, turns off the microphone indicator.
            self.closeStream()
            self.setLevel(0)
        }
    }

    func resume() {
        queue.async {
            guard self.isPaused else { return }
            self.isPaused = false
            self.failures = 0
            self.reopen("resumed")
        }
    }

    func wokeFromSleep() {
        queue.async {
            self.stallRestarts = 0
            self.scheduleCheck(after: 1)
        }
    }

    /// Finishes the file at the current time. Gives up waiting after 5 s if Core Audio hangs:
    /// the file is valid at every moment, so the meeting can go on to be transcribed.
    func stop() async {
        let end = CaptureClock.now - origin
        await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock(initialState: false)
            let finish = {
                let isFirst = done.withLock { finished in
                    defer { finished = true }
                    return !finished
                }
                if isFirst { continuation.resume() }
            }
            queue.async {
                self.end(at: end)
                finish()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: finish)
        }
    }

    /// Undoes a start in which nothing was recorded.
    func discard() async {
        await stop()
        guard !continuing else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Queue

    private func begin() throws -> Error? {
        file = try CaptureTrackFile(url: url, continuing: continuing)
        lastSecond = CaptureClock.now
        lastSync = lastSecond
        lastAudio = lastSecond
        listenToSystem()
        let error = openStream()
        // The recorder passes this one on.
        hasReportedFailure = error != nil
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
        return error
    }

    private func listenToSystem() {
        systemListeners = source.watchedSystemProperties.map {
            CoreAudioListener(.system, $0, queue: queue) { [weak self] in self?.scheduleCheck() }
        }
        // When macOS's audio service restarts, every device and listener made before that is
        // dead, though it may still look fine.
        systemListeners.append(CoreAudioListener(
            .system, kAudioHardwarePropertyServiceRestarted, queue: queue
        ) { [weak self] in self?.audioServiceRestarted() })
    }

    private func audioServiceRestarted() {
        guard file != nil else { return }
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.file != nil else { return }
            self.listenToSystem()
            self.stallRestarts = 0
            if !self.isPaused { self.reopen("audio service restarted") }
        }
    }

    private func end(at time: TimeInterval) {
        timer?.cancel()
        timer = nil
        pendingCheck?.cancel()
        systemListeners = []
        closeStream()
        file?.padSilence(to: time)
        file?.sync()
        file = nil
    }

    private func tick() {
        guard let file else { return }
        drain()
        let now = CaptureClock.now
        if now - lastAudio > 0.3 { setLevel(0) }

        guard now - lastSecond >= 1 else { return }
        let elapsed = now - lastSecond
        lastSecond = now
        // Anything captured by now has been drained, so a second's margin can't cut off audio
        // that is still on its way.
        if now - lastAudio > 2 { file.padSilence(to: now - origin - 1) }
        reportDiskErrorIfNeeded()
        if now - lastSync >= Self.syncInterval {
            lastSync = now
            file.sync()
        }
        guard !isPaused else { return }
        checkForStall(now)
        if track == .system, judge.shouldCheck(afterSilence: elapsed) { checkPermission() }
    }

    private func checkPermission() {
        SystemAudioPermission.check { [weak self] isGranted in
            self?.queue.async {
                guard let self, self.file != nil, !self.isPaused, !self.judge.isSettled, let isGranted else { return }
                if isGranted {
                    self.judge.settle()
                    // Granted part-way through: a tap made before that stays silent.
                    if self.hasReportedSilence { self.reopen("permission granted") }
                } else if !self.hasReportedSilence {
                    self.hasReportedSilence = true
                    self.events.failure(SystemAudioPermission.deniedMessage)
                }
            }
        }
    }

    private func drain() {
        guard let stream, let file else { return }
        let rate = stream.ring.actualRate(claimed: stream.sampleRate)
        for chunk in stream.ring.read(sampleRate: rate) {
            lastAudio = CaptureClock.now
            failures = 0
            stallRestarts = 0
            hasReportedFailure = false
            if track == .system { judge.heard(chunk.samples) }
            let time = CaptureClock.seconds(chunk.hostTime) - origin
            guard let placed = file.append(chunk.samples, sampleRate: rate, at: time) else { continue }
            setLevel(CaptureLevel.meter(placed.samples))
            events.samples(placed.samples, placed.time)
        }
    }

    private func checkForStall(_ now: TimeInterval) {
        guard stream != nil, now - max(lastAudio, openedAt) > Self.stallLimit else { return }
        if track == .system {
            // A tap with nothing to hear may simply go quiet, so this isn't reported. Nothing is
            // being recorded that a new one could interrupt, so trying never stops.
            guard stallRestarts < 3 || now - openedAt > Self.quietRetry else { return }
            stallRestarts += 1
            reopen("quiet")
        } else {
            noteFailure("The microphone stopped sending audio.")
            reopen("no audio")
        }
    }

    /// Device changes come in bursts, and Core Audio needs a moment to settle.
    private func scheduleCheck(after delay: TimeInterval = 0.5) {
        pendingCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.file != nil, !self.isPaused else { return }
            if let stream = self.stream, self.source.isCurrent(stream) { return }
            self.reopen("device changed")
        }
        pendingCheck = check
        queue.asyncAfter(deadline: .now() + delay, execute: check)
    }

    private func reopen(_ reason: String) {
        Self.log.info("\(self.track.rawValue, privacy: .public): reopening, \(reason, privacy: .public)")
        closeStream()
        if let error = openStream() { noteFailure(error.localizedDescription) }
    }

    private func openStream() -> Error? {
        openedAt = CaptureClock.now
        do {
            stream = try source.open(queue: queue) { [weak self] in self?.scheduleCheck() }
            return nil
        } catch {
            Self.log.error("\(self.track.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
            scheduleCheck(after: failures < Self.failuresBeforeReport ? 1 : 5)
            return error
        }
    }

    private func closeStream() {
        drain()
        stream?.close()
        drain()
        stream = nil
        file?.endStream()
    }

    private func noteFailure(_ message: String) {
        failures += 1
        guard failures >= Self.failuresBeforeReport, !hasReportedFailure else { return }
        hasReportedFailure = true
        events.failure(message)
    }

    private func reportDiskErrorIfNeeded() {
        guard let error = file?.writeError, !hasReportedDisk else { return }
        hasReportedDisk = true
        let isFull = (error as? POSIXError)?.code == .ENOSPC
        events.failure(isFull
            ? "The disk is full, so this meeting's audio isn't being saved. Free up space to continue."
            : "The meeting's audio can't be saved: \(error.localizedDescription)")
    }

    private func setLevel(_ value: Float) {
        guard value != level else { return }
        level = value
        events.level(value)
    }
}
