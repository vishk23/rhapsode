import AppKit
import Combine
import Foundation
import os.log

private let meetingLog = OSLog(subsystem: "com.vishk23.rhapsode", category: "Meetings")

/// The parts of the Mac a meeting needs. Replaced by fakes in end-to-end checks.
struct MeetingCaptureParts {
    var makeRecorder: () -> MeetingCapturing
    var makeDetector: () -> MeetingDetecting
    /// Whether the other side of a call can be heard; `nil` if unknown. May ask the user.
    var checkSystemAudio: () async -> Bool?
    /// Reopens the app if it dies while the file at this path exists. Works until released.
    var makeRelauncher: (URL) -> AnyObject? = { _ in nil }

    static let mac = MeetingCaptureParts(
        makeRecorder: { MeetingRecorder() }, makeDetector: { CallDetector() },
        checkSystemAudio: { await SystemAudioPermission.request() },
        makeRelauncher: { CrashRelauncher(marker: $0) })
}

/// Everything the UI needs for meetings. The UI only reads the published state and
/// calls these methods; it never touches capture, transcription or storage directly.
@MainActor
final class MeetingController: ObservableObject {
    static let shared = MeetingController()

    enum RecordingState: Equatable { case idle, starting, recording, paused, stopping }

    @Published private(set) var recordingState: RecordingState = .idle
    @Published private(set) var activeMeetingID: UUID?
    /// Recorded time so far, not counting pauses.
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var systemLevel: Float = 0
    /// Rough transcript while recording, oldest first. Replaced by the final one afterwards.
    /// This is also what the live assistant reads.
    @Published private(set) var liveSegments: [TranscriptSegment] = []
    /// Problems worth showing during a recording ("Can't hear the call").
    @Published private(set) var warning: String?
    /// Name of an app that seems to be in a call that isn't being recorded.
    @Published private(set) var detectedCallApp: String?
    /// Newest first.
    @Published private(set) var meetings: [Meeting] = []

    /// Long enough to rejoin a dropped call.
    private static let autoStopDelay: TimeInterval = 60
    /// Typing saves this long after the first unsaved keystroke.
    private static let typingSaveDelay: TimeInterval = 0.8
    /// After a crash the app is back within seconds. Later than this the meeting has moved on,
    /// and the microphone shouldn't come on by itself.
    private static let resumeLimit: TimeInterval = 120
    /// Something that keeps crashing the app shouldn't do so forever.
    private static let maxResumes = 5
    private static let heardSystemAudioKey = "meeting_system_audio_heard"

    private let store: MeetingStore
    private let parts: MeetingCaptureParts
    private let notesProvider: () -> NotesProvider

    private var activated = false
    private var detector: MeetingDetecting?
    /// The call going on now, whether or not it is offered or recorded.
    private var currentCall: String?
    private var startedFromCall = false
    private var autoStop: Task<Void, Never>?

    private var recorder: MeetingCapturing?
    private var live: LiveTranscriber?
    private var sounds: TrackSounds?
    private var trackFailures: [MeetingTrack: String] = [:]
    private var systemAudioDoubtful = false
    private var clock: Timer?
    private var recordedBeforePause: TimeInterval = 0
    private var runningSince: TimeInterval?
    private var sleepBlocker: NSObjectProtocol?
    private var relauncher: AnyObject?
    private var marker: MeetingStore.RecordingMarker?
    /// Shown for the first minute after a crash.
    private var resumedNotice: (text: String, until: TimeInterval)?

    /// Meetings are processed one after the other: each job waits for `lastJob`.
    private var lastJob: Task<Void, Never>?
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var processing: UUID?
    /// Meetings whose explicitly requested new notes failed, so a retry may replace edits.
    private var regenerationFailed: Set<UUID> = []
    private var searchable: [UUID: String] = [:]

    let baseDirectory: URL

    init(
        baseDirectory: URL = AppState.appSupportBaseDirectory(), parts: MeetingCaptureParts = .mac,
        notesProvider: @escaping () -> NotesProvider = NotesProvider.current
    ) {
        self.baseDirectory = baseDirectory
        store = MeetingStore(baseDirectory: baseDirectory)
        self.parts = parts
        self.notesProvider = notesProvider
    }

    // MARK: - Launch

