import Foundation
internal import FluidAudio

/// One spoken word. Times are seconds from the start of the audio it came from.
public struct SpokenWord: Sendable, Equatable {
    public let text: String
    public let start: TimeInterval
    public let end: TimeInterval
}

/// In-process Parakeet (ultra) speech-to-text that keeps its Core ML models
/// resident once loaded. Engines opened on the same folder share one set of
/// models and one queue, so dictation and meetings never load them twice.
public struct ParakeetEngine: Sendable {
    /// Meeting work, in the order it is served. Dictation goes before both.
    public enum BackgroundPriority: Sendable { case live, batch }

    private let core: EngineCore

    /// - Parameter modelDirectory: folder that directly holds the `.mlmodelc`
    ///   bundles and vocabulary. Nothing is ever downloaded into it.
    public init(modelDirectory: URL) {
        core = EngineCore.shared(for: modelDirectory)
    }

    /// Loads the models. Idempotent; concurrent callers share one load, and a
    /// failed load is retried by the next call.
    public func load() async throws {
        _ = try await core.managers()
    }

    /// Dictation. Starts at once and holds back queued background work.
    public func transcribe(fileURL: URL) async throws -> String {
        try await core.transcribeForDictation(fileURL)
    }

    /// Meeting audio: 16 kHz mono, ideally one window (under 15 s) cut at a pause.
    /// Waits while a dictation is being transcribed. A dictation that starts during
    /// this call overlaps with at most this one piece, so keep pieces short.
    public func transcribeWords(
        samples: [Float], priority: BackgroundPriority
    ) async throws -> [SpokenWord] {
        try await core.transcribeInBackground(samples, priority: priority)
    }
}

private actor EngineCore {
    struct Managers: Sendable {
        let dictation: AsrManager
        /// Same models, separate decoding state, so overlapping calls cannot mix.
        let background: AsrManager
    }

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: EngineCore] = [:]

    static func shared(for directory: URL) -> EngineCore {
        registryLock.withLock {
            let key = directory.standardizedFileURL.path
            if let existing = registry[key] { return existing }
            let core = EngineCore(modelDirectory: directory)
            registry[key] = core
            return core
        }
    }

    private let modelDirectory: URL
    private var loading: Task<Managers, Error>?

    private var activeDictations = 0
    private var backgroundIsRunning = false
    private var waitingLive: [CheckedContinuation<Void, Never>] = []
    private var waitingBatch: [CheckedContinuation<Void, Never>] = []

    private init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
    }

    func transcribeForDictation(_ fileURL: URL) async throws -> String {
        activeDictations += 1
        defer {
            activeDictations -= 1
            startNextBackgroundJob()
        }
        let asr = try await managers().dictation
        try Task.checkCancellation()
        var decoderState = try TdtDecoderState()
        return try await asr.transcribe(fileURL, decoderState: &decoderState).text
    }

    func transcribeInBackground(
        _ samples: [Float], priority: ParakeetEngine.BackgroundPriority
    ) async throws -> [SpokenWord] {
        let asr = try await managers().background
        await waitForTurn(priority)
        defer {
            backgroundIsRunning = false
            startNextBackgroundJob()
        }
        try Task.checkCancellation()

        // The model rejects clips under 0.3 s, and a lone "Yes." can be shorter.
        let padding = max(0, 16_000 - samples.count)
        let padded = padding > 0 ? samples + [Float](repeating: 0, count: padding) : samples
        var decoderState = try TdtDecoderState()
        let result = try await asr.transcribe(padded, decoderState: &decoderState)
        return buildWordTimings(from: result.tokenTimings ?? []).map {
            SpokenWord(text: $0.word, start: $0.startTime, end: max($0.endTime, $0.startTime))
        }
    }

    private func waitForTurn(_ priority: ParakeetEngine.BackgroundPriority) async {
        if activeDictations == 0, !backgroundIsRunning {
            backgroundIsRunning = true
            return
        }
        await withCheckedContinuation { continuation in
            switch priority {
            case .live: waitingLive.append(continuation)
            case .batch: waitingBatch.append(continuation)
            }
        }
    }

    private func startNextBackgroundJob() {
        guard activeDictations == 0, !backgroundIsRunning else { return }
        if !waitingLive.isEmpty {
            backgroundIsRunning = true
            waitingLive.removeFirst().resume()
        } else if !waitingBatch.isEmpty {
            backgroundIsRunning = true
            waitingBatch.removeFirst().resume()
        }
    }

    func managers() async throws -> Managers {
        if let loading { return try await loading.value }

        let directory = modelDirectory
        // Detached: the load is synchronous Core ML work, and one caller being
        // cancelled must not cancel it for the others.
        let task = Task.detached(priority: .userInitiated) {
            let models = try AsrModels.loadLocal(from: directory, version: .ultra)
            return Managers(dictation: AsrManager(models: models), background: AsrManager(models: models))
        }
        loading = task
        do {
            return try await task.value
        } catch {
            if loading == task { loading = nil }
            throw error
        }
    }
}
