import Foundation

/// Creates sessions from existing material instead of a live recording.
public enum SessionImport {
    /// Creates a meeting session from existing audio files: each given file is
    /// converted to 16 kHz mono 16-bit WAV (`mic.wav`, `system.wav`) with a start
    /// offset of zero, and `recorded` is marked done. At least one file is required.
    /// On a conversion error the session is kept with `recorded=failed`.
    public static func importAudio(
        store: SessionStore, profile: ProfileID, title: String, mic: URL?, system: URL?, startedAt: Date = Date()
    ) throws -> SessionMeta {
        let inputs = [(TrackRole.mic, mic), (TrackRole.system, system)].compactMap { role, url in url.map { (role, $0) } }
        guard !inputs.isEmpty else { throw ObserverError.invalidValue("give at least one of --mic and --system") }
        for (_, url) in inputs where !FileManager.default.fileExists(atPath: url.path) {
            throw ObserverError.notFound("\(url.path) does not exist")
        }
        var meta = try store.create(profile: profile, kind: .meeting, title: title, startedAt: startedAt)
        let directory = store.directory(for: meta)
        meta.mark(.recorded, .running)
        try store.update(meta)
        do {
            var longest = 0.0
            for (role, url) in inputs {
                let info = try AudioFiles.convertToWAV(input: url, output: directory.appending(path: role.fileName))
                meta.setTrack(
                    TrackInfo(
                        role: role, file: role.fileName, sampleRate: info.sampleRate, channels: info.channels,
                        startOffsetSeconds: 0, frames: info.frames))
                longest = max(longest, info.durationSeconds)
            }
            meta.endedAt = meta.startedAt.addingTimeInterval(longest).roundedToMilliseconds
            meta.mark(.recorded, .done, error: "imported from \(inputs.map(\.1.lastPathComponent).joined(separator: ", "))")
            try store.update(meta)
            return meta
        } catch {
            meta.mark(.recorded, .failed, error: "\(error)")
            try? store.update(meta)
            throw error
        }
    }

    /// Creates a text session (`slackThread` or `note`) holding `text` as
    /// `source.txt` (``captureImage(store:profile:kind:title:data:note:startedAt:)``
    /// saves an image instead). There is no audio, so `recorded`, `transcribed` and `reviewed`
    /// are done at once and the pipeline continues with `summarized`.
    public static func captureText(
        store: SessionStore, profile: ProfileID, kind: SessionKind, title: String, text: String,
        startedAt: Date = Date()
    ) throws -> SessionMeta {
        guard kind.isText else { throw ObserverError.invalidValue("text capture needs kind slackThread or note") }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ObserverError.invalidValue("the text is empty") }
        var meta = try store.create(profile: profile, kind: kind, title: title, startedAt: startedAt)
        try writeAtomically(Data((trimmed + "\n").utf8), to: store.directory(for: meta).appending(path: Pipeline.sourceFileName))
        meta.endedAt = meta.startedAt
        meta.mark(.recorded, .done, error: "text capture")
        meta.mark(.transcribed, .done, error: "text session: nothing to transcribe")
        meta.mark(.reviewed, .done, error: "text session: nothing to review")
        try store.update(meta)
        return meta
    }

    /// Creates a text session (`slackThread` or `note`) from the image file at
    /// `file`; see ``captureImage(store:profile:kind:title:data:note:startedAt:)``.
    public static func captureImage(
        store: SessionStore, profile: ProfileID, kind: SessionKind, title: String, file: URL, note: String? = nil,
        startedAt: Date = Date()
    ) throws -> SessionMeta {
        guard let data = FileManager.default.contents(atPath: file.path) else {
            throw ObserverError.notFound("cannot read \(file.path)")
        }
        return try captureImage(
            store: store, profile: profile, kind: kind, title: title, data: data, note: note, startedAt: startedAt)
    }

    /// Creates a text session (`slackThread` or `note`) from an image: `data`
    /// in any format ImageIO reads is stored upright as `source.png`
    /// (``SessionImage/normalizedPNG(_:)``), and `note`, when it is not empty,
    /// as `source-note.txt`. `recorded` and `reviewed` are done at once;
    /// `transcribed` stays pending: the pipeline reads the image into
    /// `source.txt` there, then summarises it like a pasted thread.
    ///
    /// Throws ``ObserverError/invalidValue(_:)`` before creating anything when
    /// `data` is not an image.
    public static func captureImage(
        store: SessionStore, profile: ProfileID, kind: SessionKind, title: String, data: Data, note: String? = nil,
        startedAt: Date = Date()
    ) throws -> SessionMeta {
        guard kind.isText else { throw ObserverError.invalidValue("image capture needs kind slackThread or note") }
        let (png, size) = try SessionImage.normalizedPNG(data)
        let note = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var meta = try store.create(profile: profile, kind: kind, title: title, startedAt: startedAt)
        let directory = store.directory(for: meta)
        do {
            try writeAtomically(png, to: directory.appending(path: SessionImage.fileName))
            if !note.isEmpty {
                try writeAtomically(Data((note + "\n").utf8), to: directory.appending(path: SessionImage.noteFileName))
            }
            meta.endedAt = meta.startedAt
            meta.mark(.recorded, .done, error: "image capture (\(size))" + (note.isEmpty ? "" : " with a note"))
            meta.mark(.reviewed, .done, error: "text session: nothing to review")
            try store.update(meta)
            return meta
        } catch {
            // A half-written capture is not a session.
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}
