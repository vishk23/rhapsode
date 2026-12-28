import Foundation
import os.log

private let notesLog = OSLog(subsystem: "com.vishk23.rhapsode", category: "MeetingNotes")

/// Which model writes the notes, from the settings dictation already uses.
struct NotesProvider {
    var apiKey: String
    var baseURL: String
    /// In order of preference.
    var models: [String]

    static let preferredGroqModel = "openai/gpt-oss-120b"

    /// Read from where `AppState` saves them, so meetings need no wiring to it.
    static func current() -> NotesProvider {
        func stored(_ account: String) -> String? {
            let value = AppSettingsStorage.load(account: account)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        let baseURL = stored("api_base_url") ?? AppState.defaultAPIBaseURL
        let chosen = UserDefaults.standard.string(forKey: "post_processing_model") ?? ""
        let fallback = UserDefaults.standard.string(forKey: "post_processing_fallback_model") ?? ""
        return NotesProvider(
            apiKey: stored("groq_api_key") ?? "", baseURL: baseURL,
            models: models(
                chosen: chosen.isEmpty ? AppState.defaultPostProcessingModel : chosen,
                fallback: fallback.isEmpty ? AppState.defaultPostProcessingFallbackModel : fallback,
                baseURL: baseURL))
    }

    /// The cleanup model is picked for speed. Notes can take a few seconds longer, so on
    /// Groq the large model goes first. Other hosts may not have it.
    static func models(chosen: String, fallback: String, baseURL: String) -> [String] {
        let onGroq = URL(string: baseURL)?.host?.lowercased() == "api.groq.com"
        var result: [String] = []
        for model in (onGroq ? [preferredGroqModel] : []) + [chosen, fallback] {
            let model = ModelConfiguration.replacingRetiredModel(model, baseURL: baseURL)
            if !result.contains(model) { result.append(model) }
        }
        return result
    }
}

enum NotesWriterError: LocalizedError {
    case noKey, notAuthorized, offline, busy, unavailable, badReply

    var errorDescription: String? {
        switch self {
        case .noKey: "Add an API key in Settings to get notes. The transcript is saved."
        case .notAuthorized: "The notes service didn't accept your API key. Check it in Settings, then try again. The transcript is saved."
        case .offline: "You're offline, so notes couldn't be written. The transcript is saved. Try again when you're connected."
        case .busy: "The notes service's usage limit was reached. The transcript is saved. Try again in a while."
        case .unavailable: "The notes service isn't answering right now. The transcript is saved. Try again in a few minutes."
        case .badReply: "The notes service didn't return usable notes. The transcript is saved. Try again."
        }
    }
}

/// Writes notes from a transcript, splitting the work when the provider can't take it at once.
final class NotesWriter {
    private let provider: NotesProvider
    private let onStatus: @Sendable (String) -> Void
    private var step = "Writing notes"

    init(provider: NotesProvider, onStatus: @escaping @Sendable (String) -> Void) {
        self.provider = provider
        self.onStatus = onStatus
    }

    /// Below the 131k context of the default model, with room for reasoning and the reply.
    private static let singleRequestTokens = 90_000
    /// Notes can wait out a per-minute limit; a daily one they cannot.
    private static let longestWait: TimeInterval = 90
    /// Three hours of talk is about ten requests, and Groq's entry tier takes one a minute.
    private static let totalWait: TimeInterval = 25 * 60

    func write(_ input: NotesInput, templateID: String) async throws -> WrittenNotes {
        guard !provider.apiKey.isEmpty else { throw NotesWriterError.noKey }
        show("Writing notes")
        var budget = Budget()
        var modelError: Error = NotesWriterError.unavailable
        for model in provider.models {
            // A used-up daily limit is remembered across launches; asking again is pointless.
            let blockedUntil = UserDefaults.standard.double(forKey: LLMCooldownManager.udKey(for: model))
            if blockedUntil > Date().addingTimeInterval(Self.longestWait).timeIntervalSince1970 {
                modelError = NotesWriterError.busy
                continue
            }
            do {
                return try await write(input, templateID: templateID, model: model, budget: &budget)
            } catch let error as ModelFailure {
                os_log(.error, log: notesLog, "%{public}@ failed: %{public}@", model, "\(error)")
                modelError = error.userError
            }
        }
        throw modelError
    }

    /// This model can't do it; another may.
    private enum ModelFailure: Error {
        case busy, unavailable, badReply, tooSmall

        var userError: NotesWriterError {
            switch self {
            case .busy: .busy
            case .unavailable: .unavailable
            case .badReply, .tooSmall: .badReply
            }
        }
    }

    private struct TooLarge: Error { let limit: Int? }

