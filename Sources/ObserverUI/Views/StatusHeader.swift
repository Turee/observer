import ObserverCore
import SwiftUI

/// The top of the panel: what Observer is doing right now, and the Start/Stop button.
struct StatusHeader: View {
    @Bindable var app: AppModel

    private var recording: RecordingModel { app.recording }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                StateBadge(state: app.menuBarState)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline).font(.headline)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                }
                Spacer(minLength: 8)
                if recording.isRecording {
                    Text(Formatting.clock(recording.elapsed))
                        .font(.system(.title3, design: .rounded).monospacedDigit().weight(.medium))
                        .foregroundStyle(.red)
                }
            }
            if recording.isRecording {
                VStack(spacing: 5) {
                    LevelMeter(label: "Mic", peak: recording.levels.micPeak, dimmed: recording.withoutMicrophone)
                    LevelMeter(label: "System", peak: recording.levels.systemPeak)
                }
                if recording.withoutMicrophone {
                    Hint(symbol: "mic.slash", text: "Recording without the microphone")
                }
                if recording.systemAudioQuiet {
                    Hint(symbol: "speaker.slash", text: "No system audio yet: nothing is playing, or system audio recording is not allowed")
                }
            } else if let progress = app.queue.current {
                ProgressBar(fraction: progress.fraction)
            }
            TextField("Meeting title (optional)", text: Bindable(app.recording).title)
                .textFieldStyle(.roundedBorder)
                .disabled(recording.phase == .stopping)
            startStopButton
        }
    }

    @ViewBuilder private var startStopButton: some View {
        if recording.isRecording || recording.phase == .stopping {
            Button(role: .destructive) {
                recording.stop()
            } label: {
                Label("Stop recording", systemImage: "stop.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            .keyboardShortcut(".", modifiers: .command)
            .disabled(recording.phase == .stopping)
        } else {
            Button {
                Task { await recording.start() }
            } label: {
                Label("Start recording", systemImage: "record.circle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut("r", modifiers: .command)
            .disabled(recording.phase != .idle)
        }
    }

    private var headline: String {
        switch recording.phase {
        case .requestingPermission: return "Waiting for microphone access…"
        case .starting: return "Starting…"
        case .recording: return "Recording"
        case .stopping: return "Saving recording…"
        case .idle: break
        }
        if let progress = app.queue.current {
            let image = app.sessions.first { $0.id == progress.job.session }?.hasImage ?? false
            return StageText.running(progress.stage, image: image, brain: app.brainName(for: progress.job.profile))
        }
        if app.needsAttention { return "Needs attention" }
        if !app.inputRequests.isEmpty { return "Questions about a transcript" }
        return "Ready to record"
    }

    private var detail: String? {
        if recording.isRecording {
            return "\(app.activeProfile?.name ?? app.config.activeProfileID.rawValue) · mic and system audio"
        }
        guard recording.phase == .idle else { return nil }
        if let progress = app.queue.current {
            let title = app.sessions.first { $0.id == progress.job.session }?.title ?? progress.job.session.rawValue
            let queued = app.queue.pending.count
            return title + (queued > 0 ? " · \(queued) more queued" : "")
        }
        if app.needsAttention {
            let failures = app.queue.failures.count
            if failures > 0 { return "\(failures) session\(failures == 1 ? "" : "s") could not be processed" }
        }
        if let first = app.inputRequests.first {
            let count = app.inputRequests.count
            guard count == 1 else { return "\(count) meetings need your answers in their review chat" }
            if let deadline = first.deadline {
                return "\(first.title) waits for your answers until \(Formatting.moment(deadline, now: app.services.now()))"
            }
            return "\(first.title) has open questions in its review chat"
        }
        return "Records your microphone and the meeting's system audio"
    }
}

/// The coloured circle at the start of the header.
struct StateBadge: View {
    let state: MenuBarState

    var body: some View {
        StateImage(state: state, glyphSize: 24)
            .font(.title2)
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(color)
            .frame(width: 28)
    }

    private var color: Color {
        switch state {
        case .idle: .secondary
        case .recording: .red
        case .processing: .accentColor
        case .attention: .orange
        case .input: .orange
        }
    }
}

/// A one-line explanatory hint with a symbol.
struct Hint: View {
    let symbol: String
    let text: String
    var color: Color = .secondary

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
        }
        .font(.caption)
        .foregroundStyle(color)
    }
}

/// A thin determinate (or indeterminate-looking) progress bar drawn with shapes.
struct ProgressBar: View {
    let fraction: Double?

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18))
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: proxy.size.width * min(1, max(0.04, fraction ?? 0.35)))
                    .opacity(fraction == nil ? 0.5 : 1)
            }
        }
        .frame(height: 5)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue(fraction.map { "\(Int($0 * 100)) percent" } ?? "in progress")
    }
}
