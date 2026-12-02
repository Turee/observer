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
        // The ports (SpeechTranscribing, ChatCompleting, BrainBackend and BrainEngine, InferenceProvider and
        // SpeechProvider, SpeakerDiarizing, TranscriptReviewing, TextRecognizing, ImageReading), the domain,
        // configuration, the session store, the pipeline, BrainEngines (the memory engine registry) and
        // ProviderRegistry (the inference provider registries). It names no adapter: those are the targets below.
        .target(
            name: "ObserverCore",
            // Copies of eval/llm/prompts and eval/llm/schema.json (a test keeps them identical).
            // scripts/build-app.sh puts the resource bundle in Observer.app/Contents/Resources.
            resources: [.copy("Resources/llm")]
        ),
        // The gbrain memory engine (a BrainEngine): its settings, the server client (OAuth client credentials, MCP over
        // HTTP), the page writer, search and the connection check.
        .target(
            name: "ObserverGbrain",
            dependencies: ["ObserverCore"]
        ),
        // The Cognee memory engine (a BrainEngine): its settings, the REST API client (one dataset per profile,
        // optional API key), the page writer, search and the connection check.
        .target(
            name: "ObserverCognee",
            dependencies: ["ObserverCore"]
        ),
        // The OpenAI-compatible inference providers (a ChatProvider and a SpeechProvider): the
        // speech-to-text and chat completion clients, the image reader, the chat model as a
        // FoundationModels language model (a system framework, so no package dependency) and
        // the endpoint check. It needs ObserverAgent only for the ChatProvider protocol.
        .target(
            name: "ObserverOpenAI",
            dependencies: ["ObserverCore", "ObserverAgent"]
        ),
        // The Apple Vision TextRecognizing implementation (a system framework, so no
        // package dependency): text recognition in a saved image, on this Mac.
        .target(
            name: "ObserverVision",
            dependencies: ["ObserverCore"]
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
        // The chat agent: the transcript reviewer and the review chat, generic over a
        // FoundationModels language model (a system framework, so no package dependency),
        // and ChatProvider with its registry ChatProviders.
        // Their prompts are in Resources/review; scripts/build-app.sh puts the resource
        // bundle in Observer.app/Contents/Resources.
        .target(
            name: "ObserverAgent",
            dependencies: ["ObserverCore"],
            resources: [.copy("Resources/review")]
        ),
        // The composition root: the registered memory engines (LiveBrain.swift) and inference providers
        // (LiveInference.swift), PipelineServices, reviewer and
        // review chat, wired from the adapters above. Only the CLI and the app's live
        // wiring use it; they reach the adapters only through it.
        .target(
            name: "ObserverLive",
            dependencies: [
                "ObserverCore", "ObserverGbrain", "ObserverCognee", "ObserverOpenAI", "ObserverVision", "ObserverDiarization", "ObserverAgent",
            ]
        ),
        .executableTarget(
            name: "observer",
            dependencies: [
                "ObserverCore",
                "ObserverDiarization",
                "ObserverAgent",
                "ObserverLive",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        // The menu bar app's view models, views and headless snapshot renderer.
        // A library so the logic can be unit-tested; ObserverApp is only the entry point.
        // Only its live wiring (Services/LiveServices.swift) imports the composition root.
        // MemberImportVisibility keeps the composition root's extension members (the
        // `live` factories) out of files that do not import it.
        .target(
            name: "ObserverUI",
            dependencies: ["ObserverCore", "ObserverCapture", "ObserverDiarization", "ObserverAgent", "ObserverLive"],
            swiftSettings: [.enableUpcomingFeature("MemberImportVisibility")]
        ),
        .executableTarget(
            name: "ObserverApp",
            dependencies: ["ObserverCore", "ObserverCapture", "ObserverDiarization", "ObserverUI", "ObserverAgent"]
        ),
        // The review evaluation (eval/review/README.md): synthetic transcripts, a fake
        // gbrain and the real chat model. Not part of the app or the CLI.
        .executableTarget(
            name: "review-eval",
            dependencies: ["ObserverAgent", "ObserverCore", "ObserverOpenAI"],
            path: "eval/review/Sources"
        ),
        // Fakes and fixtures the test targets share (TempRoot, StubTransport, the
        // pipeline fakes). Not part of the app or the CLI.
        .target(
            name: "ObserverTestSupport",
            dependencies: ["ObserverCore"],
            path: "Tests/ObserverTestSupport"
        ),
        // ScriptedTransport, the chat stream fake the agent and OpenAI tests share; apart
        // from ObserverTestSupport so the core and gbrain tests cannot reach ObserverOpenAI.
        .target(
            name: "ObserverOpenAITestSupport",
            dependencies: ["ObserverOpenAI"],
            path: "Tests/ObserverOpenAITestSupport"
        ),
        .testTarget(
            name: "ObserverCoreTests",
            dependencies: ["ObserverCore", "ObserverTestSupport"]
        ),
        .testTarget(
            name: "ObserverGbrainTests",
            dependencies: ["ObserverGbrain", "ObserverCore", "ObserverTestSupport"]
        ),
        .testTarget(
            name: "ObserverCogneeTests",
            dependencies: ["ObserverCognee", "ObserverCore", "ObserverTestSupport"]
        ),
        .testTarget(
            name: "ObserverOpenAITests",
            dependencies: ["ObserverOpenAI", "ObserverCore", "ObserverTestSupport", "ObserverOpenAITestSupport"]
        ),
        .testTarget(
            name: "ObserverAgentTests",
            dependencies: [
                "ObserverAgent", "ObserverCore", "ObserverOpenAI", "ObserverTestSupport", "ObserverOpenAITestSupport",
            ]
        ),
        .testTarget(
            name: "ObserverVisionTests",
            dependencies: ["ObserverVision", "ObserverCore", "ObserverTestSupport"]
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
