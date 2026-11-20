import Foundation

/// One recognised stretch of speech, in seconds from the start of the audio sent.
public struct STTSegment: Codable, Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

/// Turns an audio file into timed text. ``STTClient`` is the HTTP implementation.
public protocol SpeechTranscribing: Sendable {
    /// Transcribes `file`; `durationSeconds` is the audio length (used for the
    /// timeout and for servers that return text without segments).
    func transcribe(file: URL, durationSeconds: Double) async throws -> [STTSegment]
}

/// Client for an OpenAI-compatible `POST <baseURL>/audio/transcriptions` endpoint.
///
/// It asks for `verbose_json` and reads `segments` (`start`, `end`, `text`). A
/// server that answers with only `text` yields one segment spanning the whole
/// audio; empty text yields no segments. The request carries `model`,
/// `language`, `temperature=0` and the file as multipart form data, plus a
/// Bearer key when `config.apiKeyFile` is set (read at request time).
public struct STTClient: SpeechTranscribing {
    public let config: STTConfig
    private let transport: any HTTPTransport
    private let temporaryDirectory: URL?

    /// - Parameter temporaryDirectory: where the request body is staged; nil (the
    ///   default) stages it next to the audio file, inside the session directory,
    ///   so a copy of a recording never lands in the system temporary folder.
    public init(
        config: STTConfig, transport: any HTTPTransport = URLSessionTransport(),
        temporaryDirectory: URL? = nil
    ) {
        self.config = config
        self.transport = transport
        self.temporaryDirectory = temporaryDirectory
    }

    /// Name prefix of the staged request bodies (removed after each request;
    /// ``removeStaleUploads(in:)`` clears any a crash left behind).
    public static let uploadFilePrefix = ".stt-upload-"

    /// Removes request bodies left in `directory` by an interrupted run.
    public static func removeStaleUploads(in directory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(uploadFilePrefix) {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }

    /// Request timeout for `durationSeconds` of audio. The dev server needs about
    /// 3 minutes per hour of audio and handles one request at a time, so this
    /// allows three times that plus five minutes of queueing.
    public static func timeout(forDuration durationSeconds: Double) -> TimeInterval {
        300 + max(0, durationSeconds) * 0.15
    }

    public func transcribe(file: URL, durationSeconds: Double) async throws -> [STTSegment] {
        guard let base = URL(string: config.baseURL) else {
            throw ObserverError.invalidValue("stt.baseURL is not a URL: \(config.baseURL)")
        }
        let boundary = "observer-\(UUID().uuidString)"
        var request = URLRequest(
            url: base.appending(path: "audio/transcriptions"), timeoutInterval: Self.timeout(forDuration: durationSeconds))
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let keyFile = config.apiKeyFile {
            request.setValue("Bearer \(try KeyFile.read(keyFile))", forHTTPHeaderField: "Authorization")
        }
        let staging = temporaryDirectory ?? file.deletingLastPathComponent()
        let body = staging.appending(path: "\(Self.uploadFilePrefix)\(UUID().uuidString).multipart")
        defer { try? FileManager.default.removeItem(at: body) }
        try Self.writeMultipartBody(
            to: body, boundary: boundary, audio: file,
            fields: [
                ("model", config.model), ("language", config.language), ("temperature", "0"),
                ("response_format", "verbose_json"),
            ])
        let (data, response) = try await transport.upload(request, fromFile: body)
        guard response.isSuccess else { throw ModelClientError.http(status: response.statusCode, body: bodySnippet(data)) }
        return try Self.parseResponse(data, durationSeconds: durationSeconds)
    }

    /// Parses a `verbose_json` or `json` transcription response (see the type's documentation).
    public static func parseResponse(_ data: Data, durationSeconds: Double) throws -> [STTSegment] {
        struct Response: Decodable {
            struct Segment: Decodable {
                var start: Double?
                var end: Double?
                var text: String?
            }
            var text: String?
            var segments: [Segment]?
            var duration: Double?
        }
        let response: Response
        do {
            response = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            // A server asked for JSON may still answer with plain text.
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.hasPrefix("{"), !text.hasPrefix("<") else {
                throw ModelClientError.invalidResponse("transcription is not JSON: \(bodySnippet(data))")
            }
            return [STTSegment(start: 0, end: durationSeconds, text: text)]
        }
        if let segments = response.segments {
            return segments.compactMap { segment in
                let text = (segment.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                let start = max(0, segment.start ?? 0)
                return STTSegment(start: start, end: max(start, segment.end ?? start), text: text)
            }
        }
        let text = (response.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        return [STTSegment(start: 0, end: response.duration ?? durationSeconds, text: text)]
    }

    /// Writes a multipart/form-data body with the text `fields` followed by the audio file.
    static func writeMultipartBody(
        to url: URL, boundary: String, audio: URL, fields: [(String, String)]
    ) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw ObserverError.io("cannot create \(url.path)")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var head = Data()
        for (name, value) in fields {
            head.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        let fileName = audio.lastPathComponent.replacingOccurrences(of: "\"", with: "")
        head.append(
            Data(
                "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\nContent-Type: \(mimeType(for: audio))\r\n\r\n"
                    .utf8))
        try handle.write(contentsOf: head)
        let input = try FileHandle(forReadingFrom: audio)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
        }
        try handle.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }

    static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "wav": "audio/wav"
        case "aif", "aiff": "audio/aiff"
        case "m4a": "audio/mp4"
        case "mp3": "audio/mpeg"
        case "flac": "audio/flac"
        default: "application/octet-stream"
        }
    }
}
