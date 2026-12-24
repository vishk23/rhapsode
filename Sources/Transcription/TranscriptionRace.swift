import Foundation

/// Races cloud transcription against an on-device engine so a slow or dead
/// provider never holds up a dictation.
///
/// Cloud is preferred while it is prompt: a finished local result is held until
/// `cloudGrace` runs out, then used. Losers are cancelled but never waited for,
/// because on-device inference can't be interrupted mid-window.
public enum TranscriptionRace {
    public enum Source: Equatable, Sendable { case cloud, local }

    public struct Outcome: Equatable, Sendable {
        public let text: String
        public let source: Source
        /// The cloud attempt had already failed, as opposed to just being slow.
        public let cloudFailed: Bool
    }

    /// How long cloud may take before a ready local result is used. Longer clips
    /// legitimately take longer to upload and transcribe.
    public static func cloudGrace(audioSeconds: Double) -> TimeInterval {
        min(3, 1.2 + 0.03 * max(0, audioSeconds))
    }

    private enum Event: Sendable {
        case cloud(Result<String, Error>)
        case local(Result<String, Error>)
        case graceOver
    }

    public static func run(
        cloudGrace: TimeInterval,
        localDelay: TimeInterval,
        cloud: @escaping @Sendable () async throws -> String,
        local: @escaping @Sendable () async throws -> String
    ) async throws -> Outcome {
        let (events, sink) = AsyncStream<Event>.makeStream()
        let runLocal: @Sendable () async -> Void = {
            do { sink.yield(.local(.success(try await local()))) } catch { sink.yield(.local(.failure(error))) }
        }
        var tasks = [
            Task { do { sink.yield(.cloud(.success(try await cloud()))) } catch { sink.yield(.cloud(.failure(error))) } },
            Task {
                guard (try? await Task.sleep(nanoseconds: UInt64(cloudGrace * 1_000_000_000))) != nil else { return }
                sink.yield(.graceOver)
            }
        ]
        // Cancelled and restarted without the delay if cloud fails first.
        let localStarted = LocalStart()
        tasks.append(Task {
            if localDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(localDelay * 1_000_000_000)) }
            guard !Task.isCancelled, localStarted.claim() else { return }
            await runLocal()
        })
        defer { tasks.forEach { $0.cancel() } }

        var cloudError: Error?
        var localError: Error?
        var localText: String?
        var graceOver = false

        for await event in events {
            switch event {
            case .cloud(.success(let text)):
                return Outcome(text: text, source: .cloud, cloudFailed: false)
            case .cloud(.failure(let error)):
                if error is CancellationError { throw error }
                cloudError = error
                if localStarted.claim() { tasks.append(Task { await runLocal() }) }
            case .local(.success(let text)):
                localText = text
            case .local(.failure(let error)):
                localError = error
            case .graceOver:
                graceOver = true
            }

            if let cloudError {
                if let localText { return Outcome(text: localText, source: .local, cloudFailed: true) }
                if localError != nil { throw cloudError }
            } else if graceOver, let localText, !localText.isEmpty {
                // An empty local result isn't trusted over a cloud answer still on its way.
                return Outcome(text: localText, source: .local, cloudFailed: false)
            }
        }
        throw CancellationError()
    }

    /// Lets exactly one caller start the local engine.
    private final class LocalStart: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

public enum BoundedWait {
    /// The task's value if it arrives within `seconds`; otherwise cancels it and returns nil.
    public static func value<T: Sendable>(of task: Task<T?, Never>, within seconds: TimeInterval) async -> T? {
        let (results, sink) = AsyncStream<T?>.makeStream()
        let waiter = Task { sink.yield(await task.value) }
        let timer = Task {
            guard (try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))) != nil else { return }
            sink.yield(nil)
        }
        defer { waiter.cancel(); timer.cancel() }
        for await result in results {
            if result == nil { task.cancel() }
            return result
        }
        task.cancel()
        return nil
    }
}
