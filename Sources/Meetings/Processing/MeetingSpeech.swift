import AVFoundation
import Foundation
import LocalSpeech
import os.log

private let speechLog = OSLog(subsystem: "com.vishk23.rhapsode", category: "MeetingSpeech")

enum MeetingSpeechError: LocalizedError {
    case modelMissing
    case noAudio
    case unreadableAudio

    var errorDescription: String? {
        switch self {
        case .modelMissing: "The on-device speech model isn't installed, so this meeting can't be transcribed yet. The audio is saved."
        case .noAudio: "No audio was saved for this meeting."
        case .unreadableAudio: "The meeting's audio could not be read. The files have been kept."
        }
    }
}

/// On-device speech for meetings. Uses the models dictation already has in memory.
enum MeetingSpeech {
    /// Opens the same folder as `LocalParakeetTranscriber`, which shares its models and
    /// puts dictation first.
    static let engine = ParakeetEngine(modelDirectory: LocalParakeetTranscriber.modelDirectory)

    static func words(
        in chunk: SpeechChunk, priority: ParakeetEngine.BackgroundPriority
    ) async throws -> [MeetingWord] {
        let words = try await engine.transcribeWords(samples: chunk.samples, priority: priority).map {
            MeetingWord(text: $0.text, start: chunk.start + $0.start, end: chunk.start + $0.end)
        }
        // The recogniser's stock answer to near-silence is a lone "Yeah." or "Thank you."
        let text = words.map(\.text).joined(separator: " ")
        if HallucinationFilter.phrases.contains(HallucinationFilter.normalize(text)),
           Loudness.rms(chunk.samples) < HallucinationFilter.deadMicRMSFloor {
            return []
        }
        return words
    }

    static func clean(_ text: String, vocabulary: [String]) -> String {
        guard !FillerFilter.isOnlyFiller(text) else { return "" }
        return VocabularyCorrector.correct(FillerFilter.clean(text), vocabulary: vocabulary)
    }
}

/// Makes the rough transcript while recording. Called from the audio threads, so it only
/// queues work; if transcription falls behind it skips ahead, because the final
/// transcript is made from the files anyway.
final class LiveTranscriber: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.vishk23.rhapsode.live-transcriber", qos: .utility)
    private let vocabulary: [String]
    private let onUpdate: @Sendable ([TranscriptSegment]) -> Void

    /// All only touched on `queue`.
    private var chunkers: [MeetingTrack: SpeechChunker] = [:]
    private var levels: [MeetingTrack: Loudness] = [:]
    private var transcript = LiveTranscript()
    private var lastAppend: [MeetingTrack: DispatchTime] = [:]
    private var stopped = false
    private var idleCheck: DispatchSourceTimer?

    private let jobs: AsyncStream<(MeetingTrack, SpeechChunk)>.Continuation
    private var worker: Task<Void, Never>?

    init(vocabulary: [String], onUpdate: @escaping @Sendable ([TranscriptSegment]) -> Void) {
        self.vocabulary = vocabulary
        self.onUpdate = onUpdate
        let (stream, continuation) = AsyncStream.makeStream(
            of: (MeetingTrack, SpeechChunk).self, bufferingPolicy: .bufferingNewest(8))
        jobs = continuation
        worker = Task.detached(priority: .utility) { [weak self] in
            for await (track, chunk) in stream {
                do {
                    let words = try await MeetingSpeech.words(in: chunk, priority: .live)
                    self?.add(words, from: chunk, track: track)
                } catch is CancellationError {
                    return
                } catch {
                    os_log(.error, log: speechLog, "live piece failed: %{public}@", error.localizedDescription)
                }
            }
        }
        // A track that goes silent delivers nothing, so nothing would end its last piece.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.finishIdlePieces() }
        idleCheck = timer
        timer.resume()
    }

    private func finishIdlePieces() {
        for (track, last) in lastAppend where last + 1.5 < .now() {
            guard chunkers[track]?.isEmpty == false, let chunk = chunkers[track]?.finish() else { continue }
            jobs.yield((track, chunk))
        }
    }

    func append(_ samples: [Float], track: MeetingTrack, at time: TimeInterval) {
        queue.async { [self] in
            guard !stopped else { return }
            lastAppend[track] = .now()
            levels[track, default: Loudness()].append(samples, at: time)
            for chunk in chunkers[track, default: SpeechChunker(limits: .live)].append(samples, at: time) {
                jobs.yield((track, chunk))
            }
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            idleCheck?.cancel()
            jobs.finish()
            worker?.cancel()
        }
    }

    private func add(_ words: [MeetingWord], from chunk: SpeechChunk, track: MeetingTrack) {
        queue.async { [self] in
            guard !stopped else { return }
            transcript.add(
                words, track: track, start: chunk.start, end: chunk.end,
                micLevel: levels[.mic] ?? Loudness(), systemLevel: levels[.system] ?? Loudness(),
                clean: { MeetingSpeech.clean($0, vocabulary: self.vocabulary) })
            onUpdate(transcript.segments)
        }
    }
}

