import AppKit
import ObserverCore
import ObserverUI
import SwiftUI

/// The menu bar app: the panel, the Settings window, the "Save Image" dialog
/// and one window per opened session.
struct ObserverMenuBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let runtime = AppRuntime.shared

    var body: some Scene {
        MenuBarExtra {
            MenuPanel(app: runtime.model) { NSApplication.shared.terminate(nil) }
        } label: {
            MenuBarLabel(app: runtime.model)
        }
        .menuBarExtraStyle(.window)

        Window("Observer Settings", id: SettingsView.windowID) {
            SettingsView(model: runtime.settings)
        }
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.suppressed)

        Window("Save Image", id: ImageCaptureView.windowID) {
            ImageCaptureView(model: runtime.model.clipboard.imageCapture)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        WindowGroup("Session", for: SessionRef.self) { $ref in
            SessionWindowHost(app: runtime.model, ref: ref)
        }
        .defaultSize(width: 760, height: 720)
        .defaultLaunchBehavior(.suppressed)
    }
}

/// The single app model of the running process.
@MainActor
final class AppRuntime {
    static let shared = AppRuntime()

    let model: AppModel
    let settings: SettingsModel

    private init() {
        model = AppModel(paths: ObserverPaths.fromEnvironment(), services: .live(paths: ObserverPaths.fromEnvironment()))
        settings = SettingsModel(app: model)
    }
}

/// Launch-time recovery, the review clock after wake, and a clean stop on
/// Quit, logout and SIGTERM/SIGINT. Nothing here requests a permission.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var signalSources: [any DispatchSourceSignal] = []
    private var wakeObserver: (any NSObjectProtocol)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            installSignalHandlers()
            AppRuntime.shared.model.launch()
            // A deadline may have passed while the Mac slept.
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { AppRuntime.shared.model.refreshReviewClock() }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { AppRuntime.shared.model.shutdown() }
        return .terminateNow
    }

    /// SIGTERM and SIGINT stop an active recording (writing complete files) and exit 0.
    /// Processing in progress resumes at the next launch.
    @MainActor
    private func installSignalHandlers() {
        for signalNumber in [SIGTERM, SIGINT] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated { AppRuntime.shared.model.shutdown() }
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }
}
