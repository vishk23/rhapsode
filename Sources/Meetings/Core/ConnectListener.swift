import Darwin
import Foundation
import os.log

/// Takes calls from the `rhapsode-mcp` helper. All waiting happens away from the main thread,
/// and nothing a caller sends or fails to send can hold up the app.
final class ConnectListener: @unchecked Sendable {
    typealias Handler = @MainActor @Sendable (ConnectCall) async -> ConnectReply

    private static let log = OSLog(subsystem: "com.vishk23.rhapsode", category: "Connect")
    private static let maxCalls = 24

    private let path: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "com.vishk23.rhapsode.connect")
    private let work = DispatchQueue(label: "com.vishk23.rhapsode.connect-calls", qos: .userInitiated, attributes: .concurrent)
    /// Everything below is only touched on `queue`.
    private var source: DispatchSourceRead?
    private var openCalls = 0

    init(path: String, handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    func start() { queue.async { [self] in listen() } }

    /// Returns once the path is free for the next one.
    func stop() {
        queue.sync { [self] in
            guard let source else { return }
            source.cancel()
            self.source = nil
            unlink(path)
        }
    }

    private func listen() {
        guard source == nil else { return }
        let fd = ConnectSocket.open()
        guard fd >= 0 else { return }
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        // Left over from a crash. It is only ever our own socket.
        var info = stat()
        if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK { unlink(path) }
        guard ConnectSocket.withAddress(path, { bind(fd, $0, $1) }) == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 16) == 0 else {
            os_log(.error, log: Self.log, "cannot listen: %{public}d", errno)
            close(fd)
            return
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.accept(fd) }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    private func accept(_ listening: Int32) {
        let fd = Darwin.accept(listening, nil, nil)
        guard fd >= 0 else { return }
        var user: uid_t = 0, group: gid_t = 0
        guard openCalls < Self.maxCalls, getpeereid(fd, &user, &group) == 0, user == getuid() else {
            close(fd)
            return
        }
        ConnectSocket.prepare(fd)
        // It may inherit the listening socket's setting.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        ConnectSocket.setTimeout(fd, SO_RCVTIMEO, seconds: 5)
        ConnectSocket.setTimeout(fd, SO_SNDTIMEO, seconds: 5)
        openCalls += 1
        work.async { [self] in serve(fd) }
    }

    private func finish(_ fd: Int32) {
        close(fd)
        queue.async { self.openCalls -= 1 }
    }

    private func serve(_ fd: Int32) {
        guard let line = ConnectSocket.readLine(fd),
              let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let tool = json["tool"] as? String, let chat = json["chat"] as? String else { return finish(fd) }
        let call = ConnectCall(
            chatID: chat, app: json["app"] as? String ?? "", maxWait: (json["max_wait"] as? NSNumber)?.doubleValue ?? 50,
            tool: tool, arguments: json["arguments"] as? [String: Any] ?? [:])
        let handler = handler
        let running = Task { await handler(call) }
        // The caller sends nothing more, so anything here means that it has hung up.
        let hangUp = DispatchSource.makeReadSource(fileDescriptor: fd, queue: work)
        hangUp.setEventHandler {
            running.cancel()
            hangUp.cancel()
        }
        let isReleased = DispatchSemaphore(value: 0)
        hangUp.setCancelHandler { isReleased.signal() }
        hangUp.resume()
        Task { [self] in
            let reply = await running.value
            hangUp.cancel()
            work.async { [self] in
                // The source must have let go of the socket before it is closed.
                isReleased.wait()
                let message: [String: Any] = ["text": reply.text, "error": reply.isError]
                if let data = try? JSONSerialization.data(withJSONObject: message) { ConnectSocket.writeLine(fd, data) }
                finish(fd)
            }
        }
    }
}
