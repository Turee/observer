import Foundation
import ObserverCore

/// The result of one health check, as the Settings window lists it.
public struct HealthCheck: Identifiable, Equatable, Sendable {
    public enum Status: String, Sendable {
        case running, ok, info, warning, failed
    }

    public var id: HealthChecker.CheckID
    public var title: String
    public var status: Status
    public var detail: String

    public init(id: HealthChecker.CheckID, title: String, status: Status, detail: String) {
        self.id = id
        self.title = title
        self.status = status
        self.detail = detail
    }
}

/// What the app last learned about system-audio access from a real recording
/// (macOS has no API that reports it without capturing).
public enum SystemAudioObservation: String, Codable, Sendable {
    case none, permitted, probablyNotPermitted
}

/// The `observer doctor` checks, for the app's health panel.
///
/// Endpoint checks send `GET <baseURL>/models` to the configured URLs only, with
/// the key read from its key file at that moment; the key never appears in a
/// result. Nothing here prompts for a permission: the microphone check only
/// reads the status the caller passes in.
public struct HealthChecker: Sendable {
    public enum CheckID: String, CaseIterable, Sendable {
        case config, speechToText, llm, gbrain, diarization, prompts, microphone, systemAudio
    }

    public var transport: any HTTPTransport
    public var timeout: TimeInterval
    /// The knowledge base whose connections are checked (``BrainBackend/check(_:timeout:)``, with
    /// ``BrainConnectionCheck/defaultTimeout``); profiles are checked concurrently.
    public var brain: any BrainBackend
    /// Whether the diarization models are installed, and where they are expected.
    public var diarizationModels: @Sendable (ObserverConfig, ObserverPaths) -> (installed: Bool, location: String)
    /// Loads the bundled prompts; returns their directory.
    public var prompts: @Sendable () throws -> String

    public init(
        transport: any HTTPTransport, timeout: TimeInterval = 3,
        brain: any BrainBackend,
        diarizationModels: @escaping @Sendable (ObserverConfig, ObserverPaths) -> (installed: Bool, location: String),
        prompts: @escaping @Sendable () throws -> String
    ) {
        self.transport = transport
        self.timeout = timeout
        self.brain = brain
        self.diarizationModels = diarizationModels
        self.prompts = prompts
    }

    /// Checks one profile's knowledge base connection.
    public func brainConnection(_ profile: Profile) async -> BrainConnectionCheck {
        await brain.check(profile, timeout: BrainConnectionCheck.defaultTimeout)
    }

    /// The title shown while a check is running.
    public static func title(_ id: CheckID) -> String {
        switch id {
        case .config: "Configuration"
        case .speechToText: "Speech-to-text server"
        case .llm: "LLM gateway"
        case .gbrain: "gbrain servers"
        case .diarization: "Speaker diarization models"
        case .prompts: "Summary prompts"
        case .microphone: "Microphone permission"
        case .systemAudio: "System audio"
        }
    }