/// Makes the lasting transcript from the saved files.
struct FinalTranscriber: Sendable {
    let folder: URL
    let micFile: String?
    let systemFile: String?
    let vocabulary: [String]
    let onStatus: @Sendable (String) -> Void

    static var diarizerModels: URL {
        AppState.appSupportBaseDirectory().appendingPathComponent("SpeakerModels", isDirectory: true)
    }

    func run() async throws -> [TranscriptSegment] {
        guard micFile != nil || systemFile != nil else { throw MeetingSpeechError.noAudio }
        guard LocalParakeetTranscriber.isAvailable else { throw MeetingSpeechError.modelMissing }
        onStatus("Transcribing")

        // Speakers are worked out while the words are; neither needs the other.
        async let spans = speakers()
        let system = try await transcribe(systemFile)
        let mic = try await transcribe(micFile)
        if mic == nil, system == nil { throw MeetingSpeechError.unreadableAudio }

        let kept = EchoRemover.remove(
            from: mic?.words ?? [], system: system?.words ?? [],
            micLevel: mic?.loudness ?? Loudness(), systemLevel: system?.loudness ?? Loudness())
        let called = TranscriptAssembler.assignSpeakers(to: system?.words ?? [], from: await spans)
        try Task.checkCancellation()
        return TranscriptAssembler.turns(
            from: called + kept.map { SpokenPiece(speaker: TranscriptSegment.me, word: $0) },
            clean: { MeetingSpeech.clean($0, vocabulary: vocabulary) })
    }

    private struct Track {
        var words: [MeetingWord] = []
        var loudness = Loudness()
    }

    /// `nil` when the file cannot be opened: one bad track must not cost the other.
    private func transcribe(_ name: String?) async throws -> Track? {
        guard let name else { return nil }
        let reader: TrackReader
        do {
            reader = try TrackReader(url: folder.appendingPathComponent(name))
        } catch {
            os_log(.error, log: speechLog, "cannot open %{public}@: %{public}@", name, error.localizedDescription)
            return nil
        }
        var track = Track()
        var chunker = SpeechChunker(limits: .final)
        while let block = reader.next() {
            try Task.checkCancellation()
            track.loudness.append(block.samples, at: block.start)
            for chunk in chunker.append(block.samples, at: block.start) {
                track.words += try await MeetingSpeech.words(in: chunk, priority: .batch)
            }
        }
        if let chunk = chunker.finish() {
            track.words += try await MeetingSpeech.words(in: chunk, priority: .batch)
        }
        return track
    }

    /// Empty when speakers cannot be told apart; the transcript then says "them".
    private func speakers() async -> [SpeakerSpan] {
        guard let systemFile, SpeakerDiarizer.isSupported else { return [] }
        let status = onStatus
        do {
            let turns = try await SpeakerDiarizer(modelDirectory: Self.diarizerModels).turns(
                in: folder.appendingPathComponent(systemFile)
            ) { progress in
                switch progress {
                case .downloadingModels(let fraction):
                    status("Downloading speaker recognition, first time only (\(Int(fraction * 100))%)")
                case .analyzing(let fraction):
                    status("Transcribing and telling speakers apart (\(Int(fraction * 100))%)")
                }
            }
            return turns.map { SpeakerSpan(speaker: $0.speaker, start: $0.start, end: $0.end) }
        } catch {
            os_log(.error, log: speechLog, "speakers not told apart: %{public}@", error.localizedDescription)
            return []
        }
    }
}

/// Reads a track a few seconds at a time, so a three-hour file never sits in memory.
private final class TrackReader {
    private let file: AVAudioFile
    private let buffer: AVAudioPCMBuffer

    init(url: URL) throws {
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.length > 0, file.processingFormat.sampleRate == SpeechChunker.sampleRate,
              file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 80_000)
        else { throw MeetingSpeechError.unreadableAudio }
        self.buffer = buffer
    }

    /// `nil` at the end. A damaged tail ends the track there and keeps what came before.
    func next() -> (samples: [Float], start: TimeInterval)? {
        let start = Double(file.framePosition) / SpeechChunker.sampleRate
        guard file.framePosition < file.length, (try? file.read(into: buffer)) != nil,
              buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { return nil }
        return (Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))), start)
    }
}
