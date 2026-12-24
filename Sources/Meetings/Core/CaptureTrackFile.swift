import AVFoundation
import Foundation

/// Decides where each piece of 16 kHz audio belongs, so that frame N is always N/16000
/// seconds into the meeting however the audio arrived.
struct CaptureTimeline {
    static let sampleRate = 16_000.0
    /// Timestamps wander by less than this; correcting it would only add noise. 2 ms.
    private static let tolerance = 32
    /// Beyond this it is a gap (or an overlap), not a clock running fast or slow. 50 ms.
    private static let gap = 800

    private(set) var position = 0

    /// Returns the samples to store and the frame to store them at.
    mutating func place(_ samples: [Float], at time: TimeInterval) -> (frame: Int, samples: [Float])? {
        guard !samples.isEmpty else { return nil }
        let error = Int((time * Self.sampleRate).rounded()) - position
        var output = samples
        if error > Self.gap {
            position += error
        } else if error < -Self.gap {
            guard -error < samples.count else { return nil }
            output.removeFirst(-error)
        } else if abs(error) > Self.tolerance, samples.count > 1 {
            // The device's clock and the Mac's differ by up to 0.01%, a third of a second an
            // hour. Stretching a chunk by 0.2% at most now and then is inaudible.
            let change = min(abs(error), max(1, samples.count / 500))
            output = Self.stretch(samples, to: samples.count + (error > 0 ? change : -change))
        }
        let frame = position
        position += output.count
        return (frame, output)
    }

    init(position: Int = 0) { self.position = position }

    /// Moves on through silence. Never goes back.
    mutating func advance(to time: TimeInterval) {
        position = max(position, Int((time * Self.sampleRate).rounded()))
    }

    private static func stretch(_ samples: [Float], to count: Int) -> [Float] {
        guard count > 1 else { return samples }
        let step = Double(samples.count - 1) / Double(count - 1)
        return (0..<count).map { index in
            let x = Double(index) * step
            let i = min(Int(x), samples.count - 2)
            let fraction = Float(x - Double(i))
            return samples[i] + (samples[i + 1] - samples[i]) * fraction
        }
    }
}

/// Streams mono audio to 16 kHz and works out the capture time of what comes out.
final class CaptureResampler {
    let sourceRate: Double
    private let converter: AVAudioConverter?
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private var framesIn = 0
    private var framesOut = 0

    init(sourceRate: Double) {
        self.sourceRate = sourceRate
        input = AVAudioFormat(standardFormatWithSampleRate: sourceRate, channels: 1)!
        output = AVAudioFormat(standardFormatWithSampleRate: CaptureTimeline.sampleRate, channels: 1)!
        converter = sourceRate == CaptureTimeline.sampleRate ? nil : AVAudioConverter(from: input, to: output)
        converter?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
    }

    func convert(_ samples: [Float], at time: TimeInterval) -> (samples: [Float], time: TimeInterval) {
        // The converter holds some audio back, so its output starts earlier than this input.
        let start = time - Double(framesIn) / sourceRate + Double(framesOut) / CaptureTimeline.sampleRate
        framesIn += samples.count
        guard let converter else {
            framesOut += samples.count
            return (samples, start)
        }
        let capacity = AVAudioFrameCount(Double(samples.count) * output.sampleRate / sourceRate) + 1024
        guard !samples.isEmpty,
              let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)),
              let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return ([], start) }
        source.frameLength = source.frameCapacity
        samples.withUnsafeBufferPointer { source.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
        var given = false
        var error: NSError?
        converter.convert(to: result, error: &error) { _, status in
            status.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : source
        }
        guard error == nil else { return ([], start) }
        framesOut += Int(result.frameLength)
        return (Array(UnsafeBufferPointer(start: result.floatChannelData![0], count: Int(result.frameLength))), start)
    }
}

/// A 16 kHz mono PCM16 CAF that is complete at every moment.
///
/// Written by hand because CAF lets the last chunk declare "until the end of the file", so
/// there is no length to fix up and a killed process still leaves a playable recording.
/// Audio goes to absolute offsets: skipped parts read back as silence, and a failed write
/// leaves a silent hole instead of shifting everything after it.
final class CaptureCAFWriter {
    static let headerSize = 68
    private let descriptor: Int32
    /// Already in the file when it was opened.
    let frames: Int
    private let syncQueue = DispatchQueue(label: "com.vishk23.rhapsode.meeting.sync", qos: .utility)

