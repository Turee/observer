import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The image a text session was saved from, and the files that go with it in
/// the session directory: `source.png` (the image, normalised to PNG), the
/// user's note `source-note.txt` (only when given) and the text recognised in
/// the image `source-ocr.txt` (written by the `transcribed` stage). The
/// session's `source.txt` is the record made from them.
///
/// A text session without `source.png` is a plain text capture; the image is
/// never sent anywhere but the configured chat endpoint, and never to the
/// knowledge base.
public enum SessionImage {
    /// The image: `source.png`.
    public static let fileName = "source.png"
    /// The user's note about the image: `source-note.txt`.
    public static let noteFileName = "source-note.txt"
    /// The text recognised in the image, one line per recognised line: `source-ocr.txt`.
    public static let recognizedTextFileName = "source-ocr.txt"

    /// True when the session in `directory` was saved from an image.
    public static func exists(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: fileName).path)
    }

    /// The user's note in `directory`, or nil when none was given.
    public static func note(in directory: URL) -> String? {
        guard let data = FileManager.default.contents(atPath: directory.appending(path: noteFileName).path) else { return nil }
        let note = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return note.isEmpty ? nil : note
    }

    /// The recognised text in `directory`, or nil before the `transcribed` stage wrote it.
    public static func recognizedText(in directory: URL) -> String? {
        FileManager.default.contents(atPath: directory.appending(path: recognizedTextFileName).path)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    /// True when the pasteboard or file type `identifier` (a UTI such as
    /// `public.png`) is an image that ``normalizedPNG(_:)`` can read. Checking a
    /// pasteboard's type list with it reads no contents, so it never triggers
    /// macOS's pasteboard-access alert.
    public static func isImageType(_ identifier: String) -> Bool {
        guard let type = UTType(identifier), type.conforms(to: .image) else { return false }
        return (CGImageSourceCopyTypeIdentifiers() as? [String] ?? []).contains { UTType($0).map(type.conforms(to:)) ?? false }
    }

    /// The pasteboard type of a copied file's URL (`public.file-url`).
    public static let fileURLType = UTType.fileURL.identifier

    /// The image bytes on a pasteboard whose type list is `types`, read only
    /// through `string` and `data` (which read contents, so call this only after
    /// the user asked). When a file was copied (`types` holds ``fileURLType``),
    /// only that file counts, and only when it is an image: Finder also puts the
    /// file's icon on the pasteboard as an image. Otherwise the first image type
    /// whose data is an image. Nil when there is no image.
    public static func pasteboardImage(
        types: [String], string: (String) -> String?, data: (String) -> Data?
    ) -> Data? {
        if types.contains(fileURLType) {
            guard let value = string(fileURLType), let url = URL(string: value), url.isFileURL, size(of: url) != nil
            else { return nil }
            return FileManager.default.contents(atPath: url.path)
        }
        for type in types where isImageType(type) {
            if let bytes = data(type), size(of: bytes) != nil { return bytes }
        }
        return nil
    }

    /// An image's pixel size.
    public struct Size: Sendable, Equatable, CustomStringConvertible {
        /// Width in pixels.
        public var width: Int
        /// Height in pixels.
        public var height: Int

        /// A size in pixels.
        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }

        /// "900×420".
        public var description: String { "\(width)×\(height)" }
    }

    /// The pixel size of the image file at `url` as it is displayed (after its
    /// orientation), or nil when it is not an image.
    public static func size(of url: URL) -> Size? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return displayedSize(source)
    }

    /// The pixel size of the image in `data` as it is displayed (after its
    /// orientation), or nil when it is not an image. Reads only the header.
    public static func size(of data: Data) -> Size? {
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return displayedSize(source)
    }

    /// A preview of the image file at `url`, upright, at most `maxPixelSize`
    /// pixels on its longer side (never enlarged), or nil when it is not an image.
    public static func thumbnail(of url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(source, maxPixelSize: maxPixelSize)
    }

    /// A preview of the image in `data`, upright, at most `maxPixelSize`
    /// pixels on its longer side (never enlarged), or nil when it is not an image.
    public static func thumbnail(of data: Data, maxPixelSize: Int) -> CGImage? {
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(source, maxPixelSize: maxPixelSize)
    }

    private static func thumbnail(_ source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        guard let size = displayedSize(source) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, min(maxPixelSize, max(size.width, size.height))),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// `data` as PNG, upright: an image in any format ImageIO reads (PNG,
    /// TIFF, JPEG, HEIC, ...). A PNG without a rotation is kept byte for byte;
    /// anything else is decoded (the first frame), turned upright by its
    /// orientation and encoded as PNG. Throws ``ObserverError/invalidValue(_:)``
    /// for data that is not an image.
    public static func normalizedPNG(_ data: Data) throws -> (png: Data, size: Size) {
        let notAnImage = ObserverError.invalidValue("the data is not an image (PNG, TIFF, JPEG, HEIC or another format macOS reads)")
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetCount(source) > 0, let type = CGImageSourceGetType(source),
            UTType(type as String)?.conforms(to: .image) == true, let size = displayedSize(source)
        else { throw notAnImage }
        if (type as String) == UTType.png.identifier, orientation(source) == 1 { return (data, size) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(size.width, size.height),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw notAnImage }
        return (try png(image), Size(width: image.width, height: image.height))
    }

    /// `image` encoded as PNG.
    public static func png(_ image: CGImage) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw ObserverError.io("cannot create a PNG encoder")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ObserverError.io("cannot encode the image as PNG") }
        return output as Data
    }

    private static func orientation(_ source: CGImageSource) -> Int {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    }

    private static func displayedSize(_ source: CGImageSource) -> Size? {
        guard CGImageSourceGetCount(source) > 0,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, width > 0, height > 0
        else { return nil }
        // Orientations 5...8 turn the image a quarter.
        return (5...8).contains(orientation(source)) ? Size(width: height, height: width) : Size(width: width, height: height)
    }
}
