import AVFoundation
import Foundation

/// Replaces a finished meeting's PCM recordings with AAC, about a sixth of the size.
enum MeetingAudioArchiver {
    enum Failure: Error { case setup, incomplete(expected: Double, actual: Double) }

    static func duration(of url: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return nil }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    /// Writes `name.m4a` next to `name.caf` and returns its name once it is complete.
    /// Never touches the original.
    static func compress(_ name: String, in folder: URL) throws -> String {
        let source = folder.appendingPathComponent(name)
        let base = source.deletingPathExtension().lastPathComponent
        let target = folder.appendingPathComponent("\(base).m4a")
        let partial = folder.appendingPathComponent("\(base)-partial.m4a")
        try? FileManager.default.removeItem(at: partial)
        defer { try? FileManager.default.removeItem(at: partial) }

        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = input.processingFormat
        try encode(input, to: partial)

        // Opened again from disk: this checks what a player will see.
        let expected = Double(input.length) / format.sampleRate
        let actual = duration(of: partial) ?? 0
        guard abs(actual - expected) < 0.25 else {
            throw Failure.incomplete(expected: expected, actual: actual)
        }
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: target)
        }
        return target.lastPathComponent
    }

    /// In its own function because the file is only complete once `output` is released.
    private static func encode(_ input: AVAudioFile, to url: URL) throws {
        let format = input.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160_000) else { throw Failure.setup }
        let output = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount, AVEncoderBitRateKey: 40_000,
            ],
            commonFormat: .pcmFormatFloat32, interleaved: false)
        while input.framePosition < input.length {
            try input.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            try output.write(from: buffer)
        }
    }
}