    /// Goes on with a recording that was cut short. Nothing already in it is touched.
    init(continuing url: URL) throws {
        descriptor = open(url.path, O_RDWR | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.lastError() }
        var found = [UInt8](repeating: 0, count: Self.headerSize)
        let size = lseek(descriptor, 0, SEEK_END)
        guard pread(descriptor, &found, found.count, 0) == found.count, found == Self.header else {
            close(descriptor)
            throw POSIXError(.EFTYPE)
        }
        frames = (Int(size) - Self.headerSize) / 2
    }

    /// Refuses to replace a file, which could only be another recording.
    init(url: URL) throws {
        descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw Self.lastError() }
        frames = 0
        do {
            try write(Self.header, at: 0)
        } catch {
            close(descriptor)
            unlink(url.path)
            throw error
        }
    }

    deinit { close(descriptor) }

    func write(_ samples: [Float], atFrame frame: Int) throws {
        let pcm = samples.map { Int16(max(-1, min(1, $0)) * 32767).littleEndian }
        try pcm.withUnsafeBytes { try write($0, at: Self.headerSize + frame * 2) }
    }

    /// Fills up to `frame` with silence, at no cost in disk space.
    func extend(toFrame frame: Int) throws {
        guard ftruncate(descriptor, off_t(Self.headerSize + frame * 2)) == 0 else { throw Self.lastError() }
    }

    /// Pushes what has been written through to the drive itself, so a power cut costs seconds
    /// rather than whatever macOS was still holding. Returns at once: a slow drive must not
    /// hold up the audio.
    func sync() {
        syncQueue.async { _ = fcntl(self.descriptor, F_FULLFSYNC) }
    }

    private func write(_ bytes: UnsafeRawBufferPointer, at offset: Int) throws {
        var done = 0
        while done < bytes.count {
            let count = pwrite(descriptor, bytes.baseAddress! + done, bytes.count - done, off_t(offset + done))
            if count < 0 {
                if errno == EINTR { continue }
                throw Self.lastError()
            }
            done += count
        }
    }

    private func write(_ bytes: [UInt8], at offset: Int) throws {
        try bytes.withUnsafeBytes { try write($0, at: offset) }
    }

    private static func lastError() -> Error { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private static let header: [UInt8] = {
        func big<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }
        var bytes = Array("caff".utf8) + big(UInt16(1)) + big(UInt16(0))
        bytes += Array("desc".utf8) + big(Int64(32))
        bytes += big(CaptureTimeline.sampleRate.bitPattern) + Array("lpcm".utf8)
        bytes += big(UInt32(2)) // little-endian integers
        bytes += big(UInt32(2)) + big(UInt32(1)) + big(UInt32(1)) + big(UInt32(16))
        bytes += Array("data".utf8) + big(Int64(-1)) + big(UInt32(0))
        return bytes
    }()
}

/// Everything between a device's samples and the file on disk, for one track.
final class CaptureTrackFile {
    private let writer: CaptureCAFWriter
    private var timeline = CaptureTimeline()
    private var resampler: CaptureResampler?
    /// Set while writes are failing. Each later write is still tried, so a recording carries
    /// on once space is freed.
    private(set) var writeError: Error?

    /// With `continuing`, a file that is already there is added to. A track that had not
    /// started when the recording was cut short gets a new one.
    init(url: URL, continuing: Bool = false) throws {
        if continuing, FileManager.default.fileExists(atPath: url.path) {
            writer = try CaptureCAFWriter(continuing: url)
            timeline = CaptureTimeline(position: writer.frames)
        } else {
            writer = try CaptureCAFWriter(url: url)
        }
    }

    func sync() { writer.sync() }

    var duration: TimeInterval { Double(timeline.position) / CaptureTimeline.sampleRate }

    /// `time` is when the first sample was captured, in seconds from the start of the meeting.
    func append(_ samples: [Float], sampleRate: Double, at time: TimeInterval) -> (samples: [Float], time: TimeInterval)? {
        if resampler?.sourceRate != sampleRate { resampler = CaptureResampler(sourceRate: sampleRate) }
        let converted = resampler!.convert(samples, at: time)
        guard let placed = timeline.place(converted.samples, at: converted.time) else { return nil }
        attempt { try writer.write(placed.samples, atFrame: placed.frame) }
        return (placed.samples, Double(placed.frame) / CaptureTimeline.sampleRate)
    }

    /// Call when the source stops, so the next one doesn't continue its stream.
    func endStream() { resampler = nil }

    func padSilence(to time: TimeInterval) {
        timeline.advance(to: time)
        attempt { try writer.extend(toFrame: timeline.position) }
    }

    private func attempt(_ work: () throws -> Void) {
        do {
            try work()
            writeError = nil
        } catch {
            writeError = error
        }
    }
}
