import AppKit
import PDFKit

/// Sends the assistant's requests to the service the notes already use.
enum AssistService {
    /// Small and quick, with a daily limit of its own on Groq, so watching a meeting
    /// doesn't use up what dictation cleanup and answers need.
    private static let watchModel = "openai/gpt-oss-20b"

    /// Stays connected, because a new connection would add to every answer. Not shared
    /// with dictation, which replaces its own after an error.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    static func send(_ request: NotesRequest, _ use: AssistSession.Use) async throws -> AssistSession.Reply {
        let provider = NotesProvider.current()
        guard !provider.apiKey.isEmpty else { throw AssistSession.Failure.noKey }
        var models = provider.models
        if use == .watch, URL(string: provider.baseURL)?.host?.lowercased() == "api.groq.com" {
            // Nothing else: the notes afterwards need what is left of the large model's limit.
            models = [watchModel]
        }
        var failure = AssistSession.Failure.unavailable
        for model in models {
            if await LLMCooldownManager.shared.isInCooldown(model) {
                failure = .busy(seconds: 60)
                continue
            }
            do {
                return try await send(request, use, model: model, provider: provider)
            } catch let error as AssistSession.Failure {
                // Another model won't help with these.
                if error.needsUser || error == .offline { throw error }
                failure = error
            }
        }
        throw failure
    }

    private static func send(
        _ request: NotesRequest, _ use: AssistSession.Use, model: String, provider: NotesProvider
    ) async throws -> AssistSession.Reply {
        guard let url = URL(string: provider.baseURL)?.appendingPathComponent("chat/completions") else {
            throw AssistSession.Failure.unavailable
        }
        var http = URLRequest(url: url)
        http.httpMethod = "POST"
        // Later than this the conversation has moved on.
        http.timeoutInterval = use == .answer ? 15 : 25
        http.setValue("Bearer \(provider.apiKey)", forHTTPHeaderField: "Authorization")
        http.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = try JSONSerialization.data(withJSONObject: NotesWriter.payload(
            request, model: model, maxOutput: use == .answer ? 900 : 1200, effort: "low"))

        let data: Data
        let response: HTTPURLResponse
        do {
            let result = try await session.upload(for: http, from: body)
            guard let answer = result.1 as? HTTPURLResponse else { throw AssistSession.Failure.unavailable }
            (data, response) = (result.0, answer)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw !NetworkMonitor.shared.isOnline || error.code == .notConnectedToInternet
                ? AssistSession.Failure.offline : .unavailable
        }
        guard response.statusCode == 200 else {
            switch NotesFailure.classify(status: response.statusCode, body: String(decoding: data, as: UTF8.self)) {
            case .notAuthorized: throw AssistSession.Failure.notAuthorized
            case .rateLimited:
                let wait = LLMCooldownManager.rateLimitCooldown(from: response)
                await LLMCooldownManager.shared.setCooldown(
                    model, retryAfterSeconds: wait.seconds, persist: wait.isDaily)
                throw AssistSession.Failure.busy(seconds: wait.seconds)
            case .tooLarge, .modelUnavailable, .serverError, .rejected: throw AssistSession.Failure.unavailable
            }
        }
        guard let reply = NotesWriter.reply(in: data, model: model), !reply.text.isEmpty else {
            throw AssistSession.Failure.unavailable
        }
        return .init(
            text: reply.text,
            remaining: response.value(forHTTPHeaderField: "x-ratelimit-remaining-requests").flatMap(Int.init))
    }
}

/// Reads the files the user lets the assistant look things up in.
enum AssistFolder {
    private static let textTypes: Set<String> = ["md", "markdown", "txt", "text", "csv", "org"]
    private static let documentTypes: [String: NSAttributedString.DocumentType] = [
        "docx": .officeOpenXML, "doc": .docFormat, "rtf": .rtf, "odt": .openDocument,
    ]
    private static let maxFiles = 400
    private static let maxFileBytes = 20_000_000
    private static let maxCharacters = 6_000_000

    /// Blocking. Skips what it can't read. Stops at a size that still searches instantly.
    static func passages(in folder: URL) -> [AssistLibrary.Passage] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        var result: [AssistLibrary.Passage] = []
        var read = 0, characters = 0
        for case let file as URL in files {
            if file.lastPathComponent == "node_modules" { files.skipDescendants(); continue }
            guard !Task.isCancelled, read < maxFiles, characters < maxCharacters else { break }
            let isKnown = textTypes.contains(file.pathExtension.lowercased())
                || documentTypes[file.pathExtension.lowercased()] != nil || file.pathExtension.lowercased() == "pdf"
            guard isKnown, let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                  (values.fileSize ?? 0) <= maxFileBytes else { continue }
            autoreleasepool {
                guard let text = text(of: file), !text.isEmpty else { return }
                let kept = String(text.prefix(maxCharacters - characters))
                characters += kept.count
                read += 1
                result += AssistLibrary.passages(from: kept, source: file.lastPathComponent)
            }
        }
        return result
    }

    private static func text(of file: URL) -> String? {
        let type = file.pathExtension.lowercased()
        if type == "pdf" { return PDFDocument(url: file)?.string }
        if let format = documentTypes[type] {
            // The format is named, never guessed: a web page saved as .doc would go to an
            // importer that only works on the main thread.
            return try? NSAttributedString(url: file, options: [.documentType: format], documentAttributes: nil).string
        }
        return (try? String(contentsOf: file, encoding: .utf8)) ?? (try? String(contentsOf: file, encoding: .isoLatin1))
    }
}
