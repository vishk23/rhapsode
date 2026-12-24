// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "VoiceBank",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "MeetingKit", path: "Sources/Meetings/Core"),
        .testTarget(name: "MeetingKitTests", dependencies: ["MeetingKit"], path: "Tests/MeetingKitTests"),
        .target(name: "VoiceBank", path: "Sources/VoiceBank"),
        .testTarget(
            name: "VoiceBankTests",
            dependencies: ["VoiceBank"],
            path: "Tests/VoiceBankTests"
        ),
        .target(name: "Transcription", path: "Sources/Transcription"),
        .testTarget(
            name: "TranscriptionTests",
            dependencies: ["Transcription"],
            path: "Tests/TranscriptionTests"
        ),
        .executableTarget(name: "replay", dependencies: ["Transcription"], path: "Tools/replay"),
        .executableTarget(name: "corpus-eval", dependencies: ["Transcription"], path: "Tools/corpus-eval"),
        .target(name: "ShortcutCore", path: "Sources/ShortcutCore"),
        .testTarget(
            name: "ShortcutCoreTests",
            dependencies: ["ShortcutCore"],
            path: "Tests/ShortcutCoreTests"
        ),
        .target(name: "DictationModeKit", path: "Sources/DictationModes"),
        .testTarget(
            name: "DictationModeKitTests",
            dependencies: ["DictationModeKit"],
            path: "Tests/DictationModeKitTests"
        ),
    ]
)