    private struct Budget {
        var waited: TimeInterval = 0
        /// Finished parts by their prompt. If one model reaches its daily limit halfway, the
        /// next one carries on instead of spending its own limit on the same text.
        var records: [NotesRequest: String] = [:]
    }

    private func write(
        _ input: NotesInput, templateID: String, model: String, budget: inout Budget
    ) async throws -> WrittenNotes {
        var limit = Self.singleRequestTokens
        let whole = NotesPrompt.notes(for: input, templateID: templateID)
        if tokens(whole) <= limit {
            do {
                return try await finish(whole, input, model: model, maxOutput: 16_000, budget: &budget)
            } catch let error as TooLarge {
                // The provider's limit covers the reply too.
                limit = error.limit ?? tokens(whole) * 2 / 3
            }
        }
        // Each try is smaller; a limit under 3000 leaves no room for the instructions.
        while limit >= 3000 {
            do {
                return try await writeInParts(
                    input, templateID: templateID, model: model, limit: limit, budget: &budget)
            } catch let error as TooLarge {
                limit = min(error.limit ?? limit, limit * 2 / 3)
            }
        }
        throw ModelFailure.tooSmall
    }

    private func writeInParts(
        _ input: NotesInput, templateID: String, model: String, limit: Int, budget: inout Budget
    ) async throws -> WrittenNotes {
        // A tenth is kept back because token counts here are estimates.
        let usable = limit * 9 / 10
        let reply = min(6000, max(900, usable / 5))
        // The finished notes are longer than any one record.
        let finalReply = min(8000, max(1200, usable * 2 / 5))
        let overhead = tokens(NotesPrompt.part("", number: 1, of: 1, for: input, maxWords: 0))
        // What did not fit may only have been the room asked for the reply.
        let whole = NotesPrompt.notes(for: input, templateID: templateID)
        if tokens(whole) + finalReply <= usable {
            return try await finish(whole, input, model: model, maxOutput: finalReply, budget: &budget)
        }
        let room = usable - reply - overhead
        guard room >= 400 else { throw TooLarge(limit: nil) }
        let mergeOverhead = tokens(NotesPrompt.merge([""], for: input, templateID: templateID))
        let mergeRoom = usable - finalReply - mergeOverhead
        guard mergeRoom >= 400 else { throw TooLarge(limit: nil) }

        var sources = NotesPlanner.parts(of: input.transcript, maxTokens: room)
        // Usually one round. A second one condenses the records themselves.
        for _ in 0..<3 {
            // About two tokens a word as counted here; reasoning needs its own share.
            let words = min(700, reply / 3, max(60, mergeRoom / 2 / max(sources.count, 1)))
            var records: [String] = []
            for (index, source) in sources.enumerated() {
                show("Writing notes (part \(index + 1) of \(sources.count))")
                let request = NotesPrompt.part(
                    source, number: index + 1, of: sources.count, for: input, maxWords: words)
                if budget.records[request] == nil {
                    budget.records[request] = try await complete(
                        request, model: model, maxOutput: reply, effort: "low", budget: &budget)
                }
                records.append(budget.records[request] ?? "")
            }
            if NotesPlanner.estimatedTokens(NotesPrompt.joined(records)) <= mergeRoom {
                show("Writing notes (putting the parts together)")
                return try await finish(
                    NotesPrompt.merge(records, for: input, templateID: templateID), input,
                    model: model, maxOutput: finalReply, budget: &budget)
            }
            sources = NotesPlanner.parts(of: records.flatMap { $0.components(separatedBy: "\n") }, maxTokens: room)
        }
        throw ModelFailure.badReply
    }

    private func tokens(_ request: NotesRequest) -> Int {
        NotesPlanner.estimatedTokens(request.system) + NotesPlanner.estimatedTokens(request.user)
    }

    private func finish(
        _ request: NotesRequest, _ input: NotesInput, model: String, maxOutput: Int, budget: inout Budget
    ) async throws -> WrittenNotes {
        // Reasoning spends reply tokens, so it only gets to think hard with room to spare.
        let reply = try await complete(
            request, model: model, maxOutput: maxOutput, effort: maxOutput >= 8000 ? "high" : "medium",
            budget: &budget)
        let said = input.meeting.segments.map(\.text).joined(separator: " ")
        guard !RefusalDetector.isRefusal(output: reply, rawTranscript: said) else { throw ModelFailure.badReply }
        let notes = NotesParser.parse(reply)
        guard notes.title != nil || !notes.markdown.isEmpty else { throw ModelFailure.badReply }
        return notes
    }

    // MARK: One request