    /// Runs one check.
    public func run(
        _ id: CheckID, config: ObserverConfig, paths: ObserverPaths, microphone: MicrophoneStatus,
        systemAudio: SystemAudioObservation
    ) async -> HealthCheck {
        let title = Self.title(id)
        func result(_ status: HealthCheck.Status, _ detail: String) -> HealthCheck {
            HealthCheck(id: id, title: title, status: status, detail: detail)
        }
        switch id {
        case .config:
            let issues = config.validate(paths: paths)
            return issues.isEmpty
                ? result(.ok, "\(config.profiles.count) profile(s); data in \(paths.root.path)")
                : result(.failed, issues.joined(separator: "; "))
        case .speechToText:
            return await endpoint(title: title, id: id, baseURL: config.stt.baseURL, keyFile: config.stt.apiKeyFile)
        case .llm:
            return await endpoint(title: title, id: id, baseURL: config.llm.baseURL, keyFile: config.llm.apiKeyFile)
        case .gbrain:
            // Each profile has its own server: check them concurrently, report in profile order.
            let checks = await withTaskGroup(of: (Int, BrainConnectionCheck).self) { group in
                for (index, profile) in config.profiles.enumerated() {
                    group.addTask { (index, await brainConnection(profile)) }
                }
                var results: [(Int, BrainConnectionCheck)] = []
                for await result in group { results.append(result) }
                return results.sorted { $0.0 < $1.0 }.map(\.1)
            }
            return Self.gbrainResult(checks, config: config)
        case .diarization:
            guard config.diarization.enabled else { return result(.info, "Off: the other side is labelled \"Muut\"") }
            let models = diarizationModels(config, paths)
            if models.installed { return result(.ok, "Installed in \(models.location)") }
            return result(
                .info,
                config.diarization.autoDownload
                    ? "Not installed yet: downloaded once (about 21 MB) when the first meeting is processed"
                    : "Not installed, and automatic download is off: run `observer speakers models --download`")
        case .prompts:
            do {
                return result(.ok, try prompts())
            } catch {
                return result(.failed, "\(error)")
            }
        case .microphone:
            switch microphone {
            case .granted: return result(.ok, "Allowed")
            case .notDetermined: return result(.info, "Not asked yet: Observer asks when you start the first recording")
            case .denied:
                return result(.failed, "Denied: allow Observer in System Settings › Privacy & Security › Microphone")
            }
        case .systemAudio:
            switch systemAudio {
            case .permitted: return result(.ok, "The last recording captured system audio")
            case .probablyNotPermitted:
                return result(
                    .warning,
                    "The last recording's system track was silent: nothing was playing, or Observer is not allowed under Privacy & Security › Screen & System Audio Recording")
            case .none:
                return result(.info, "macOS reports this only through a recording; Observer checks the first one")
            }
        }
    }

    /// One health row for every profile's connection: failed when a configured
    /// server does not work, info when the active profile is not connected.
    static func gbrainResult(_ checks: [BrainConnectionCheck], config: ObserverConfig) -> HealthCheck {
        let lines = checks.map { check in
            "\(config.profile(check.profile)?.name ?? check.profile.rawValue): \(check.summary)"
        }
        let broken = checks.contains {
            switch $0.outcome {
            case .failed, .limited: true
            case .connected, .notConfigured: false
            }
        }
        let activeConnected = checks.first { $0.profile == config.activeProfileID }?.outcome == .connected
        let status: HealthCheck.Status = broken ? .failed : (activeConnected ? .ok : .info)
        return HealthCheck(
            id: .gbrain, title: title(.gbrain), status: status,
            detail: lines.isEmpty ? "No profiles" : lines.joined(separator: "\n"))
    }

    private func endpoint(title: String, id: CheckID, baseURL: String, keyFile: String?) async -> HealthCheck {
        func result(_ status: HealthCheck.Status, _ detail: String) -> HealthCheck {
            HealthCheck(id: id, title: title, status: status, detail: detail)
        }
        guard let base = URL(string: baseURL), base.scheme != nil, base.host() != nil else {
            return result(.failed, "Invalid URL \(baseURL)")
        }
        var request = URLRequest(url: base.appending(path: "models"), timeoutInterval: timeout)
        if let keyFile {
            do {
                request.setValue("Bearer \(try KeyFile.read(keyFile))", forHTTPHeaderField: "Authorization")
            } catch {
                return result(.failed, "\(error)")
            }
        }
        let started = Date()
        do {
            let (_, response) = try await transport.send(request)
            let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
            let ok = (200..<300).contains(response.statusCode)
            return result(ok ? .ok : .failed, "\(baseURL) answered HTTP \(response.statusCode) in \(milliseconds) ms")
        } catch {
            var detail = "\(baseURL) is not reachable (\(Self.describe(error)))"
            if (error as? URLError)?.code == .notConnectedToInternet {
                detail += ". If the host is on your local network, allow Observer under Privacy & Security › Local Network"
            }
            return result(.failed, detail)
        }
    }

    static func describe(_ error: any Error) -> String {
        if let error = error as? URLError { return error.localizedDescription }
        if let error = error as? ModelClientError { return error.description }
        return "\(error)"
    }
}
