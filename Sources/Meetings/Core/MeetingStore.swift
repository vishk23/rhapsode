import Foundation

/// Meetings on disk: `<base>/Meetings/<uuid>/meeting.json` next to that meeting's audio.
///
/// Every write replaces the file in one step, so a crash leaves the old or the new
/// version, never half of one. All disk work happens on one background queue.
final class MeetingStore: @unchecked Sendable {
    static let fileName = "meeting.json"

    let directory: URL
    private let queue = DispatchQueue(label: "com.vishk23.rhapsode.meeting-store", qos: .utility)
    /// Everything below is only touched on `queue`.
    private var pending: [UUID: Meeting] = [:]
    private var scheduled: Set<UUID> = []
    /// Folders whose `meeting.json` could not be read. It is set aside before any write.
    private var unreadable: Set<UUID> = []
    private var removed: Set<UUID> = []
    private var writeError: Error?

    init(baseDirectory: URL) {
        directory = baseDirectory.appendingPathComponent("Meetings", isDirectory: true)
    }

    func folder(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    // MARK: Loading

    /// Newest first. A folder with an unreadable file still yields a meeting, so its audio
    /// can be found and processed again.
    func loadAll() -> [Meeting] {
        queue.sync {
            let folders = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? []
            return folders.compactMap { folder in
                guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
                return load(id, in: folder)
            }
            .sorted { $0.createdAt > $1.createdAt }
        }
    }

    private func load(_ id: UUID, in folder: URL) -> Meeting? {
        let data = try? Data(contentsOf: folder.appendingPathComponent(Self.fileName))
        if let data, var meeting = try? JSONDecoder.meetings.decode(Meeting.self, from: data) {
            // The folder is what every path is built from.
            meeting.id = id
            return meeting
        }
        let mic = Self.audioFile(.mic, in: folder)
        let system = Self.audioFile(.system, in: folder)
        guard data != nil || mic != nil || system != nil else { return nil }
        unreadable.insert(id)

        // The JSON may be fine but from another version of the app: keep what the user wrote.
        let fields = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date()
        return Meeting(
            id: id, title: fields?["title"] as? String ?? "Recovered meeting", createdAt: created,
            status: .failed(
                mic == nil && system == nil
                    ? "This meeting's file is damaged and no audio was found. The file has been kept."
                    : "This meeting's details could not be read, but its audio is safe. Try again to rebuild it."),
            userNotes: fields?["userNotes"] as? String ?? "", notes: fields?["notes"] as? String ?? "",
            notesEditedByUser: fields?["notesEditedByUser"] as? Bool ?? false,
            micAudioFile: mic, systemAudioFile: system)
    }

    /// The recorder's file, or the compressed one that replaced it.
    static func audioFile(_ track: MeetingTrack, in folder: URL) -> String? {
        ["\(track.rawValue).caf", "\(track.rawValue).m4a"].first {
            let size = try? folder.appendingPathComponent($0).resourceValues(forKeys: [.fileSizeKey]).fileSize
            return (size ?? 0) > 0
        }
    }

    /// Every recording in the meeting's folder, whatever `meeting.json` says.
    func audioFiles(of id: UUID) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder(for: id).path)) ?? []
        return [MeetingTrack.mic, .system].flatMap { track in
            ["\(track.rawValue).caf", "\(track.rawValue).m4a"].filter(names.contains)
        }
    }

    // MARK: Saving

    /// Creates the folder and the first `meeting.json` before any audio is recorded.
    func create(_ meeting: Meeting) throws -> URL {
        try queue.sync {
            let folder = folder(for: meeting.id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try write(meeting)
            return folder
        }
    }

    /// Saves soon. Repeated calls while the user types become one write.
    func save(_ meeting: Meeting, after delay: TimeInterval = 0) {
        queue.async { [self] in
            guard !removed.contains(meeting.id) else { return }
            pending[meeting.id] = meeting
            guard delay > 0 else { return writePending(meeting.id) }
            guard scheduled.insert(meeting.id).inserted else { return }
            queue.asyncAfter(deadline: .now() + delay) { [self] in
                scheduled.remove(meeting.id)
                writePending(meeting.id)
            }
        }
    }

    /// Returns once everything is on disk. For quitting, and before audio is deleted.
    @discardableResult
    func flush() -> Bool {
        queue.sync {
            writeError = nil
            for id in Array(pending.keys) { writePending(id) }
            return writeError == nil
        }
    }

    private func writePending(_ id: UUID) {
        guard let meeting = pending[id] else { return }
        do {
            try write(meeting)
            pending[id] = nil
        } catch {
            // Stays pending, so the next save or flush tries again (a full disk, say).
            writeError = error
            NSLog("Meeting %@ could not be saved: %@", id.uuidString, error.localizedDescription)
        }
    }

    private func write(_ meeting: Meeting) throws {
        let file = folder(for: meeting.id).appendingPathComponent(Self.fileName)
        if unreadable.contains(meeting.id) {
            if FileManager.default.fileExists(atPath: file.path) {
                let kept = "meeting-unreadable-\(Int(Date().timeIntervalSince1970)).json"
                try FileManager.default.copyItem(
                    at: file, to: file.deletingLastPathComponent().appendingPathComponent(kept))
            }
            unreadable.remove(meeting.id)
        }
        try JSONEncoder.meetings.encode(meeting).write(to: file, options: .atomic)
    }

    // MARK: Deleting

    /// Moves the whole folder to the Trash, where the user can still get it back.
    func moveToTrash(_ id: UUID) throws {
        try queue.sync {
            // Written first so what lands in the Trash is complete.
            writePending(id)
            try FileManager.default.trashItem(at: folder(for: id), resultingItemURL: nil)
            pending[id] = nil
            removed.insert(id)
        }
    }

    // MARK: The recording in progress

    /// Exists while a meeting is being recorded and nobody has asked for that to stop. If it
    /// is there at launch, the app died in the middle of the meeting.
    struct RecordingMarker: Codable, Equatable {
        var id: UUID
        /// How often this meeting has been picked up again.
        var resumes = 0
        /// Whether it should end when the call does.
        var endsWithCall = false
    }

    var markerFile: URL { directory.appendingPathComponent(".recording") }

    func markRecording(_ marker: RecordingMarker) {
        try? JSONEncoder().encode(marker).write(to: markerFile, options: .atomic)
    }

    /// Doesn't wait for other disk work: it also runs while the app is being told to quit.
    func clearRecordingMarker() { try? FileManager.default.removeItem(at: markerFile) }

    func recordingMarker() -> RecordingMarker? {
        (try? Data(contentsOf: markerFile)).flatMap { try? JSONDecoder().decode(RecordingMarker.self, from: $0) }
    }

    /// When audio last reached this meeting's files.
    func lastAudio(of id: UUID) -> Date? {
        audioFiles(of: id).compactMap {
            let path = folder(for: id).appendingPathComponent($0).path
            return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }.max()
    }

    // MARK: Interrupted processing

    /// How often processing this meeting has started without finishing. Something in the
    /// audio that crashes the app must not crash it again at every launch.
    func beginAttempt(_ id: UUID) -> Int {
        queue.sync {
            let count = attemptsOnDisk(id) + 1
            try? Data("\(count)".utf8).write(to: attemptsFile(id), options: .atomic)
            return count
        }
    }

    func endAttempt(_ id: UUID) {
        queue.sync { try? FileManager.default.removeItem(at: attemptsFile(id)) }
    }

    func unfinishedAttempts(_ id: UUID) -> Int { queue.sync { attemptsOnDisk(id) } }

    private func attemptsFile(_ id: UUID) -> URL { folder(for: id).appendingPathComponent("attempts") }

    private func attemptsOnDisk(_ id: UUID) -> Int {
        (try? String(contentsOf: attemptsFile(id), encoding: .utf8)).flatMap(Int.init) ?? 0
    }
}

extension JSONEncoder {
    static var meetings: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var meetings: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
