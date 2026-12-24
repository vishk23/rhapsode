import AppKit
import Darwin
import os.log

/// Reopens the app if it dies in the middle of a recording.
///
/// A small shell process waits at the other end of a pipe. However this app ends, macOS closes
/// the pipe and the shell wakes up; nothing polls. It reopens the app only if the marker file
/// is still there, which is removed first whenever the recording is meant to end.
final class CrashRelauncher {
    private static let log = OSLog(subsystem: "com.vishk23.rhapsode", category: "CrashRelauncher")
    /// `open` can fail for a moment while macOS is still noticing that the app is gone.
    private static let script = """
        trap '' HUP INT TERM
        read -r _
        for _ in 1 2 3 4 5 6; do
            [ -e "$1" ] || exit 0
            sleep 1
            /usr/bin/open "$2" && exit 0
        done
        """

    private let pipe = Pipe()
    private let marker: URL
    private var terminationSignal: DispatchSourceSignal?

    /// Nil when there is no app to reopen, as in tests.
    init?(marker: URL, app: URL = Bundle.main.bundleURL) {
        guard app.pathExtension == "app" else { return nil }
        self.marker = marker
        // Our end must not leak into the shell, or into anything else the app starts: a copy
        // held open there would hide this app's death.
        let writeEnd = pipe.fileHandleForWriting.fileDescriptor
        _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)

        do {
            try Self.spawn(
                ["/bin/sh", "-c", Self.script, "rhapsode-relauncher", marker.path, app.path],
                input: pipe.fileHandleForReading.fileDescriptor)
        } catch {
            os_log(.error, log: Self.log, "not watching: %{public}@", error.localizedDescription)
            return nil
        }
        try? pipe.fileHandleForReading.close()
        watchForTermination()
    }

    deinit {
        if let terminationSignal {
            terminationSignal.cancel()
            signal(SIGTERM, SIG_DFL)
        }
    }

    /// Being asked to quit isn't a crash. Finishes the recording as a normal quit does.
    private func watchForTermination() {
        // A handler that does nothing, not SIG_IGN: programs the app starts would inherit that.
        signal(SIGTERM) { _ in }
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
        source.setEventHandler { [marker] in
            try? FileManager.default.removeItem(at: marker)
            DispatchQueue.main.async { NSApp.terminate(nil) }
            // Even if the main thread is stuck.
            DispatchQueue.global().asyncAfter(deadline: .now() + 12) { _exit(0) }
        }
        source.resume()
        terminationSignal = source
    }

    /// In a session of its own, because macOS stops an app's process group along with it.
    private static func spawn(_ arguments: [String], input: Int32) throws {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, input, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var argv = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var environment: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
        defer { environment.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, arguments[0], &actions, &attributes, &argv, &environment)
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO) }
        // Collects the shell when a recording ends normally, so no zombie is left behind.
        Thread.detachNewThread {
            var result: Int32 = 0
            while waitpid(pid, &result, 0) < 0, errno == EINTR {}
        }
    }
}
