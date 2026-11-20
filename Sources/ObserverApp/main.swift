import AppKit
import Foundation
import ObserverAgent
import ObserverCapture
import ObserverCore
import ObserverUI
import SwiftUI

// Entry point. `--self-test` runs a headless capture check and exits;
// `--resource-check --out FILE` writes where the bundled LLM and review prompts were found
// (to verify the resource bundle inside the signed .app) and exits;
// `--diarization-check --audio FILE --out FILE` diarizes a file with the local
// models (to verify Core ML diarization inside the bundle) and exits;
// `--render-snapshots DIR [--renderer hosting|image]` renders the main views
// off-screen with sample data to PNG files and exits; otherwise the menu bar
// app starts. No mode requests a permission at launch: the menu
// bar app asks only when the user starts a recording, and the self-test asks
// only when run without --no-prompt.
if let options = SelfTestOptions.parse(CommandLine.arguments) {
    SelfTest.run(options)
} else if let index = CommandLine.arguments.firstIndex(of: "--resource-check") {
    exit(ResourceCheck.run(arguments: Array(CommandLine.arguments[(index + 1)...])))
} else if let index = CommandLine.arguments.firstIndex(of: "--diarization-check") {
    exit(await DiarizationCheck.run(arguments: Array(CommandLine.arguments[(index + 1)...])))
} else if let index = CommandLine.arguments.firstIndex(of: "--render-snapshots") {
    SnapshotCommand.run(arguments: Array(CommandLine.arguments[(index + 1)...]))
} else {
    ObserverMenuBarApp.main()
}

/// Headless rendering of the UI for review without clicking (see ``SnapshotRenderer``).
enum SnapshotCommand {
    @MainActor
    static func run(arguments: [String]) -> Never {
        guard let first = arguments.first, !first.hasPrefix("--") else {
            FileHandle.standardError.write(Data("usage: Observer --render-snapshots DIR [--renderer hosting|image]\n".utf8))
            exit(2)
        }
        var engine = SnapshotRenderer.Engine.hosting
        if let index = arguments.firstIndex(of: "--renderer"), index + 1 < arguments.count {
            guard let parsed = SnapshotRenderer.Engine(rawValue: arguments[index + 1]) else {
                FileHandle.standardError.write(Data("--renderer must be hosting or image\n".utf8))
                exit(2)
            }
            engine = parsed
        }
        let directory = URL(fileURLWithPath: expandTilde(first), isDirectory: true)
        let app = NSApplication.shared
        // No Dock icon, no menu bar item, no activation: everything is drawn off-screen.
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do {
                let files = try await SnapshotRenderer.run(directory: directory, engine: engine)
                print(files.map { directory.appending(path: $0).path }.joined(separator: "\n"))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("snapshot rendering failed: \(error)\n".utf8))
                exit(1)
            }
        }
        app.run()
        exit(0)
    }
}

/// Headless check that the package resources load from inside the app bundle.
enum ResourceCheck {
    static func run(arguments: [String]) -> Int32 {
        var report: [String: String] = ["bundle": Bundle.main.bundlePath]
        var code: Int32 = 0
        do {
            let prompts = try PromptLibrary.load()
            report["promptsDirectory"] = prompts.directory.path
            report["meetingSystemPromptCharacters"] = String(prompts.system(.meeting).count)
            report["schemaBytes"] = String(prompts.schema.count)
            let review = try ReviewPrompts.load()
            report["reviewPromptsDirectory"] = review.directory.path
            report["settleSystemPromptCharacters"] = String(review.text(.settleSystem).count)
        } catch {
            report["error"] = "\(error)"
            code = 1
        }
        let text = report.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n") + "\n"
        if let outIndex = arguments.firstIndex(of: "--out"), outIndex + 1 < arguments.count {
            do {
                try writeAtomically(Data(text.utf8), to: URL(fileURLWithPath: arguments[outIndex + 1]))
            } catch {
                FileHandle.standardError.write(Data("cannot write \(arguments[outIndex + 1]): \(error)\n".utf8))
                return 2
            }
        } else {
            print(text, terminator: "")
        }
        return code
    }
}
