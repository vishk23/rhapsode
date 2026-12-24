import Foundation

/// Decides when call audio has been so silent that macOS may be withholding it. Without
/// permission a tap still runs, but every sample is exactly zero. A quiet Mac sounds the same,
/// so this only says when to check; any sound at all settles it for the rest of the recording.
struct CaptureSilenceJudge {
    static let limit: TimeInterval = 15

    private(set) var isSettled = false
    private var silence: TimeInterval = 0

    mutating func heard(_ samples: [Float]) {
        if !isSettled, samples.contains(where: { $0 != 0 }) { isSettled = true }
    }

    mutating func settle() { isSettled = true }

    /// True each time another `limit` seconds pass without a sound.
    mutating func shouldCheck(afterSilence seconds: TimeInterval) -> Bool {
        guard !isSettled else { return false }
        silence += seconds
        guard silence >= Self.limit else { return false }
        silence = 0
        return true
    }
}

enum CaptureLevel {
    /// Loudness as 0...1, where ordinary speech lands around the middle.
    static func meter(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let power = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        let decibels = 10 * log10(max(power, 1e-10))
        return max(0, min(1, (decibels + 60) / 50))
    }
}

/// Turns "which apps have the microphone open right now" into calls starting and ending.
struct CaptureCallDebouncer {
    /// Long enough to skip voice messages and mic checks.
    static let startDelay: TimeInterval = 5
    /// Some apps let go of the microphone while muted.
    static let endDelay: TimeInterval = 10

    private(set) var current: String?
    private var activeSince: [String: TimeInterval] = [:]
    private var quietSince: TimeInterval?

    /// Returns true when `current` changed. Call again at `nextDeadline` even if nothing happens.
    mutating func update(activeApps: Set<String>, now: TimeInterval) -> Bool {
        activeSince = activeSince.filter { activeApps.contains($0.key) }
        for app in activeApps where activeSince[app] == nil { activeSince[app] = now }

        let previous = current
        if let app = current {
            if activeApps.contains(app) {
                quietSince = nil
            } else if let since = quietSince {
                if now - since >= Self.endDelay { current = nil }
            } else {
                quietSince = now
            }
        }
        if current == nil {
            quietSince = nil
            // Longest-running first; by name when they tie, so the answer is stable.
            current = activeSince.filter { now - $0.value >= Self.startDelay }
                .min { ($0.value, $0.key) < ($1.value, $1.key) }?.key
        }
        return current != previous
    }

    var nextDeadline: TimeInterval? {
        if current != nil { return quietSince.map { $0 + Self.endDelay } }
        return activeSince.values.min().map { $0 + Self.startDelay }
    }
}

/// Decides which app, if any, a process using the microphone stands for.
enum CaptureCallApps {
    /// Dictation tools, recorders and other note takers: using the microphone is their job,
    /// not a sign of a call.
    private static let ignored = [
        "com.vishk23.rhapsode",
        "com.apple.voicememos", "com.apple.quicktimeplayerx", "com.apple.garageband", "com.apple.logic",
        "com.apple.finalcut", "com.apple.imovie", "com.apple.siri", "com.apple.photobooth",
        "com.granola.", "com.electron.wispr-flow", "com.superduper.superwhisper", "com.goodsnooze.macwhisper",
        "com.prakashjoshipax.voiceink", "com.openwhispr", "com.zachlatta.freeflow", "com.muesli.", "com.aqua",
        "com.obsproject.", "org.audacityteam.", "com.loom.", "com.descript.", "com.screenstudio",
        "pl.maketheweb.cleanshotx", "com.telestream.screenflow", "com.techsmith.camtasia",
        "com.adobe.audition", "com.ableton.", "com.rogueamoeba.", "com.krisp.", "ai.krisp.",
    ]

    /// Speech and capture services belong to macOS, not to a call.
    static func isIgnored(bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return ignored.contains { id.hasPrefix($0) }
    }

    /// The outermost app bundle in an executable's path, so a helper buried in
    /// `Google Chrome.app` counts as Chrome. Nil for command-line tools.
    static func appPath(executable: String) -> String? {
        var path = ""
        for part in executable.split(separator: "/") {
            path += "/" + part
            if part.hasSuffix(".app") { return path }
        }
        return nil
    }

    /// Apple's own apps with a call hand the audio to a background service.
    static func systemServiceApp(executable: String) -> String? {
        if executable.hasSuffix("/avconferenced") { return "FaceTime" }
        if executable.contains("/WebKit.framework/") || executable.contains("/com.apple.WebKit.") { return "Safari" }
        return nil
    }

    /// Everything else macOS runs from its own folders: Siri, dictation, Control Center.
    static func isSystemService(executable: String) -> Bool {
        let systemFolders = ["/System/Library/", "/usr/", "/Library/Apple/"]
        return systemFolders.contains { executable.hasPrefix($0) }
    }
}
