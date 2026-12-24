// swift-tools-version:6.2
import PackageDescription

// Local speech engines, built as one static library that the app's flat
// `swiftc` build links (see Makefile). The app imports only `LocalSpeech`,
// never FluidAudio.
let package = Package(
    name: "LocalSpeech",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "LocalSpeech", type: .static, targets: ["LocalSpeech"])
    ],
    dependencies: [
        // Traits drop TTS and the prebuilt NeMo binary; Diarizer is kept for later.
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            exact: "0.18.8",
            traits: ["Diarizer"]
        )
    ],
    targets: [
        .target(
            name: "LocalSpeech",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")]
        )
    ]
)
