import Foundation
internal import FluidAudio

/// In-process Parakeet (ultra) speech-to-text that keeps its Core ML models
/// resident once loaded.
public actor ParakeetEngine {
    private let modelDirectory: URL
    private var loading: Task<AsrManager, Error>?

    /// - Parameter modelDirectory: folder that directly holds the `.mlmodelc`
    ///   bundles and vocabulary. Nothing is ever downloaded into it.
    public init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
    }

    /// Loads the models. Idempotent; concurrent callers share one load, and a
    /// failed load is retried by the next call.
    public func load() async throws {
        _ = try await manager()
    }

    public func transcribe(fileURL: URL) async throws -> String {
        let asr = try await manager()
        try Task.checkCancellation()
        var decoderState = try TdtDecoderState()
        return try await asr.transcribe(fileURL, decoderState: &decoderState).text
    }

    private func manager() async throws -> AsrManager {
        if let loading { return try await loading.value }

        let directory = modelDirectory
        // Detached: the load is synchronous Core ML work, and one caller being
        // cancelled must not cancel it for the others.
        let task = Task.detached(priority: .userInitiated) {
            AsrManager(models: try AsrModels.loadLocal(from: directory, version: .ultra))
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
