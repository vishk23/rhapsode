import Accelerate
import CoreAudio
import Foundation
import os

/// Hands audio from Core Audio's real-time thread to a worker, one producer and one consumer.
///
/// The producer never waits, allocates or makes a system call. Swift has no atomics on
/// macOS 14, so the two sides swap their counters under an unfair lock, but the producer only
/// ever *tries* it: if the consumer holds it (for a few copies of an integer), the block is
/// published with the next one, about 10 ms later.
final class CaptureRingBuffer {
    struct Chunk {
        /// `mach_absolute_time` units, when the first frame was captured.
        let hostTime: UInt64
        var samples: [Float]
    }

    private struct Block {
        var hostTime: UInt64
        var frames: Int
    }

    private struct Shared {
        var lock = os_unfair_lock()
        var blocksWritten = 0
        var blocksRead = 0
        var framesRead = 0
    }

    private struct Producer {
        var blocksWritten = 0
        var framesWritten = 0
        var blocksRead = 0
        var framesRead = 0
    }

    private let frameCapacity: Int
    private let blockCapacity: Int
    // Raw memory rather than arrays or class storage: no reference counting, copy-on-write or
    // exclusivity checks on the real-time thread.
    private let frames: UnsafeMutablePointer<Float>
    private let blocks: UnsafeMutablePointer<Block>
    private let shared: UnsafeMutablePointer<Shared>
    private let producer: UnsafeMutablePointer<Producer>
    private var blocksRead = 0
    private var framesRead = 0
    private var rateMeter = CaptureRateMeter()

    /// The rate audio really arrives at, when that isn't what the device claims.
    func actualRate(claimed: Double) -> Double { rateMeter.rate(claimed: claimed) }

    /// The default holds 10 s at 48 kHz, enough to ride out a stalled disk.
    init(frameCapacity: Int = 1 << 19, blockCapacity: Int = 1 << 13) {
        self.frameCapacity = frameCapacity
        self.blockCapacity = blockCapacity
        frames = .allocate(capacity: frameCapacity)
        // Touches every page now, so the real-time thread never takes a zero-fill fault.
        frames.initialize(repeating: 0, count: frameCapacity)
        blocks = .allocate(capacity: blockCapacity)
        blocks.initialize(repeating: Block(hostTime: 0, frames: 0), count: blockCapacity)
        shared = .allocate(capacity: 1)
        shared.initialize(to: Shared())
        producer = .allocate(capacity: 1)
        producer.initialize(to: Producer())
    }

    deinit {
        frames.deallocate()
        blocks.deallocate()
        shared.deallocate()
        producer.deallocate()
    }

    // MARK: Real-time thread

    /// Mixes Float32 buffers down to mono and stores them. A full buffer drops the new block;
    /// the timestamps of later ones let the file keep its place in time.
    /// Returns false if it was dropped.
    @discardableResult
    func write(_ list: UnsafePointer<AudioBufferList>, hostTime: UInt64) -> Bool {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        var channels = 0
        var count = Int.max
        for buffer in buffers where buffer.mData != nil && buffer.mNumberChannels > 0 {
            channels += Int(buffer.mNumberChannels)
            count = min(count, Int(buffer.mDataByteSize) / (4 * Int(buffer.mNumberChannels)))
        }
        guard channels > 0, count > 0 else { return true }

        exchange()
        let state = producer
        guard state.pointee.framesWritten - state.pointee.framesRead + count <= frameCapacity,
              state.pointee.blocksWritten - state.pointee.blocksRead < blockCapacity else { return false }

        let offset = state.pointee.framesWritten % frameCapacity
        let first = min(count, frameCapacity - offset)
        mix(buffers, channels: channels, from: 0, count: first, into: frames + offset)
        if first < count {
            mix(buffers, channels: channels, from: first, count: count - first, into: frames)
        }
        blocks[state.pointee.blocksWritten % blockCapacity] = Block(hostTime: hostTime, frames: count)
        state.pointee.framesWritten += count
        state.pointee.blocksWritten += 1
        exchange()
        return true
    }

    private func mix(
        _ buffers: UnsafeMutableAudioBufferListPointer, channels: Int,
        from start: Int, count: Int, into output: UnsafeMutablePointer<Float>
    ) {
        vDSP_vclr(output, 1, vDSP_Length(count))
        var gain = 1 / Float(channels)
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let stride = Int(buffer.mNumberChannels)
            let input = data.assumingMemoryBound(to: Float.self) + start * stride
            for channel in 0..<stride {
                vDSP_vsma(input + channel, stride, &gain, output, 1, output, 1, vDSP_Length(count))
            }
        }
    }

    private func exchange() {
        guard os_unfair_lock_trylock(&shared.pointee.lock) else { return }
        shared.pointee.blocksWritten = producer.pointee.blocksWritten
        producer.pointee.blocksRead = shared.pointee.blocksRead
        producer.pointee.framesRead = shared.pointee.framesRead
        os_unfair_lock_unlock(&shared.pointee.lock)
    }

    // MARK: Worker

    /// Everything captured since the last call. Blocks that follow on from each other in time
    /// are joined; a jump of over 5 ms starts a new chunk.
    func read(sampleRate: Double) -> [Chunk] {
        os_unfair_lock_lock(&shared.pointee.lock)
        let available = shared.pointee.blocksWritten
        os_unfair_lock_unlock(&shared.pointee.lock)
        guard available > blocksRead else { return [] }

        var chunks: [Chunk] = []
        while blocksRead < available {
            let block = blocks[blocksRead % blockCapacity]
            rateMeter.add(frames: block.frames, at: CaptureClock.seconds(block.hostTime))
            let offset = framesRead % frameCapacity
            let first = min(block.frames, frameCapacity - offset)
            let joins = chunks.last.map { last in
                let expected = CaptureClock.seconds(last.hostTime) + Double(last.samples.count) / sampleRate
                return abs(CaptureClock.seconds(block.hostTime) - expected) < 0.005
            } ?? false
            if !joins { chunks.append(Chunk(hostTime: block.hostTime, samples: [])) }
            let last = chunks.count - 1
            chunks[last].samples.append(contentsOf: UnsafeBufferPointer(start: frames + offset, count: first))
            if first < block.frames {
                chunks[last].samples.append(contentsOf: UnsafeBufferPointer(start: frames, count: block.frames - first))
            }
            framesRead += block.frames
            blocksRead += 1
        }

        os_unfair_lock_lock(&shared.pointee.lock)
        shared.pointee.blocksRead = blocksRead
        shared.pointee.framesRead = framesRead
        os_unfair_lock_unlock(&shared.pointee.lock)
        return chunks
    }
}

/// Seconds on the clock Core Audio stamps buffers with. It stops while the Mac sleeps, so
/// sleep takes up no time in a recording, in either track.
enum CaptureClock {
    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1_000_000_000
    }()

    static func seconds(_ hostTime: UInt64) -> TimeInterval { Double(hostTime) * secondsPerTick }
    static func hostTime(_ seconds: TimeInterval) -> UInt64 { UInt64(seconds / secondsPerTick) }
    static var now: TimeInterval { seconds(mach_absolute_time()) }
}
