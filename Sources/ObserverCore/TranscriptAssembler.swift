import Foundation

/// Builds a meeting transcript from a session's audio tracks.
///
/// Each track is transcribed (whole, or range by range when ``SpeakerRanges``
/// are given), its segment times are shifted by the track's
/// `startOffsetSeconds` onto the session timeline, and the microphone track's
/// echo of the system track is removed (``EchoSuppressor``). The result is
/// interleaved by start time.
public struct TranscriptAssembler: Sendable {
    /// Label of the system-audio track when no speaker ranges are given.
    public static let othersLabel = "Muut"

    public let stt: any SpeechTranscribing
    public var userDisplayName: String
    public var echo: EchoSuppressor
    /// Labels that replace ``defaultSpeaker(for:)`` for tracks transcribed whole
    /// (diarization sets the system track's label when it finds one speaker).
    public var labels: [TrackRole: String]

    public init(
        stt: any SpeechTranscribing, userDisplayName: String, echo: EchoSuppressor = EchoSuppressor(),
        labels: [TrackRole: String] = [:]
    ) {
        self.stt = stt
        self.userDisplayName = userDisplayName
        self.echo = echo
        self.labels = labels
    }

    /// The speaker a track is labelled with when it is transcribed whole:
    /// ``labels`` if set, else the user's display name for the microphone and "Muut" for system audio.
    public func defaultSpeaker(for role: TrackRole) -> String {
        labels[role] ?? (role == .mic ? userDisplayName : Self.othersLabel)
    }

    /// Transcribes every track of `meta` found in `directory`.
    /// - Parameters:
    ///   - ranges: speaker ranges per track; when nil, `speaker-ranges.json` in the directory is used if present.
    ///   - progress: called with a fraction (0...1) of the audio processed and a short message.
    public func transcribe(
        meta: SessionMeta, directory: URL, ranges: SpeakerRanges? = nil,
        progress: @Sendable (Double, String) -> Void = { _, _ in }
    ) async throws -> Transcript {
        let ranges = try ranges ?? SpeakerRanges.load(from: directory) ?? SpeakerRanges()
        let tracks = meta.tracks.filter { FileManager.default.fileExists(atPath: directory.appending(path: $0.file).path) }
        guard !tracks.isEmpty else { throw ObserverError.notFound("session \(meta.id) has no audio track files") }
        let total = max(1, tracks.reduce(0) { $0 + $1.durationSeconds })
        var done = 0.0
        var perTrack: [TrackRole: [TranscriptSegment]] = [:]
        var summaries: [TrackTranscription] = []
        STTClient.removeStaleUploads(in: directory)
        for track in tracks {
            let started = Date()
            let file = directory.appending(path: track.file)
            let duration = track.durationSeconds > 0 ? track.durationSeconds : try AudioFiles.info(of: file).durationSeconds
            var segments: [TranscriptSegment] = []
            var requests = 0
            if let trackRanges = ranges[track.role] {
                let slices = SpeakerRanges.normalised(trackRanges, duration: duration)
                let scratch = directory.appending(path: ".slices-\(track.role.rawValue)", directoryHint: .isDirectory)
                try? FileManager.default.removeItem(at: scratch)
                defer { try? FileManager.default.removeItem(at: scratch) }
                for (index, range) in slices.enumerated() {
                    try Task.checkCancellation()
                    progress((done + range.start) / total, "\(track.role.rawValue): range \(index + 1)/\(slices.count)")
                    let sliceFile = scratch.appending(path: "\(index).wav")
                    let info = try AudioFiles.slice(input: file, from: range.start, to: range.end, output: sliceFile)
                    let recognised = try await stt.transcribe(file: sliceFile, durationSeconds: info.durationSeconds)
                    requests += 1
                    segments += recognised.map { segment in
                        TranscriptSegment(
                            start: track.startOffsetSeconds + range.start + min(segment.start, info.durationSeconds),
                            end: track.startOffsetSeconds + range.start + min(segment.end, info.durationSeconds),
                            speaker: range.speaker, track: track.role, text: segment.text)
                    }
                    try? FileManager.default.removeItem(at: sliceFile)
                }
            } else {
                progress(done / total, "\(track.role.rawValue): transcribing \(Int(duration)) s of audio")
                let recognised = try await stt.transcribe(file: file, durationSeconds: duration)
                requests = 1
                segments = Self.place(recognised, track: track, speaker: defaultSpeaker(for: track.role))
            }
            done += duration
            perTrack[track.role, default: []] += segments
            summaries.append(
                TrackTranscription(
                    role: track.role, mode: ranges[track.role] == nil ? .whole : .slices, requests: requests,
                    segments: segments.count, audioSeconds: duration, wallSeconds: Date().timeIntervalSince(started)))
            progress(done / total, "\(track.role.rawValue): \(segments.count) segment(s)")
        }
        var transcript = assemble(sessionID: meta.id, mic: perTrack[.mic] ?? [], system: perTrack[.system] ?? [])
        transcript.tracks = summaries
        return transcript
    }

    /// Shifts track-relative recogniser segments onto the session timeline and labels them.
    public static func place(_ segments: [STTSegment], track: TrackInfo, speaker: String) -> [TranscriptSegment] {
        segments.map {
            TranscriptSegment(
                start: track.startOffsetSeconds + $0.start, end: track.startOffsetSeconds + $0.end, speaker: speaker,
                track: track.role, text: $0.text)
        }
    }

    /// Removes microphone echo and interleaves both tracks by start time
    /// (system first when two segments start at the same moment).
    public func assemble(sessionID: SessionID, mic: [TranscriptSegment], system: [TranscriptSegment]) -> Transcript {
        let (keptMic, dropped) = echo.apply(mic: mic, system: system)
        let merged = (system + keptMic).sorted {
            ($0.start, $0.track == .system ? 0 : 1, $0.end) < ($1.start, $1.track == .system ? 0 : 1, $1.end)
        }
        return Transcript(sessionID: sessionID, segments: merged, dropped: dropped)
    }
}