    /// Called once at launch: loads saved meetings, recovers interrupted ones, starts call detection.
    func activate() {
        guard !activated else { return }
        activated = true
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveBeforeQuitting() }
        }

        let store = store
        Task {
            let saved = await Task.detached(priority: .userInitiated) { store.loadAll() }.value
            // A recording may already have started while these were read.
            let known = Set(meetings.map(\.id))
            meetings = (meetings + saved.filter { !known.contains($0.id) }).sorted { $0.createdAt > $1.createdAt }
            let interrupted = store.recordingMarker()
            if recordingState == .idle { store.clearRecordingMarker() }
            for meeting in saved where !known.contains(meeting.id) {
                if meeting.id == interrupted?.id, let interrupted {
                    if await resumeInterrupted(meeting, interrupted) { continue }
                    if recordingState == .idle, warning == nil {
                        warning = "Rhapsode closed unexpectedly while recording \"\(meeting.title)\", and has stopped recording it. What it had is saved."
                    }
                }
                recover(meeting)
            }
        }

        let detector = parts.makeDetector()
        detector.onCallChange = { [weak self] app in
            MainActor.assumeIsolated { self?.callChanged(to: app) }
        }
        detector.start()
        self.detector = detector
    }

    private func recover(_ meeting: Meeting) {
        let id = meeting.id
        switch meeting.status {
        case .failed:
            break
        case .ready:
            // Quit between finishing the notes and compressing the audio.
            if store.audioFiles(of: id).contains(where: { $0.hasSuffix(".caf") }) { enqueue(id, .compress) }
        case .recording, .processing:
            adoptAudioFiles(id)
            guard store.unfinishedAttempts(id) < 2 else {
                store.endAttempt(id)
                return fail(id, "Rhapsode quit unexpectedly while working on this meeting. The audio is saved. Try again.")
            }
            guard let current = self.meeting(id), current.micAudioFile != nil || current.systemAudioFile != nil else {
                return fail(id, "This recording was interrupted before any audio was saved.")
            }
            update(id) { $0.status = .processing("Waiting to be processed") }
            enqueue(id, current.segments.isEmpty ? .everything : .notes(explicit: false))
        }
    }

    /// Goes on recording into the same files after a crash. False if that can't or shouldn't be done.
    private func resumeInterrupted(_ meeting: Meeting, _ previous: MeetingStore.RecordingMarker) async -> Bool {
        guard recordingState == .idle, meeting.status == .recording, previous.resumes < Self.maxResumes,
              let lastAudio = store.lastAudio(of: meeting.id) else { return false }
        let gap = max(0, Date().timeIntervalSince(lastAudio))
        guard gap < Self.resumeLimit else { return false }
        let folder = store.folder(for: meeting.id)
        let recorded = store.audioFiles(of: meeting.id)
            .compactMap { MeetingAudioArchiver.duration(of: folder.appendingPathComponent($0)) }.max() ?? 0

        prepareToRecord()
        let recorder = parts.makeRecorder()
        connect(recorder)
        do {
            try await recorder.start(
                directory: folder, microphoneUID: Self.microphoneUID, continuingAt: recorded + gap)
        } catch {
            os_log(.error, log: meetingLog, "resume failed: %{public}@", error.localizedDescription)
            disconnect(recorder)
            recordingState = .idle
            warning = "Rhapsode closed unexpectedly during a meeting and couldn't go on recording. What it had is saved. \(error.localizedDescription)"
            return false
        }
        os_log(.default, log: meetingLog, "resumed after %.1f s", gap)
        startedFromCall = previous.endsWithCall
        recordedBeforePause = recorded + gap
        resumedNotice = (
            "Rhapsode closed unexpectedly and is recording this meeting again. \(gap < 1.5 ? "About a second is" : "About \(Int(gap.rounded())) seconds are") missing.",
            ProcessInfo.processInfo.systemUptime + 60)
        recordingStarted(recorder, id: meeting.id, resumes: previous.resumes + 1)
        return true
    }

    /// Takes file names and length from what is really on disk. The length includes
    /// pauses, because that is what playback and transcript times are measured in.
    private func adoptAudioFiles(_ id: UUID) {
        let folder = store.folder(for: id)
        let mic = MeetingStore.audioFile(.mic, in: folder)
        let system = MeetingStore.audioFile(.system, in: folder)
        let length = [mic, system].compactMap { $0 }
            .compactMap { MeetingAudioArchiver.duration(of: folder.appendingPathComponent($0)) }.max()
        update(id) {
            $0.micAudioFile = mic
            $0.systemAudioFile = system
            if let length { $0.duration = length }
        }
    }

    private func saveBeforeQuitting() {
        // A recording still running stays `.recording`; the next launch finishes it from
        // its audio files. A normal quit during processing is not a crash.
        if let processing { store.endAttempt(processing) }
        endCrashWatch()
        store.flush()
    }

    // MARK: - Recording

    func startRecording(sourceApp: String? = nil) async {
        guard recordingState == .idle else { return }
        prepareToRecord()
        startedFromCall = sourceApp != nil && sourceApp == currentCall

        let now = Date()
        let app = sourceApp ?? currentCall
        let meeting = Meeting(
            title: MeetingText.defaultTitle(sourceApp: app, createdAt: now), createdAt: now, sourceApp: app)
        let recorder = parts.makeRecorder()
        do {
            // On disk before any audio, so a crash one second in still leaves a meeting.
            let folder = try store.create(meeting)
            connect(recorder)
            checkSystemAudioOnce()
            try await recorder.start(directory: folder, microphoneUID: Self.microphoneUID, continuingAt: nil)
        } catch {
            os_log(.error, log: meetingLog, "start failed: %{public}@", error.localizedDescription)
            disconnect(recorder)
            try? store.moveToTrash(meeting.id)
            recordingState = .idle
            warning = "Recording couldn't start. \(error.localizedDescription)"
            return
        }

        meetings.insert(meeting, at: 0)
        recordingStarted(recorder, id: meeting.id, resumes: 0)
    }

    private func prepareToRecord() {
        recordingState = .starting
        warning = nil
        resumedNotice = nil
        trackFailures = [:]
        systemAudioDoubtful = false
        liveSegments = []
        elapsed = 0
        recordedBeforePause = 0
        detectedCallApp = nil
    }

    private func recordingStarted(_ recorder: MeetingCapturing, id: UUID, resumes: Int) {
        self.recorder = recorder
        activeMeetingID = id
        recordingState = .recording
        runningSince = ProcessInfo.processInfo.systemUptime
        marker = .init(id: id, resumes: resumes, endsWithCall: startedFromCall)
        beginCrashWatch()
        sleepBlocker = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled, .suddenTerminationDisabled, .automaticTerminationDisabled],
            reason: "Recording a meeting")
        let clock = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Keeps counting while a menu is open.
        RunLoop.main.add(clock, forMode: .common)
        self.clock = clock
        refreshWarning()
        // The call may have ended while the recorder was starting.
        if startedFromCall, currentCall == nil { scheduleAutoStop() }
    }

    private func beginCrashWatch() {
        guard let marker else { return }
        store.markRecording(marker)
        relauncher = parts.makeRelauncher(store.markerFile)
    }

    /// The marker goes first: without it the relauncher does nothing.
    private func endCrashWatch() {
        guard marker != nil else { return }
        store.clearRecordingMarker()
        relauncher = nil
    }

    private func connect(_ recorder: MeetingCapturing) {
        let sounds = TrackSounds()
        self.sounds = sounds
        if LocalParakeetTranscriber.isAvailable {
            live = LiveTranscriber(vocabulary: Self.vocabulary) { [weak self] segments in
                Task { @MainActor in
                    guard let self, self.recorder != nil else { return }
                    self.liveSegments = segments
                }
            }
        }
        let live = live
        recorder.onSamples = { track, samples, time in
            sounds.heard(track, level: Loudness.rms(samples))
            live?.append(samples, track: track, at: time)
        }
        recorder.onLevel = { [weak self] track, level in
            MainActor.assumeIsolated { self?.levelChanged(track, level) }
        }
        recorder.onTrackFailure = { [weak self] track, message in
            Task { @MainActor in
                self?.trackFailures[track] = message
                self?.refreshWarning()
            }
        }
    }

    private func levelChanged(_ track: MeetingTrack, _ level: Float) {
        guard recordingState == .recording else { return }
        switch track {
        case .mic: micLevel = level
        case .system: systemLevel = level
        }
        // The recorder keeps retrying a failed track; sound means it is back.
        if level > 0, trackFailures.removeValue(forKey: track) != nil { refreshWarning() }
    }

    /// Asks for permission with the first recording and keeps checking until a call has
    /// been heard once. After that the answer is known.
    private func checkSystemAudioOnce() {
        guard !UserDefaults.standard.bool(forKey: Self.heardSystemAudioKey) else { return }
        Task { [weak self, parts] in
            let isHeard = await parts.checkSystemAudio()
            self?.systemAudioDoubtful = isHeard == false
            self?.refreshWarning()
        }
    }

    private func disconnect(_ recorder: MeetingCapturing) {
        recorder.onSamples = nil
        recorder.onLevel = nil
        recorder.onTrackFailure = nil
        live?.stop()
        live = nil
        sounds = nil
        micLevel = 0
        systemLevel = 0
    }

    func pause() {
        guard recordingState == .recording else { return }
        recorder?.pause()
        // Nothing to go on recording, and the microphone must not come on during a pause.
        endCrashWatch()
        tick()
        recordedBeforePause = elapsed
        runningSince = nil
        recordingState = .paused
        micLevel = 0
        systemLevel = 0
    }

    func resume() {
        guard recordingState == .paused else { return }
        recorder?.resume()
        beginCrashWatch()
        runningSince = ProcessInfo.processInfo.systemUptime
        sounds?.excuseSilence()
        recordingState = .recording
        refreshWarning()
    }

    /// Returns, and becomes `.idle`, once the audio and `meeting.json` are safely on disk.
    /// Transcript and notes follow in the background.
    func stopRecording() async {
        guard recordingState == .recording || recordingState == .paused,
              let recorder, let id = activeMeetingID else { return }
        tick()
        recordingState = .stopping
        endCrashWatch()
        marker = nil
        autoStop?.cancel()
        autoStop = nil
        clock?.invalidate()
        clock = nil
        runningSince = nil

        // The audio is already on disk. A capture device that hangs while closing must not
        // keep the meeting from being finished, nor the app from quitting (it waits 10 s).
        if await !Self.finishes(within: 6, { await recorder.stop() }) {
            os_log(.error, log: meetingLog, "recorder did not stop in time")
        }
        self.recorder = nil
        disconnect(recorder)

        update(id) {
            $0.duration = elapsed
            $0.status = .processing("Waiting to be processed")
        }
        adoptAudioFiles(id)
        let store = store
        await Task.detached(priority: .userInitiated) { _ = store.flush() }.value

        activeMeetingID = nil
        startedFromCall = false
        warning = nil
        recordingState = .idle
        if let sleepBlocker { ProcessInfo.processInfo.endActivity(sleepBlocker) }
        sleepBlocker = nil
        enqueue(id, .everything)
    }

    /// Unlike a task group, returns at the deadline even if `work` never does.
    private static func finishes(within seconds: TimeInterval, _ work: @escaping () async -> Void) async -> Bool {
        let (results, continuation) = AsyncStream.makeStream(of: Bool.self)
        Task {
            await work()
            continuation.yield(true)
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            continuation.yield(false)
        }
        for await result in results { return result }
        return false
    }

    private func tick() {
        if let runningSince {
            elapsed = recordedBeforePause + ProcessInfo.processInfo.systemUptime - runningSince
        }
        refreshWarning()
    }

    private func refreshWarning() {
        guard recordingState == .recording || recordingState == .paused, let sounds else { return }
        if sounds.hasHeard(.system), !UserDefaults.standard.bool(forKey: Self.heardSystemAudioKey) {
            UserDefaults.standard.set(true, forKey: Self.heardSystemAudioKey)
        }
        if systemAudioDoubtful, sounds.hasHeard(.system) { systemAudioDoubtful = false }

        var problems = [MeetingTrack.mic, .system].compactMap { trackFailures[$0] }
        if let resumedNotice, ProcessInfo.processInfo.systemUptime < resumedNotice.until {
            problems.insert(resumedNotice.text, at: 0)
        }
        if recordingState == .recording, trackFailures[.mic] == nil, sounds.isSilent(.mic) {
            problems.append("Your microphone hasn't picked up anything for a minute. Check that it isn't muted.")
        }
        if trackFailures[.system] == nil {
            if systemAudioDoubtful {
                problems.append("Rhapsode may not be able to hear other people on calls. If their words don't show up, turn on Rhapsode in System Settings > Privacy & Security > Screen & System Audio Recording.")
            } else if recordingState == .recording, currentCall != nil, sounds.isSilent(.system) {
                // Without a call, a silent Mac is normal: people meeting in a room.
                problems.append("Nothing has been heard from the call for a minute.")
            }
        }
        let text = problems.isEmpty ? nil : problems.joined(separator: " ")
        if warning != text { warning = text }
    }

    // MARK: - Calls

    private func callChanged(to app: String?) {
        currentCall = app
        if app != nil {
            autoStop?.cancel()
            autoStop = nil
            // The Mac had no reason to make a sound before the call.
            sounds?.excuseSilence()
        } else if startedFromCall {
            scheduleAutoStop()
        }
        detectedCallApp = recordingState == .idle ? app : nil
    }

    func dismissDetectedCall() { detectedCallApp = nil }

    private func scheduleAutoStop() {
        guard recordingState == .recording || recordingState == .paused else { return }
        autoStop?.cancel()
        autoStop = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.autoStopDelay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.currentCall == nil else { return }
            // Cleared first: stopping cancels `autoStop`, which is this task.
            self.autoStop = nil
            await self.stopRecording()
        }
    }

    // MARK: - Editing

    func updateUserNotes(_ text: String, for id: UUID) {
        update(id, saveAfter: Self.typingSaveDelay) { $0.userNotes = text }
    }

    /// Edits by the user; marks the notes as edited so they aren't silently replaced.
    func updateNotes(_ markdown: String, for id: UUID) {
        // Text views also report the text they were just given.
        guard meeting(id)?.notes != markdown else { return }
        update(id, saveAfter: Self.typingSaveDelay) {
            $0.notes = markdown
            $0.notesEditedByUser = true
        }
    }

    func setGoals(_ goals: [MeetingGoal], for id: UUID) {
        update(id, saveAfter: Self.typingSaveDelay) { $0.goals = goals.isEmpty ? nil : goals }
    }

    func setBrief(_ brief: MeetingBrief, for id: UUID) { update(id) { $0.brief = brief } }

    func rename(_ id: UUID, to title: String) {
        update(id, saveAfter: Self.typingSaveDelay) { $0.title = title }
    }

    func setSpeakerName(_ name: String, for key: String, in id: UUID) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        update(id, saveAfter: Self.typingSaveDelay) { $0.speakerNames[key] = name.isEmpty ? nil : name }
    }

    func delete(_ id: UUID) {
        guard id != activeMeetingID, let index = meetings.firstIndex(where: { $0.id == id }) else { return }
        jobs[id]?.cancel()
        let meeting = meetings.remove(at: index)
        searchable[id] = nil
        let store = store
        Task {
            do {
                try await Task.detached { try store.moveToTrash(id) }.value
            } catch {
                os_log(.error, log: meetingLog, "trash failed: %{public}@", error.localizedDescription)
                meetings = (meetings + [meeting]).sorted { $0.createdAt > $1.createdAt }
                warning = "\"\(meeting.title)\" couldn't be moved to the Trash. \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Reading

    /// Matches title, notes and transcript.
    func search(_ query: String) -> [Meeting] {
        guard query.contains(where: { !$0.isWhitespace }) else { return meetings }
        return meetings.filter { meeting in
            let text = searchable[meeting.id] ?? MeetingText.searchable(meeting)
            searchable[meeting.id] = text
            return MeetingText.matches(text, query: query)
        }
    }

    func audioURL(for id: UUID, track: MeetingTrack) -> URL? {
        guard let meeting = meeting(id),
              let name = track == .mic ? meeting.micAudioFile : meeting.systemAudioFile else { return nil }
        let url = store.folder(for: id).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Notes plus transcript, for copy and export.
    func markdownExport(for id: UUID) -> String { meeting(id).map(MeetingText.markdown) ?? "" }

    private func meeting(_ id: UUID) -> Meeting? { meetings.first { $0.id == id } }

    private func update(_ id: UUID, saveAfter delay: TimeInterval = 0, _ change: (inout Meeting) -> Void) {
        guard let index = meetings.firstIndex(where: { $0.id == id }) else { return }
        var meeting = meetings[index]
        change(&meeting)
        guard meeting != meetings[index] else { return }
        meetings[index] = meeting
        searchable[id] = nil
        store.save(meeting, after: delay)
    }

    // MARK: - Processing

    private enum Job {
        case everything
        case notes(explicit: Bool)
        case compress
    }

    /// Writes the notes again with a template, e.g. after renaming speakers.
    func regenerateNotes(for id: UUID, templateID: String) async {
        guard let meeting = meeting(id) else { return }
        update(id) { $0.templateID = templateID }
        // While recording, the choice is simply used when the notes are first written.
        guard id != activeMeetingID else { return }
        // With the transcript still being made, the notes that follow it use the new template.
        if meeting.segments.isEmpty, case .processing = meeting.status { return }
        update(id) { $0.status = .processing("Writing notes") }
        if meeting.segments.isEmpty { adoptAudioFiles(id) }
        await enqueue(id, meeting.segments.isEmpty ? .everything : .notes(explicit: true)).value
    }

    /// Runs again from the saved audio. For `.failed` meetings.
    func reprocess(_ id: UUID) async {
        guard id != activeMeetingID, let meeting = meeting(id) else { return }
        if case .processing = meeting.status { return }
        // With a transcript in place only the notes went wrong. Making it again would cost
        // minutes and could shuffle speakers the user has already named.
        var notesOnly = false
        if case .failed = meeting.status { notesOnly = !meeting.segments.isEmpty }
        if !notesOnly { adoptAudioFiles(id) }
        update(id) { $0.status = .processing(notesOnly ? "Writing notes" : "Waiting to be processed") }
        await enqueue(id, notesOnly ? .notes(explicit: regenerationFailed.contains(id)) : .everything).value
    }

    @discardableResult
    private func enqueue(_ id: UUID, _ job: Job) -> Task<Void, Never> {
        let previous = lastJob
        let task = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await self?.run(job, for: id)
        }
        lastJob = task
        jobs[id] = task
        return task
    }

    private func run(_ job: Job, for id: UUID) async {
        guard meeting(id) != nil else { return }
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Processing a meeting")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        if case .compress = job { return await compressAudio(id) }

        _ = store.beginAttempt(id)
        processing = id
        defer {
            processing = nil
            store.endAttempt(id)
        }
        do {
            var mayReplaceEdits = false
            switch job {
            case .everything: try await transcribe(id)
            case .notes(let explicit): mayReplaceEdits = explicit
            case .compress: break
            }
            try await writeNotes(id, mayReplaceEdits: mayReplaceEdits)
        } catch is CancellationError {
            return
        } catch {
            os_log(.error, log: meetingLog, "processing failed: %{public}@", error.localizedDescription)
            return fail(id, error.localizedDescription)
        }
        await compressAudio(id)
    }

    private func fail(_ id: UUID, _ message: String) {
        update(id) { $0.status = .failed(message) }
    }

    private struct EmptyMeeting: LocalizedError {
        var errorDescription: String? { "No speech was found in this recording. The audio is saved." }
    }

    private func transcribe(_ id: UUID) async throws {
        guard let meeting = meeting(id) else { return }
        let transcriber = FinalTranscriber(
            folder: store.folder(for: id), micFile: meeting.micAudioFile, systemFile: meeting.systemAudioFile,
            vocabulary: Self.vocabulary, onStatus: statusReporter(for: id))
        let work = Task.detached(priority: .utility) { try await transcriber.run() }
        let segments = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        guard !segments.isEmpty else { throw EmptyMeeting() }
        update(id) {
            $0.segments = segments
            $0.status = .processing("Writing notes")
        }
    }

    private func writeNotes(_ id: UUID, mayReplaceEdits: Bool) async throws {
        guard let meeting = meeting(id) else { return }
        guard mayReplaceEdits || !meeting.notesEditedByUser else {
            return update(id) { $0.status = .ready }
        }
        let writer = NotesWriter(provider: notesProvider(), onStatus: statusReporter(for: id))
        let input = NotesInput(meeting: meeting, vocabulary: Self.vocabulary)
        let written: WrittenNotes
        do {
            written = try await writer.write(input, templateID: meeting.templateID)
        } catch {
            if mayReplaceEdits, !(error is CancellationError) { regenerationFailed.insert(id) }
            throw error
        }
        regenerationFailed.remove(id)
        update(id) {
            $0.status = .ready
            // Typed while the notes were being written: that text wins.
            guard $0.notes == meeting.notes else { return }
            $0.notes = written.markdown
            $0.notesEditedByUser = false
            let madeUp = MeetingText.defaultTitle(sourceApp: $0.sourceApp, createdAt: $0.createdAt)
            let hasOwnTitle = $0.title != madeUp && $0.title.contains { !$0.isWhitespace }
            if let title = written.title, !hasOwnTitle { $0.title = title }
        }
    }

    /// Progress goes to the UI only; there is no point in writing it to disk.
    private func statusReporter(for id: UUID) -> @Sendable (String) -> Void {
        { [weak self] text in
            Task { @MainActor in
                guard let self, let index = self.meetings.firstIndex(where: { $0.id == id }),
                      case .processing(let shown) = self.meetings[index].status, shown != text else { return }
                self.meetings[index].status = .processing(text)
            }
        }
    }

    /// The originals go only after the compressed files have been checked and the meeting
    /// on disk points to them.
    private func compressAudio(_ id: UUID) async {
        guard let meeting = meeting(id), meeting.status == .ready else { return }
        let folder = store.folder(for: id)
        // A track that never got any audio has nothing to compress.
        let originals = store.audioFiles(of: id).filter {
            $0.hasSuffix(".caf") && MeetingAudioArchiver.duration(of: folder.appendingPathComponent($0)) != nil
        }
        guard !originals.isEmpty else { return }
        do {
            let compressed = try await Task.detached(priority: .utility) {
                try originals.map { try MeetingAudioArchiver.compress($0, in: folder) }
            }.value
            guard self.meeting(id) != nil else { return }
            update(id) {
                for name in compressed {
                    if name.hasPrefix(MeetingTrack.mic.rawValue) {
                        $0.micAudioFile = name
                    } else {
                        $0.systemAudioFile = name
                    }
                }
            }
            let store = store
            await Task.detached(priority: .utility) {
                guard store.flush() else { return }
                for name in originals {
                    try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
                }
            }.value
        } catch {
            // The PCM files stay in use; only disk space is lost.
            os_log(.error, log: meetingLog, "compression failed: %{public}@", "\(error)")
        }
    }

    // MARK: - Settings

    /// Read from where `AppState` saves them, so meetings need no wiring to it.
    static var vocabulary: [String] {
        AppState.vocabularyTerms(from: UserDefaults.standard.string(forKey: "custom_vocabulary") ?? "")
    }

    private static var microphoneUID: String? {
        let id = UserDefaults.standard.string(forKey: "selected_microphone_id") ?? "default"
        return id == "default" || id.isEmpty ? nil : id
    }
}

/// When each track last carried sound. Written from the audio threads.
private final class TrackSounds: @unchecked Sendable {
    private let lock = NSLock()
    private var watches: [MeetingTrack: SilenceWatch]

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init() {
        let watch = SilenceWatch(startingAt: ProcessInfo.processInfo.systemUptime)
        watches = [.mic: watch, .system: watch]
    }

    /// After a pause, or when a call has only just begun.
    func excuseSilence() {
        lock.withLock {
            watches[.mic]?.excuse(at: now)
            watches[.system]?.excuse(at: now)
        }
    }

    func heard(_ track: MeetingTrack, level: Float) {
        lock.withLock { watches[track]?.heard(level: level, at: now) }
    }

    func hasHeard(_ track: MeetingTrack) -> Bool {
        lock.withLock { watches[track]?.hasHeardAnything ?? false }
    }

    func isSilent(_ track: MeetingTrack) -> Bool {
        lock.withLock { watches[track]?.isSilent(at: now) ?? false }
    }
}

struct MeetingTemplate: Identifiable, Equatable {
    let id: String
    let name: String
    /// Added to the note-writing prompt.
    let instructions: String

    /// First one is the default.
    static let all: [MeetingTemplate] = NoteTemplateText.all.map {
        MeetingTemplate(id: $0.id, name: $0.name, instructions: $0.instructions)
    }
}
