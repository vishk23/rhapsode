// The program a Claude or Codex chat starts to talk to Rhapsode (Model Context Protocol over
// standard input and output). It knows the list of tools and passes every call on to the
// running app, which decides everything. It keeps nothing.
//
//   rhapsode-mcp [--max-wait seconds] [--socket path]

import Darwin
import Foundation

signal(SIGPIPE, SIG_IGN)

func option(_ name: String) -> String? {
    guard let index = CommandLine.arguments.firstIndex(of: name), index + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[index + 1]
}

let maxWait = option("--max-wait").flatMap(Double.init).map { min(1700, max(1, $0)) } ?? 50
let appBundle = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let appName = Bundle(url: appBundle)?.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Rhapsode"
let socketPath = option("--socket") ?? ConnectSocket.path(appName: appName)
let chatID = UUID().uuidString

let output = DispatchQueue(label: "output")
let state = DispatchQueue(label: "state")
let calls = DispatchGroup()
/// Set by `initialize`, and by newer clients on every request.
var app = "unknown"
/// Open calls by request id, so that a cancelled one can be hung up.
var open: [String: Int32] = [:]

func send(_ message: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
    output.async { ConnectSocket.writeLine(STDOUT_FILENO, data) }
}

func reply(_ id: Any, _ result: [String: Any]) { send(["jsonrpc": "2.0", "id": id, "result": result]) }

func fail(_ id: Any, _ code: Int, _ message: String) {
    send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message] as [String: Any]])
}

func finish(_ id: Any, _ text: String, isError: Bool) {
    reply(id, ["content": [["type": "text", "text": text]], "isError": isError])
}

func call(_ id: Any, _ params: [String: Any]) {
    let name = params["name"] as? String ?? ""
    let arguments = params["arguments"] as? [String: Any] ?? [:]
    guard ConnectCatalog.tools.contains(where: { $0["name"] as? String == name }) else { return fail(id, -32602, "Unknown tool: \(name)") }
    if name == "guide" {
        let guide = ConnectCatalog.guides[arguments["topic"] as? String ?? ""]
        return finish(id, guide ?? "topic must be prepare, practice or follow.", isError: guide == nil)
    }
    let request: [String: Any] = [
        "chat": chatID, "app": state.sync { app }, "max_wait": maxWait, "tool": name, "arguments": arguments,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: request) else { return fail(id, -32602, "Unreadable arguments") }
    let key = "\(id)"
    calls.enter()
    Thread.detachNewThread {
        defer { calls.leave() }
        guard let fd = ConnectSocket.connect(to: socketPath) else {
            return finish(id, "\(appName) isn't running, or its connection to chats is off. Ask the user to open \(appName) and turn on Settings > Meeting Assistant > Connect your chats.", isError: true)
        }
        state.sync { open[key] = fd }
        let line = ConnectSocket.writeLine(fd, data) ? ConnectSocket.readLine(fd) : nil
        let wasCancelled = state.sync { open.removeValue(forKey: key) == nil }
        close(fd)
        // A cancelled request gets no reply.
        if wasCancelled { return }
        guard let line, let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let text = json["text"] as? String else {
            return finish(id, "\(appName) closed the connection. Try again.", isError: true)
        }
        finish(id, text, isError: json["error"] as? Bool ?? false)
    }
}

func handle(_ message: [String: Any]) {
    let params = message["params"] as? [String: Any] ?? [:]
    guard let method = message["method"] as? String else { return }
    guard let id = message["id"], !(id is NSNull) else {
        if method == "notifications/cancelled", let cancelled = params["requestId"] {
            // Only wakes the waiting read; the thread that opened it closes it.
            state.sync { if let fd = open.removeValue(forKey: "\(cancelled)") { shutdown(fd, SHUT_RDWR) } }
        }
        return
    }
    switch method {
    case "initialize":
        if let name = (params["clientInfo"] as? [String: Any])?["name"] as? String { state.sync { app = name } }
        let known = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]
        let asked = params["protocolVersion"] as? String ?? ""
        reply(id, [
            "protocolVersion": known.contains(asked) ? asked : known.last!,
            "capabilities": ["tools": [:] as [String: Any], "prompts": [:] as [String: Any]],
            "serverInfo": ["name": "rhapsode", "title": appName, "version": "1.0.0"],
            "instructions": ConnectCatalog.instructions,
        ])
    case "ping": reply(id, [:])
    case "tools/list": reply(id, ["tools": ConnectCatalog.tools])
    case "tools/call": call(id, params)
    case "prompts/list": reply(id, ["prompts": ConnectCatalog.prompts])
    case "prompts/get":
        let name = params["name"] as? String ?? ""
        guard let guide = ConnectCatalog.guides[name] else { return fail(id, -32602, "Unknown prompt: \(name)") }
        reply(id, ["messages": [["role": "user", "content": ["type": "text", "text": guide]] as [String: Any]]])
    // Newer clients ask with server/discover first and fall back to initialize on this error.
    default: fail(id, -32601, "Method not found: \(method)")
    }
}

while let line = readLine(strippingNewline: true) {
    guard !line.isEmpty else { continue }
    switch try? JSONSerialization.jsonObject(with: Data(line.utf8)) {
    case let message as [String: Any]: handle(message)
    case let batch as [[String: Any]]: batch.forEach(handle)
    default: fail(NSNull(), -32700, "Parse error")
    }
}
// The chat has ended. Hanging up tells the app.
state.sync { open.values.forEach { shutdown($0, SHUT_RDWR) } }
_ = calls.wait(timeout: .now() + 1)
output.sync {}
