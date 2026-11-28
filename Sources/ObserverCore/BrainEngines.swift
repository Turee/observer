import Foundation

/// The memory engines this build includes, by kind, and the ``BrainBackend``
/// that sends each profile to the engine its ``Profile/brain`` names.
///
/// The composition root lists the engines (`LiveBrain` in ObserverLive); the
/// pipeline, the Settings window, the health checks and the CLI reach them
/// only through this registry. A profile whose kind is not registered is not
/// usable, but nothing fails hard: its pages wait (``BrainNotConnected``), its
/// check fails with ``unknownEngineMessage(_:)``, and its settings stay in
/// `config.json` as they are.
public struct BrainEngines: BrainBackend {
    /// The registered engines, in the order they are offered; the first is the default.
    public let all: [any BrainEngine]

    /// A registry of `engines`; an engine whose kind is already listed is ignored.
    public init(_ engines: [any BrainEngine]) {
        var seen = Set<String>()
        all = engines.filter { seen.insert($0.kind).inserted }
    }

    /// The kind a new profile gets: the first engine's, or ``BrainConnection/legacyKind`` when none is registered.
    public var defaultKind: String { all.first?.kind ?? BrainConnection.legacyKind }

    /// The engine registered for `kind`.
    public func engine(kind: String) -> (any BrainEngine)? { all.first { $0.kind == kind } }

    /// The engine a profile uses; nil when this build does not include it.
    public func engine(for profile: Profile) -> (any BrainEngine)? { engine(kind: profile.brain.kind) }

    /// True when the profile's engine is registered and all its required settings are set.
    public func isConnected(_ profile: Profile) -> Bool {
        engine(for: profile)?.isConnected(profile.brain) ?? false
    }

    /// What the user is told about a profile whose engine this build does not include.
    public func unknownEngineMessage(_ profile: Profile) -> String {
        let known = all.isEmpty ? "none" : all.map(\.kind).joined(separator: ", ")
        return "profile \(profile.id) uses the memory engine \"\(profile.brain.kind)\", which this build of "
            + "Observer does not include (it has: \(known)); its settings are kept, and its pages wait until "
            + "you switch it to another engine (observer profiles set \(profile.id) engine KIND)"
    }

    /// The keys `observer profiles set` accepts for a profile: `name`, `engine`
    /// and the settings of the profile's engine.
    public func settableKeys(for profile: Profile) -> [String] {
        Profile.settableKeys + (engine(for: profile)?.settings.map(\.key) ?? [])
    }

    /// Problems with the profiles' connections: a known engine with only some
    /// of its required settings, and what each engine reports about its
    /// profiles (``BrainEngine/issues(_:)``). An unknown engine is not a
    /// problem here, so a configuration holding one can still be saved.
    public func issues(_ profiles: [Profile]) -> [String] {
        var issues: [String] = []
        for profile in profiles {
            guard let engine = engine(for: profile) else { continue }
            if !profile.brain.settings.isEmpty, !engine.isConnected(profile.brain) {
                issues.append("profile \(profile.id): \(Self.incompleteMessage(engine))")
            }
        }
        for engine in all {
            issues += engine.issues(profiles.filter { $0.brain.kind == engine.kind })
        }
        return issues
    }

    /// "set both the gbrain server and the credentials file, or neither".
    static func incompleteMessage(_ engine: any BrainEngine) -> String {
        let required = engine.settings.filter(\.isRequired).map { "the \($0.labelInSentence)" }
        switch required.count {
        case 0, 1: return "set \(required.first ?? "its \(engine.name) settings"), or clear the others"
        case 2: return "set both \(required[0]) and \(required[1]), or neither"
        default:
            return "set all of \(required.dropLast().joined(separator: ", ")) and \(required[required.count - 1]), or none"
        }
    }

    // MARK: BrainBackend

    /// The profile's engine's name, or its kind when this build does not include it.
    public func name(for profile: Profile) -> String { engine(for: profile)?.name ?? profile.brain.kind }

    /// The profile's engine's writer. Throws ``BrainNotConnected`` (with
    /// ``unknownEngineMessage(_:)``) when this build does not include the engine.
    public func ingestor(for profile: Profile) throws -> any BrainIngesting {
        try engineOrNotConnected(profile).ingestor(for: profile)
    }

    /// The profile's engine's search. Throws ``BrainNotConnected`` when this build does not include the engine.
    public func searcher(for profile: Profile) throws -> any BrainSearching {
        try engineOrNotConnected(profile).searcher(for: profile)
    }

    /// The profile's engine's check; a failure with ``unknownEngineMessage(_:)``
    /// when this build does not include the engine.
    public func check(_ profile: Profile, timeout: TimeInterval) async -> BrainConnectionCheck {
        guard let engine = engine(for: profile) else {
            let message = unknownEngineMessage(profile)
            return BrainConnectionCheck(profile: profile.id, server: nil, outcome: .failed(message), summary: message)
        }
        return await engine.check(profile, timeout: timeout)
    }

    private func engineOrNotConnected(_ profile: Profile) throws -> any BrainEngine {
        guard let engine = engine(for: profile) else {
            throw BrainNotConnected(profile: profile.id, message: unknownEngineMessage(profile))
        }
        return engine
    }
}