    private func complete(
        _ request: NotesRequest, model: String, maxOutput: Int, effort: String, budget: inout Budget
    ) async throws -> String {
        var effort = effort
        var failures = 0
        while true {
            try Task.checkCancellation()
            let data: Data
            let response: HTTPURLResponse
            do {
                let result = try await LLMAPITransport.data(
                    for: try urlRequest(request, model: model, maxOutput: maxOutput, effort: effort))
                guard let http = result.1 as? HTTPURLResponse else { throw ModelFailure.badReply }
                (data, response) = (result.0, http)
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                if !NetworkMonitor.shared.isOnline || error.code == .notConnectedToInternet {
                    throw NotesWriterError.offline
                }
                failures += 1
                guard failures < 3 else { throw ModelFailure.unavailable }
                try await pause(Double(failures) * 3)
                continue
            }

            guard response.statusCode == 200 else {
                let body = String(decoding: data, as: UTF8.self)
                switch NotesFailure.classify(status: response.statusCode, body: body) {
                case .tooLarge(let limit):
                    let header = response.value(forHTTPHeaderField: "x-ratelimit-limit-tokens").flatMap(Int.init)
                    throw TooLarge(limit: limit ?? header)
                case .notAuthorized: throw NotesWriterError.notAuthorized
                case .modelUnavailable, .rejected:
                    os_log(.error, log: notesLog, "status %d", response.statusCode)
                    throw ModelFailure.unavailable
                case .serverError:
                    failures += 1
                    guard failures < 3 else { throw ModelFailure.unavailable }
                    try await pause(Double(failures) * 3)
                case .rateLimited:
                    let wait = LLMCooldownManager.rateLimitCooldown(from: response)
                    // Tells dictation cleanup to go straight to its other model meanwhile.
                    await LLMCooldownManager.shared.setCooldown(
                        model, retryAfterSeconds: wait.seconds, persist: wait.isDaily)
                    guard !wait.isDaily, wait.seconds <= Self.longestWait,
                          budget.waited + wait.seconds <= Self.totalWait else { throw ModelFailure.busy }
                    budget.waited += wait.seconds + 1
                    waiting(true)
                    try await pause(wait.seconds + 1)
                    waiting(false)
                }
                continue
            }

            let reply = Self.reply(in: data, model: model)
            if let reply, !reply.truncated, !reply.text.isEmpty { return reply.text }
            guard effort != "low", reply?.truncated == true || reply?.text.isEmpty == true else {
                // Cut off even with little reasoning. Most of the notes beat none.
                if let reply, reply.text.count > 200 { return reply.text }
                throw ModelFailure.badReply
            }
            effort = "low"
        }
    }

    private func show(_ step: String) {
        self.step = step
        onStatus(step)
    }

    private func waiting(_ isWaiting: Bool) {
        onStatus(isWaiting ? "\(step). Waiting for the notes service's per-minute limit" : step)
    }

    private func pause(_ seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func urlRequest(
        _ request: NotesRequest, model: String, maxOutput: Int, effort: String
    ) throws -> URLRequest {
        guard let url = URL(string: provider.baseURL)?.appendingPathComponent("chat/completions") else {
            throw ModelFailure.unavailable
        }
        var result = URLRequest(url: url)
        result.httpMethod = "POST"
        result.timeoutInterval = 180
        result.setValue("Bearer \(provider.apiKey)", forHTTPHeaderField: "Authorization")
        result.setValue("application/json", forHTTPHeaderField: "Content-Type")
        result.httpBody = try JSONSerialization.data(
            withJSONObject: Self.payload(request, model: model, maxOutput: maxOutput, effort: effort))
        return result
    }

    static func payload(_ request: NotesRequest, model: String, maxOutput: Int, effort: String) -> [String: Any] {
        var payload: [String: Any] = [
            "model": model,
            // Some freedom of phrasing without making things up.
            "temperature": 0.2,
            "messages": [
                ["role": "system", "content": request.system],
                ["role": "user", "content": request.user],
            ],
        ]
        // Unknown models on other hosts may reject these fields.
        if model.contains("gpt-oss") {
            payload["reasoning_effort"] = effort
            payload["include_reasoning"] = false
            payload["max_completion_tokens"] = maxOutput
        } else if ModelConfiguration.llmModels.contains(model) {
            let config = ModelConfiguration.config(for: model)
            if let effort = config.reasoningEffort { payload["reasoning_effort"] = effort }
            if let include = config.includeReasoning { payload["include_reasoning"] = include }
            payload["max_completion_tokens"] = maxOutput
        }
        return payload
    }

    static func reply(in data: Data, model: String) -> (text: String, truncated: Bool)? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choice = (json["choices"] as? [[String: Any]])?.first,
              let message = choice["message"] as? [String: Any] else { return nil }
        let text = ModelConfiguration.stripThinkTags(message["content"] as? String ?? "")
        return (text, choice["finish_reason"] as? String == "length")
    }
}
