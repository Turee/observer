import Foundation

public enum SessionKind: String, Codable, Sendable, CaseIterable {
    case meeting
    case slackThread
    case note

    /// True for sessions that hold `source.txt` instead of audio.
    public var isText: Bool { self != .meeting }
}

public enum TrackRole: String, Codable, Sendable, CaseIterable {
    case mic
    case system

    /// File name of the track inside a session directory.
    public var fileName: String { "\(rawValue).wav" }
}

/// One recorded audio track. `file` is relative to the session directory.
public struct TrackInfo: Codable, Sendable, Equatable {
    public var role: TrackRole
    public var file: String
    public var sampleRate: Double
    public var channels: Int
    /// Seconds from the session's `startedAt` to the track's first frame.
    /// Frame `n` of the file is at `startOffsetSeconds + n / sampleRate` on the session timeline.
    public var startOffsetSeconds: Double
    public var frames: Int64

    public init(
        role: TrackRole, file: String, sampleRate: Double, channels: Int,
        startOffsetSeconds: Double, frames: Int64
    ) {
        self.role = role
        self.file = file
        self.sampleRate = sampleRate
        self.channels = channels
        self.startOffsetSeconds = startOffsetSeconds
        self.frames = frames
    }

    public var durationSeconds: Double { sampleRate > 0 ? Double(frames) / sampleRate : 0 }
}

public enum StageState: String, Codable, Sendable {
    case pending
    case running
    case done
    case failed
    /// Waiting for something outside Observer (only `ingested`: the profile is
    /// not connected to a gbrain server). Not an error; the next run retries.
    /// Older versions read it as `pending`.
    case blocked
}

public struct StageStatus: Codable, Sendable, Equatable {
    public var state: StageState
    public var timestamp: Date?
    public var error: String?

    public init(state: StageState = .pending, timestamp: Date? = nil, error: String? = nil) {
        self.state = state
        self.timestamp = timestamp
        self.error = error
    }

    public static let pending = StageStatus()

    enum CodingKeys: String, CodingKey { case state, timestamp, error }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        state = (try? container.decodeIfPresent(StageState.self, forKey: .state)) ?? .pending
        timestamp = (try? container.decodeIfPresent(Date.self, forKey: .timestamp)) ?? nil
        error = (try? container.decodeIfPresent(String.self, forKey: .error)) ?? nil
    }
}

/// The stages a session goes through, in order. Audio sessions are `recorded`
/// by the app (or `observer import-audio`); text sessions have no audio and mark
/// `recorded` and `transcribed` done when they are created.
public enum PipelineStage: String, Codable, Sendable, CaseIterable {
    case recorded
    case transcribed
    case summarized
    case ingested
}

public struct SessionStatus: Codable, Sendable, Equatable {
    public var recorded: StageStatus
    public var transcribed: StageStatus
    public var summarized: StageStatus
    public var ingested: StageStatus

    public init(
        recorded: StageStatus = .pending, transcribed: StageStatus = .pending,
        summarized: StageStatus = .pending, ingested: StageStatus = .pending
    ) {
        self.recorded = recorded
        self.transcribed = transcribed
        self.summarized = summarized
        self.ingested = ingested
    }

    public subscript(stage: PipelineStage) -> StageStatus {
        get {
            switch stage {
            case .recorded: recorded
            case .transcribed: transcribed
            case .summarized: summarized
            case .ingested: ingested
            }
        }
        set {
            switch stage {
            case .recorded: recorded = newValue
            case .transcribed: transcribed = newValue
            case .summarized: summarized = newValue
            case .ingested: ingested = newValue
            }
        }
    }

    enum CodingKeys: String, CodingKey { case recorded, transcribed, summarized, ingested }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        recorded = (try? container.decodeIfPresent(StageStatus.self, forKey: .recorded)) ?? .pending
        transcribed = (try? container.decodeIfPresent(StageStatus.self, forKey: .transcribed)) ?? .pending
        summarized = (try? container.decodeIfPresent(StageStatus.self, forKey: .summarized)) ?? .pending
        ingested = (try? container.decodeIfPresent(StageStatus.self, forKey: .ingested)) ?? .pending
    }
}

