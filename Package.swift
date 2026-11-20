// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Observer",
    // A single-machine tool: only the current macOS is supported.
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "ObserverCore", targets: ["ObserverCore"]),
        .library(name: "ObserverCapture", targets: ["ObserverCapture"]),
        .library(name: "ObserverAgent", targets: ["ObserverAgent"]),
        .executable(name: "observer", targets: ["observer"]),
        .executable(name: "ObserverApp", targets: ["ObserverApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.0"),
        // Speaker diarization (Apache-2.0). Exact pin: FluidAudio's API changes between
        // minor releases. The "Diarizer" trait leaves out the TTS subsystem and the
        // prebuilt NeMo text-normalisation xcframework (a Rust static library).
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.4", traits: ["Diarizer"]),
    ],
    targets: [
        .target(
            name: "ObserverCore",
            // Copies of eval/llm/prompts and eval/llm/schema.json (a test keeps them identical).
            // scripts/build-app.sh puts the resource bundle in Observer.app/Contents/Resources.
            resources: [.copy("Resources/llm")]
        ),
        .target(
            name: "ObserverCapture",
            dependencies: ["ObserverCore"]
        ),
        // The FluidAudio-backed SpeakerDiarizing implementation and its model store.
        // Everything that does not need FluidAudio (ranges, voice prints, the
        // pipeline step and speaker naming) lives in ObserverCore.
        .target(
            name: "ObserverDiarization",
            dependencies: ["ObserverCore", .product(name: "FluidAudio", package: "FluidAudio")]
        ),
        // The chat agent: the configured chat model as a FoundationModels language
        // model (a system framework, so no package dependency), the transcript
        // reviewer and the review chat. Their prompts are in Resources/review;
        // scripts/build-app.sh puts the resource bundle in Observer.app/Contents/Resources.
        .target(
            name: "ObserverAgent",
            dependencies: ["ObserverCore"],
            resources: [.copy("Resources/review")]
        ),
        .executableTarget(
            name: "observer",
            dependencies: [
                "ObserverCore",
                "ObserverDiarization",
                "ObserverAgent",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        // The menu bar app's view models, views and headless snapshot renderer.
        // A library so the logic can be unit-tested; ObserverApp is only the entry point.
        .target(
            name: "ObserverUI",
            dependencies: ["ObserverCore", "ObserverCapture", "ObserverDiarization", "ObserverAgent"]
        ),
        .executableTarget(
            name: "ObserverApp",
            dependencies: ["ObserverCore", "ObserverCapture", "ObserverDiarization", "ObserverUI", "ObserverAgent"]
        ),
        // The review evaluation (eval/review/README.md): synthetic transcripts, a fake
        // gbrain and the real chat model. Not part of the app or the CLI.
        .executableTarget(
            name: "review-eval",
            dependencies: ["ObserverAgent", "ObserverCore"],
            path: "eval/review/Sources"
        ),
        .testTarget(
            name: "ObserverCoreTests",
            dependencies: ["ObserverCore"]
        ),
        .testTarget(
            name: "ObserverAgentTests",
            dependencies: ["ObserverAgent", "ObserverCore"]
        ),
        .testTarget(
            name: "ObserverDiarizationTests",
            dependencies: ["ObserverDiarization", "ObserverCore"]
        ),
        .testTarget(
            name: "ObserverUITests",
            dependencies: ["ObserverUI", "ObserverCore"]
        ),
        .testTarget(
            name: "ObserverCaptureTests",
            dependencies: ["ObserverCapture", "ObserverCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
