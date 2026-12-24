import AppKit
import CoreAudio
import Darwin
import Foundation

/// Spots calls by watching which apps have the microphone open. Core Audio says when that
/// changes, so nothing runs in between except one timer while a change settles or a call is on.
final class CallDetector: MeetingDetecting {
    var onCallChange: ((String?) -> Void)?

    private let queue = DispatchQueue(label: "com.vishk23.rhapsode.meeting.detector", qos: .utility)
    // Queue only.
    private var listListener: CoreAudioListener?
    private var restartListener: CoreAudioListener?
    private var processes: [AudioObjectID: Process] = [:]
    private var debouncer = CaptureCallDebouncer()
    private var settleTimer: DispatchWorkItem?

    private struct Process {
        /// Nil for processes that never count as a call.
        let appName: String?
        let listeners: [CoreAudioListener]
    }

    func start() {
        queue.async {
            guard self.listListener == nil else { return }
            self.listen()
        }
    }

    private func listen() {
        // A restarted audio service forgets who was listening, and hands out new objects.
        processes = [:]
        restartListener = CoreAudioListener(
            .system, kAudioHardwarePropertyServiceRestarted, queue: queue
        ) { [weak self] in
            self?.queue.asyncAfter(deadline: .now() + 1) {
                guard self?.listListener != nil else { return }
                self?.listen()
            }
        }
        listListener = CoreAudioListener(
            .system, kAudioHardwarePropertyProcessObjectList, queue: queue
        ) { [weak self] in self?.refreshProcesses() }
        refreshProcesses()
    }

    func stop() {
        queue.async {
            self.listListener = nil
            self.restartListener = nil
            self.processes = [:]
            self.settleTimer?.cancel()
            let wasInCall = self.debouncer.current != nil
            self.debouncer = CaptureCallDebouncer()
            if wasInCall { self.announce(nil) }
        }
    }

    private func refreshProcesses() {
        guard listListener != nil else { return }
        let ids = Set(AudioObjectID.system.objects(kAudioHardwarePropertyProcessObjectList))
        processes = processes.filter { ids.contains($0.key) }
        for id in ids where processes[id] == nil {
            let name = Self.appName(of: id)
            // Core Audio never announces changes to IsRunningInput itself (macOS 26). It does
            // announce IsRunning, and the device list, which also changes when an app that is
            // already playing sound opens or closes the microphone.
            let selectors = name == nil ? [] : [kAudioProcessPropertyIsRunning, kAudioProcessPropertyDevices]
            processes[id] = Process(appName: name, listeners: selectors.map {
                CoreAudioListener(id, $0, queue: queue) { [weak self] in self?.evaluate(isEvent: true) }
            })
        }
        evaluate(isEvent: true)
    }

    private func evaluate(isEvent: Bool = false) {
        guard listListener != nil else { return }
        settleTimer?.cancel()
        let active = processes.compactMap { id, process in
            process.appName.flatMap { id.flag(kAudioProcessPropertyIsRunningInput) ? $0 : nil }
        }
        let now = CaptureClock.now
        if debouncer.update(activeApps: Set(active), now: now) { announce(debouncer.current) }
        // Looking again now and then during a call covers an end that wasn't announced.
        var next = debouncer.nextDeadline ?? (debouncer.current == nil ? nil : now + 30)
        // News can arrive before the state it is about, notably for an app that has only just
        // begun using audio, so look once more after it settles.
        if isEvent { next = min(next ?? .infinity, now + 1) }
        guard let next else { return }
        let timer = DispatchWorkItem { [weak self] in self?.evaluate() }
        settleTimer = timer
        queue.asyncAfter(deadline: .now() + max(0.01, next - now), execute: timer)
    }

    private func announce(_ name: String?) {
        DispatchQueue.main.async { self.onCallChange?(name) }
    }

    // MARK: Who is it?

    private static func appName(of process: AudioObjectID) -> String? {
        guard let pid = process.read(kAudioProcessPropertyPID, initial: pid_t(0)), pid > 0,
              let executable = executable(of: pid) else { return nil }
        if let id = process.string(kAudioProcessPropertyBundleID), CaptureCallApps.isIgnored(bundleID: id) { return nil }

        // A web view's audio runs in a system service shared by name only; ask macOS which app
        // it is working for, so a call in another WebKit browser isn't put down to Safari.
        if let service = CaptureCallApps.systemServiceApp(executable: executable) {
            if service == "FaceTime" { return service }
            guard let owner = responsiblePID(for: pid), owner != pid, let path = Self.executable(of: owner) else { return service }
            return appName(executable: path)
        }
        return appName(executable: executable)
    }

    private static func appName(executable: String) -> String? {
        guard !CaptureCallApps.isSystemService(executable: executable),
              let path = CaptureCallApps.appPath(executable: executable) else { return nil }
        if let id = Bundle(path: path)?.bundleIdentifier, CaptureCallApps.isIgnored(bundleID: id) { return nil }
        let name = FileManager.default.displayName(atPath: path)
        // Zoom's bundle is called "zoom.us".
        if name.hasPrefix("zoom.us") { return "Zoom" }
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    private static func executable(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }

    /// The lookup macOS itself uses for privacy prompts. Not in a public header, so it is
    /// found at run time and its absence only costs the exact name.
    private static func responsiblePID(for pid: pid_t) -> pid_t? {
        typealias Lookup = @convention(c) (pid_t) -> pid_t
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        let owner = unsafeBitCast(symbol, to: Lookup.self)(pid)
        return owner > 0 ? owner : nil
    }
}