extension Date {
    /// `meta.json` stores millisecond precision; rounding before storing keeps
    /// an in-memory value equal to what a later load returns.
    public var roundedToMilliseconds: Date {
        Date(timeIntervalSince1970: (timeIntervalSince1970 * 1000).rounded() / 1000)
    }
}

/// The contents of `meta.json` in a session directory.
public struct SessionMeta: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    public var id: SessionID
    public var profileID: ProfileID
    public var kind: SessionKind
    public var title: String
    public var startedAt: Date
    public var endedAt: Date?
    public var tracks: [TrackInfo]
    public var status: SessionStatus
    /// gbrain slug of the page this session was ingested as. Set by the first
    /// successful ingestion and reused afterwards, so re-ingesting updates the same page.
    public var pageSlug: String?

    public init(
        id: SessionID, profileID: ProfileID, kind: SessionKind, title: String, startedAt: Date,
        endedAt: Date? = nil, tracks: [TrackInfo] = [], status: SessionStatus = SessionStatus()
    ) {
        version = Self.currentVersion
        self.id = id
        self.profileID = profileID
        self.kind = kind
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.tracks = tracks
        self.status = status
    }

    public func track(_ role: TrackRole) -> TrackInfo? { tracks.first { $0.role == role } }

    /// Replaces the track with the same role, or appends it.
    public mutating func setTrack(_ track: TrackInfo) {
        if let index = tracks.firstIndex(where: { $0.role == track.role }) {
            tracks[index] = track
        } else {
            tracks.append(track)
        }
    }

    /// Sets a stage's state and stamps it with the current time.
    public mutating func mark(_ stage: PipelineStage, _ state: StageState, error: String? = nil, at date: Date = Date()) {
        status[stage] = StageStatus(state: state, timestamp: date.roundedToMilliseconds, error: error)
    }

    enum CodingKeys: String, CodingKey {
        case version, id, profileID, kind, title, startedAt, endedAt, tracks, status, pageSlug
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? container.decodeIfPresent(Int.self, forKey: .version)) ?? Self.currentVersion
        // Identity fields are required: a meta.json without them cannot be trusted.
        id = try container.decode(SessionID.self, forKey: .id)
        profileID = try container.decode(ProfileID.self, forKey: .profileID)
        kind = (try? container.decodeIfPresent(SessionKind.self, forKey: .kind)) ?? .meeting
        title = (try? container.decodeIfPresent(String.self, forKey: .title)) ?? ""
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        endedAt = (try? container.decodeIfPresent(Date.self, forKey: .endedAt)) ?? nil
        tracks = (try? container.decodeIfPresent([TrackInfo].self, forKey: .tracks)) ?? []
        status = (try? container.decodeIfPresent(SessionStatus.self, forKey: .status)) ?? SessionStatus()
        pageSlug = (try? container.decodeIfPresent(String.self, forKey: .pageSlug)) ?? nil
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            // Format whole seconds and append exactly rounded milliseconds: the
            // fractional-second formatter truncates, which would not round-trip.
            let milliseconds = Int64((date.timeIntervalSince1970 * 1000).rounded())
            let (seconds, fraction) = milliseconds.quotientAndRemainder(dividingBy: 1000)
            let whole = Date(timeIntervalSince1970: Double(fraction < 0 ? seconds - 1 : seconds))
                .formatted(.iso8601)  // 2026-11-19T10:00:00Z
            let millis = fraction < 0 ? fraction + 1000 : fraction
            try container.encode(whole.dropLast() + String(format: ".%03lldZ", millis))
        }
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted)) {
                return date.roundedToMilliseconds
            }
            if let date = try? Date(text, strategy: .iso8601) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad date \(text)"))
        }
        return decoder
    }()

    public func encoded() throws -> Data { try Self.encoder.encode(self) }
    public static func decode(_ data: Data) throws -> SessionMeta { try decoder.decode(SessionMeta.self, from: data) }
}
