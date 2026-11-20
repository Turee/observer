import Foundation

/// The diarization step of a meeting's transcription: diarizes the
/// system-audio track, labels speakers ("Puhuja N" or a matching voice print
/// of the session's profile), plans speech-to-text ranges and writes
/// `diarization.json`.
///
/// It never fails the session. Any error (missing models, unreadable audio,
/// a corrupt voice-print file) becomes ``DiarizationRecord/Status/failed``
/// with a warning, and transcription falls back to the whole track. Only
/// cancellation is rethrown.
///
/// An existing `diarization.json` with a usable result is reused (so a resumed
/// run or `--from transcribed` keeps names the user gave); voice prints are
/// matched again for speakers the user has not named. Delete the file to
/// diarize from scratch.
public struct SessionDiarization: Sendable {
    /// What transcription should do with the system track.
    public struct Outcome: Sendable, Equatable {
        /// The record written to `diarization.json`, or nil when there was nothing to diarize.
        public var record: DiarizationRecord?
        /// Ranges for the slice path; nil = transcribe the track whole.
        public var ranges: SpeakerRanges?
        /// Label overrides for whole-track transcription (single speaker).
        public var labels: [TrackRole: String]
        /// One-line summary for the stage note.
        public var note: String
        /// Set when diarization fell back to the plain path.
        public var warning: String?
    }

    public let diarizer: any SpeakerDiarizing
    public let config: DiarizationConfig
    /// The voice prints of the session's own profile.
    public let voicePrints: VoicePrintStore

    public init(diarizer: any SpeakerDiarizing, config: DiarizationConfig, voicePrints: VoicePrintStore) {
        self.diarizer = diarizer
        self.config = config
        self.voicePrints = voicePrints
    }

    /// Diarizes `meta`'s system track in `directory` (or reuses `diarization.json`).
    public func run(
        meta: SessionMeta, directory: URL, progress: @Sendable (String) -> Void = { _ in }
    ) async throws -> Outcome {
        guard let track = meta.track(.system),
            FileManager.default.fileExists(atPath: directory.appending(path: track.file).path)
        else {
            return Outcome(record: nil, ranges: nil, labels: [:], note: "diarization: no system track", warning: nil)
        }
        let file = directory.appending(path: track.file)
        var record: DiarizationRecord
        var reused = false
        if let existing = try? DiarizationRecord.load(from: directory), existing.status != .failed,
            existing.sessionID == meta.id
        {
            record = existing
            record.warning = Self.warning(for: existing.status)
            reused = true
            progress("diarization: reusing \(DiarizationRecord.fileName)")
        } else {
            progress("diarization: finding speakers in the system track")
            let duration = track.durationSeconds > 0 ? track.durationSeconds : (try? AudioFiles.info(of: file).durationSeconds) ?? 0
            do {
                let output = try await diarizer.diarize(wavURL: file)
                record = Self.record(from: output, meta: meta, engine: diarizer.engineName, audioSeconds: duration)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                record = DiarizationRecord(
                    sessionID: meta.id, status: .failed,
                    warning: "diarization failed (\(Self.describe(error))); system track transcribed whole",
                    engine: diarizer.engineName, audioSeconds: duration, processingSeconds: 0)
            }
        }
        if record.status != .failed {
            do {
                VoicePrintMatcher.apply(
                    prints: try await voicePrints.all(), to: &record, threshold: config.matchThreshold,
                    minimumSeconds: config.minimumMatchSeconds, genericLabel: genericLabel(for: record))
            } catch {
                record.warning = [record.warning, "voice prints unreadable (\(Self.describe(error))); speakers left unnamed"]
                    .compactMap { $0 }.joined(separator: "; ")
            }
        }
        var warning = record.warning
        do {
            try record.write(to: directory)
        } catch {
            warning = [warning, "cannot write \(DiarizationRecord.fileName): \(Self.describe(error))"].compactMap { $0 }
                .joined(separator: "; ")
        }
        let labels = record.wholeTrackLabel.map { [TrackRole.system: $0] } ?? [:]
        return Outcome(
            record: record, ranges: record.speakerRanges, labels: labels,
            note: Self.note(record, reused: reused), warning: warning)
    }

    private func genericLabel(for record: DiarizationRecord) -> (Int) -> String {
        let single = record.status == .singleSpeaker
        return { single ? TranscriptAssembler.othersLabel : DiarizedSpeaker.label($0) }
    }

    /// Builds a record from diarizer output: plans ranges and picks the status.
    static func record(
        from output: DiarizationOutput, meta: SessionMeta, engine: String, audioSeconds: Double
    ) -> DiarizationRecord {
        let status: DiarizationRecord.Status =
            switch output.speakers.count {
            case 0: .noSpeech
            case 1: .singleSpeaker
            default: .diarized
            }
        let warning = Self.warning(for: status)
        let ranges = TranscriptionRangePlanner.ranges(
            from: output.turns, audioDuration: audioSeconds > 0 ? audioSeconds : nil)
        let speakers = output.speakers.map {
            DiarizationRecord.Speaker(
                index: $0.index, label: status == .singleSpeaker ? TranscriptAssembler.othersLabel : $0.label,
                speechSeconds: $0.speechSeconds, embedding: $0.embedding)
        }
        return DiarizationRecord(
            sessionID: meta.id, status: status, warning: warning, engine: engine, audioSeconds: audioSeconds,
            processingSeconds: output.processingSeconds, turns: output.turns, ranges: ranges, speakers: speakers)
    }

    /// The fallback warning for a successful diarization with this status.
    static func warning(for status: DiarizationRecord.Status) -> String? {
        switch status {
        case .noSpeech: "diarization found no speech; system track transcribed whole"
        case .singleSpeaker: "diarization found one speaker; system track transcribed whole"
        case .diarized, .failed: nil
        }
    }

    static func note(_ record: DiarizationRecord, reused: Bool) -> String {
        let prefix = reused ? "diarization (reused)" : "diarization"
        switch record.status {
        case .failed, .noSpeech, .singleSpeaker:
            return "\(prefix): \(record.warning ?? record.status.rawValue)"
        case .diarized:
            let named = record.speakers.filter { $0.labelSource != .generic }.count
            return "\(prefix): \(record.speakers.count) speakers, \(named) named, \(record.ranges.count) ranges"
                + String(format: ", %.1f s", record.processingSeconds)
        }
    }

    static func describe(_ error: any Error) -> String {
        if let error = error as? LocalizedError, let description = error.errorDescription { return description }
        return "\(error)"
    }
}
