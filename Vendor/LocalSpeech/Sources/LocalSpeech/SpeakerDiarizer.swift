import AVFoundation
import Foundation
internal import FluidAudio

/// A stretch of audio attributed to one speaker. Turns of different speakers can overlap.
public struct SpeakerTurn: Sendable, Equatable {
    public let speaker: String
    public let start: TimeInterval
    public let end: TimeInterval
}

/// Tells speakers apart in a finished recording: pyannote Community-1 segmentation,
/// WeSpeaker embeddings and VBx clustering, all on this Mac.
///
/// The models (CC-BY-4.0, about 30 MB) come from
/// huggingface.co/FluidInference/speaker-diarization-coreml on first use.
public struct SpeakerDiarizer: Sendable {
    public enum Progress: Sendable, Equatable {
        case downloadingModels(Double)
        case analyzing(Double)
    }

    /// macOS 14 has a Core ML bug that can crash the whole process in this
    /// pipeline (FluidAudio #878), which would take a recording down with it.
    public static var isSupported: Bool {
        if #available(macOS 15.0, *) { return true }
        return false
    }

    private let modelDirectory: URL

    public init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
    }

    /// Empty when nobody speaks. Models are released again when this returns.
    public func turns(
        in fileURL: URL, onProgress: @escaping @Sendable (Progress) -> Void
    ) async throws -> [SpeakerTurn] {
        let source = try FileSampleSource(url: fileURL)
        let seconds = Double(source.sampleCount) / 16_000

        var config = OfflineDiarizerConfig()
        // Same output as the default of 32 for a quarter of the peak memory.
        config.segmentation.batchSize = 8
        // Denser windows catch quick exchanges better, but clustering memory grows
        // with the square of the window count, so long meetings use the default.
        config.segmentation.stepRatio = seconds <= 75 * 60 ? 0.1 : 0.2
        config.embedding.minSegmentDurationSeconds = 0

        let models = try await OfflineDiarizerModels.load(from: modelDirectory) { progress in
            // The first half is the download, reported as finished when nothing was missing.
            if case .downloading = progress.phase, progress.fractionCompleted < 0.5 {
                onProgress(.downloadingModels(progress.fractionCompleted * 2))
            }
        }
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: models)
        do {
            let result = try await manager.process(audioSource: source, audioLoadingSeconds: 0) { done, total in
                onProgress(.analyzing(Double(done) / Double(max(total, 1))))
            }
            return result.segments.map {
                SpeakerTurn(
                    speaker: $0.speakerId, start: TimeInterval($0.startTimeSeconds),
                    end: TimeInterval($0.endTimeSeconds))
            }
        } catch OfflineDiarizationError.noSpeechDetected {
            return []
        }
    }
}

/// Reads the recording in place. FluidAudio's own file path first writes a Float32
/// copy, which for a three-hour meeting is 700 MB of extra disk.
private final class FileSampleSource: AudioSampleSource, @unchecked Sendable {
    enum Failure: Error { case unsupportedFormat }

    let sampleCount: Int
    private let file: AVAudioFile
    private let lock = NSLock()

    init(url: URL) throws {
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1 else {
            throw Failure.unsupportedFormat
        }
        sampleCount = Int(file.length)
    }

    func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        destination.update(repeating: 0, count: count)
        let available = min(count, sampleCount - offset)
        guard available > 0 else { return }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(available))
        else { throw Failure.unsupportedFormat }
        file.framePosition = AVAudioFramePosition(offset)
        var written = 0
        while written < available {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(available - written))
            let read = Int(buffer.frameLength)
            guard read > 0, let channel = buffer.floatChannelData?[0] else { break }
            (destination + written).update(from: channel, count: read)
            written += read
        }
    }
}
