import CoreGraphics
import Foundation
import ImageIO
import ObserverCore
import UniformTypeIdentifiers

/// ``ImageReading`` on an OpenAI-compatible `POST <baseURL>/chat/completions`
/// endpoint with a model that accepts images: the system prompt, then one user
/// message with the prompt's text part and the image as an `image_url` part
/// (a base64 `data:` URL), with the settings ``ChatClient`` uses (temperature
/// 0.2, top_p 0.8, thinking off, no streaming) and a plain-text answer.
///
/// An image larger than ``maxPixels`` is scaled down (keeping its aspect
/// ratio) and sent as JPEG, but its shorter side never below
/// ``minShortSide``, so the text of a tall scrolled capture stays legible; a
/// smaller PNG or JPEG is sent as it is. The image
/// goes only to `config.baseURL`. The Bearer key is read from
/// `config.apiKeyFile` for each request and never stored or logged; without a
/// key file the request carries no Authorization header.
public struct ChatImageReader: ImageReading {
    /// About four megapixels (2048 × 2048): enough for a full-screen
    /// screenshot's text, and a few thousand image tokens.
    public static let defaultMaxPixels = 2048 * 2048
    /// The shorter side a scaled-down image keeps at least: a phone or chat
    /// capture's full width, so its text stays readable.
    public static let defaultMinShortSide = 1200

    /// The chat endpoint and model (`llm` in the configuration).
    public let config: ChatEndpoint
    /// The most pixels sent; a larger image is scaled down to fit.
    public let maxPixels: Int
    /// The shorter side is never scaled below this; it wins over ``maxPixels``.
    public let minShortSide: Int
    /// The longest record the model may write.
    public let maxTokens: Int
    /// Seconds a request may take.
    public let timeout: TimeInterval
    private let transport: any HTTPTransport

    /// A reader on `config`'s endpoint.
    public init(
        config: ChatEndpoint, transport: any HTTPTransport = URLSessionTransport(), maxPixels: Int = defaultMaxPixels,
        minShortSide: Int = defaultMinShortSide, maxTokens: Int = 8192, timeout: TimeInterval = 600
    ) {
        self.config = config
        self.transport = transport
        self.maxPixels = maxPixels
        self.minShortSide = minShortSide
        self.maxTokens = maxTokens
        self.timeout = timeout
    }

    /// `config.model`.
    public var modelName: String { config.model }

    /// Sends the request and returns the model's answer as the record. Throws
    /// ``ModelClientError`` for an HTTP error (a model without image support
    /// typically answers 400), an answer that is not a chat completion, and one
    /// cut off at ``maxTokens``.
    public func read(_ request: ImageReadingRequest) async throws -> ImageRecord {
        guard let base = URL(string: config.baseURL) else {
            throw ObserverError.invalidValue("llm.baseURL is not a URL: \(config.baseURL)")
        }
        let image = try Self.encodedImage(at: request.image, maxPixels: maxPixels, minShortSide: minShortSide)
        var urlRequest = URLRequest(url: base.appending(path: "chat/completions"), timeoutInterval: timeout)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try urlRequest.setBearerKey(fromFile: config.apiKeyFile)
        urlRequest.httpBody = try Self.requestBody(request, image: image, model: config.model, maxTokens: maxTokens)
        let started = Date()
        let (data, response) = try await transport.send(urlRequest)
        guard response.isSuccess else { throw ModelClientError.http(status: response.statusCode, body: bodySnippet(data)) }
        let parsed = try ChatClient.parseResponse(data)
        if parsed.finishReason == "length" {
            throw ModelClientError.invalidResponse("the record was cut off at \(maxTokens) tokens")
        }
        return ImageRecord(
            text: parsed.content ?? "", model: config.model, promptTokens: parsed.promptTokens,
            completionTokens: parsed.completionTokens, wallSeconds: Date().timeIntervalSince(started))
    }

    /// An image ready to send: its media type and bytes.
    public struct EncodedImage: Sendable, Equatable {
        /// `image/png` or `image/jpeg`.
        public var mediaType: String
        /// The encoded image.
        public var data: Data
        /// Its width in pixels.
        public var width: Int
        /// Its height in pixels.
        public var height: Int

        /// The `data:` URL the request carries.
        public var dataURL: String { "data:\(mediaType);base64,\(data.base64EncodedString())" }
    }

    /// The image at `url` as it is sent: as it is when it is a PNG or JPEG of
    /// at most `maxPixels` pixels; otherwise scaled down to fit `maxPixels`
    /// (upright, by its orientation), but its shorter side not below
    /// `minShortSide` (nor enlarged), and encoded as JPEG; or re-encoded as PNG
    /// when it already fits.
    public static func encodedImage(
        at url: URL, maxPixels: Int, minShortSide: Int = defaultMinShortSide
    ) throws -> EncodedImage {
        guard let data = FileManager.default.contents(atPath: url.path) else {
            throw ObserverError.notFound("cannot read the image \(url.path)")
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source),
            let size = SessionImage.size(of: url)
        else { throw ObserverError.invalidValue("\(url.lastPathComponent) is not an image") }
        let pixels = size.width * size.height
        let fits = pixels <= max(maxPixels, 1)
        if fits, let mediaType = [UTType.png.identifier: "image/png", UTType.jpeg.identifier: "image/jpeg"][type as String] {
            return EncodedImage(mediaType: mediaType, data: data, width: size.width, height: size.height)
        }
        let shortSide = Double(min(size.width, size.height))
        let scale = fits ? 1 : min(1, max((Double(maxPixels) / Double(pixels)).squareRoot(), Double(minShortSide) / shortSide))
        let longest = max(1, Int((Double(max(size.width, size.height)) * scale).rounded(.down)))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longest,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ObserverError.invalidValue("cannot decode \(url.lastPathComponent)")
        }
        if fits {
            return EncodedImage(mediaType: "image/png", data: try SessionImage.png(image), width: image.width, height: image.height)
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ObserverError.io("cannot create a JPEG encoder")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ObserverError.io("cannot encode the image as JPEG") }
        return EncodedImage(mediaType: "image/jpeg", data: output as Data, width: image.width, height: image.height)
    }

    /// The JSON body for `request` with `image` (exposed for tests).
    public static func requestBody(
        _ request: ImageReadingRequest, image: EncodedImage, model: String, maxTokens: Int = 8192
    ) throws -> Data {
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": request.instructions],
                [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": request.prompt],
                        ["type": "image_url", "image_url": ["url": image.dataURL]],
                    ],
                ],
            ],
            "temperature": 0.2,
            "top_p": 0.8,
            "max_tokens": maxTokens,
            "stream": false,
            "chat_template_kwargs": ["enable_thinking": false],
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}
