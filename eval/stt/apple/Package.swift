// swift-tools-version: 6.4
// Evaluation-only transcriber for Apple's Speech framework (on-device only).
// Build it on its own, never from the repository root:
//   swift build -c release --package-path eval/stt/apple --scratch-path eval/stt/apple/.build
import PackageDescription

let package = Package(
    name: "AppleSTTEval",
    platforms: [.macOS(.v27)],
    targets: [
        .executableTarget(
            name: "apple-stt",
            path: "Sources/apple-stt",
            exclude: ["Info.plist"],
            // Embeds Info.plist (bundle id + NSSpeechRecognitionUsageDescription) so that
            // TCC can attribute an SFSpeechRecognizer authorization request to this tool.
            linkerSettings: [.unsafeFlags([
                "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                "-Xlinker", "Sources/apple-stt/Info.plist",
            ])]
        ),
    ],
    swiftLanguageModes: [.v5]
)
