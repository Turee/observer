import Foundation
import ObserverCore

/// The gbrain ``BrainBackend``: each profile writes to its own gbrain server
/// (``Profile/gbrainURL`` with the credential in ``Profile/gbrainCredentialsFile``)
/// through ``GbrainServerIngestor``, searches it with ``GbrainServerClient``
/// and checks it with ``GbrainConnectionCheck``.
///
/// A profile without a server URL or credentials file gets
/// ``BrainNotConnected`` with the text of ``GbrainServerError/notConnected(profile:)``.
public struct GbrainBackend: BrainBackend {
    private let transport: (any HTTPTransport)?

    /// - Parameter transport: the HTTP transport for every client; nil (the
    ///   default) gives each client its own ``URLSessionTransport``.
    public init(transport: (any HTTPTransport)? = nil) {
        self.transport = transport
    }

    /// `gbrain`, for every profile.
    public func name(for profile: Profile) -> String { "gbrain" }

    /// ``GbrainServerIngestor`` for the profile's server.
    public func ingestor(for profile: Profile) throws -> any BrainIngesting {
        try Self.translating { try GbrainServerIngestor(profile: profile, transport: makeTransport()) }
    }

    /// ``GbrainServerClient`` for the profile's server.
    public func searcher(for profile: Profile) throws -> any BrainSearching {
        try Self.translating { try GbrainServerClient(profile: profile, transport: makeTransport()) }
    }

    /// ``GbrainConnectionCheck/run(profile:transport:timeout:)`` as a ``BrainConnectionCheck``.
    public func check(_ profile: Profile, timeout: TimeInterval) async -> BrainConnectionCheck {
        await GbrainConnectionCheck.run(profile: profile, transport: makeTransport(), timeout: timeout).connectionCheck
    }

    /// The core signal for a profile without a gbrain server.
    public static func notConnected(_ profile: ProfileID) -> BrainNotConnected {
        BrainNotConnected(profile: profile, message: GbrainServerError.notConnected(profile: profile).description)
    }

    private func makeTransport() -> any HTTPTransport { transport ?? URLSessionTransport() }

    /// Runs `body`, turning ``GbrainServerError/notConnected(profile:)`` into ``BrainNotConnected``.
    private static func translating<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch GbrainServerError.notConnected(let profile) {
            throw notConnected(profile)
        }
    }
}
