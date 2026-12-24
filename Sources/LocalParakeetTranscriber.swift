import Foundation
import LocalSpeech
import os.log

private let parakeetLog = OSLog(subsystem: "com.vishk23.rhapsode", category: "Parakeet")

enum LocalParakeetError: LocalizedError {
    case modelUnavailable

    var errorDescription: String? {
        "The on-device Parakeet model is not installed or not supported on this Mac."
    }
}

/// In-process Parakeet transcription. One engine is shared so the models stay
/// resident between dictations.
enum LocalParakeetTranscriber {
    static var modelDirectory: URL {
        AppState.appSupportBaseDirectory()
            .appendingPathComponent("ParakeetModels/parakeet-ultra-coreml", isDirectory: true)
    }

    private static let engine = ParakeetEngine(modelDirectory: modelDirectory)
    private static let ready = OSAllocatedUnfairLock(initialState: false)

    /// Loaded, so a transcription starts at once. The first launch after an update
    /// takes about 20 s to get here, because macOS recompiles the model for the new app.
    static var isReady: Bool { ready.withLock { $0 } }

    private static let requiredFiles: [String] =
        ["Preprocessor", "Encoder", "Decoder", "JointDecisionv3"].flatMap { model in
            ["coremldata.bin", "model.mil", "weights/weight.bin"].map { "\(model).mlmodelc/\($0)" }
        } + ["parakeet_vocab.json"]

    /// Parakeet TDT v3's languages.
    private static let supportedLanguages: Set<String> = [
        "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it",
        "lt", "lv", "mt", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk",
    ]

    static var isAvailable: Bool {
        #if arch(arm64)
        let directory = modelDirectory
        return requiredFiles.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
        #else
        return false
        #endif
    }

    /// `nil` means auto-detect. Accepts both "en" and "en-US" forms.
    static func supports(language: String?) -> Bool {
        guard let language else { return true }
        let code = language.lowercased().prefix { $0 != "-" && $0 != "_" }
        return supportedLanguages.contains(String(code))
    }

    static func preload() {
        guard isAvailable else { return }
        Task.detached(priority: .utility) {
            do {
                let start = CFAbsoluteTimeGetCurrent()
                try await engine.load()
                let wasReady = ready.withLock { value in defer { value = true }; return value }
                if !wasReady {
                    os_log(.default, log: parakeetLog, "model ready in %.1fs", CFAbsoluteTimeGetCurrent() - start)
                }
            } catch {
                os_log(.error, log: parakeetLog, "preload failed: %{public}@", error.localizedDescription)
            }
        }
    }

    /// The duration logged includes the model load when this call has to wait for it.
    static func transcribe(fileURL: URL) async throws -> String {
        try Task.checkCancellation()
        guard isAvailable else { throw LocalParakeetError.modelUnavailable }
        let start = CFAbsoluteTimeGetCurrent()
        let raw = try await engine.transcribe(fileURL: fileURL)
        try Task.checkCancellation()
        os_log(.info, log: parakeetLog, "transcribed in %.0fms", (CFAbsoluteTimeGetCurrent() - start) * 1000)
        return FillerFilter.clean(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
