import Foundation

/// Deletes a session: its folder (the recording, transcript, summary, review
/// and chat) leaves the profile.
///
/// Nothing else is touched: the page the session sent to gbrain, the voice
/// prints enrolled from it and the glossary terms learned from it stay.
public struct SessionRemoval: Sendable {
    /// What happens to the session's folder.
    public typealias Discard = @Sendable (URL) throws -> Void

    /// Moves the folder to the user's Trash, so a deletion can be undone there.
    public static let moveToTrash: Discard = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    /// Removes the folder for good (tests, and where there is no Trash).
    public static let erase: Discard = { try FileManager.default.removeItem(at: $0) }

    public let paths: ObserverPaths
    let discard: Discard

    public init(paths: ObserverPaths, discard: @escaping Discard = SessionRemoval.moveToTrash) {
        self.paths = paths
        self.discard = discard
    }

    /// Deletes the session and returns its last `meta.json`.
    ///
    /// It waits for a review chat turn on the session and for the pipeline
    /// (the app or the CLI processing any session), in the order a chat turn
    /// takes the two locks, so a session is never deleted under a run. A
    /// session that is still being recorded is refused.
    @discardableResult
    public func remove(profile: ProfileID, session: SessionID) async throws -> SessionMeta {
        try await ReviewChatLock.exclusively(paths: paths, session: session) {
            try await Pipeline.exclusively(paths: paths) {
                let store = SessionStore(paths: paths)
                let meta = try store.load(profile: profile, id: session)
                guard meta.status.recorded.state != .running else {
                    throw ObserverError.invalidValue("session \(session) is still being recorded")
                }
                try discard(store.directory(for: meta))
                return meta
            }
        }
    }
}
