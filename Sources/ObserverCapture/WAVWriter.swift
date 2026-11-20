import Foundation

/// Writes 16-bit little-endian PCM WAV files incrementally and crash-tolerantly.
///
/// The RIFF and data chunk sizes in the 44-byte header are rewritten after every
/// append, so if the process dies the file on disk is a valid WAV that ends at the
/// last completed append (at most one drain interval, about 100 ms, is lost).
/// The file is fsynced every few seconds to survive a power loss as well, and
/// ``repairHeader(at:)`` fixes the sizes of a file whose header is stale.
public final class WAVWriter {
    public static let headerSize = 44

    public let url: URL
    public let sampleRate: Int
    public let channels: Int
    public private(set) var frames: Int64 = 0

    private var fd: Int32
    private var lastSync = Date()
    private let syncInterval: TimeInterval

    /// Creates (or truncates) the file and writes a header for an empty data chunk.
    public init(url: URL, sampleRate: Int = 16_000, channels: Int = 1, syncInterval: TimeInterval = 5) throws {
        self.url = url
        self.sampleRate = sampleRate
        self.channels = channels
        self.syncInterval = syncInterval
        fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw CaptureError("cannot create \(url.path): \(String(cString: strerror(errno)))") }
        let header = Self.header(sampleRate: sampleRate, channels: channels, dataBytes: 0)
        try header.withUnsafeBytes { try writeAll(fd: fd, $0, offset: 0) }
    }

    deinit { close() }

    /// Appends interleaved samples (`count` must be a multiple of `channels`).
    public func append(_ samples: UnsafeBufferPointer<Int16>) throws {
        guard fd >= 0, !samples.isEmpty else { return }
        let offset = off_t(Self.headerSize) + off_t(frames) * off_t(channels * 2)
        // Samples are host-endian Int16; every supported Mac is little-endian, as WAV requires.
        try writeAll(fd: fd, UnsafeRawBufferPointer(samples), offset: offset)
        frames += Int64(samples.count / channels)
        try updateSizes()
        if Date().timeIntervalSince(lastSync) >= syncInterval {
            fsync(fd)
            lastSync = Date()
        }
    }

    public func append(_ samples: [Int16]) throws {
        try samples.withUnsafeBufferPointer { try append($0) }
    }

    /// Appends `count` frames of digital silence.
    public func appendSilence(frames count: Int64) throws {
        var remaining = count
        let block = [Int16](repeating: 0, count: 16_000 * channels)
        while remaining > 0 {
            let n = Int(min(remaining, Int64(16_000)))
            try block.withUnsafeBufferPointer { try append(UnsafeBufferPointer(rebasing: $0[0..<(n * channels)])) }
            remaining -= Int64(n)
        }
    }

    public func close() {
        guard fd >= 0 else { return }
        try? updateSizes()
        fsync(fd)
        Darwin.close(fd)
        fd = -1
    }

    private func updateSizes() throws {
        let dataBytes = UInt32(clamping: frames * Int64(channels * 2))
        var riff = (dataBytes &+ 36).littleEndian
        var data = dataBytes.littleEndian
        try withUnsafeBytes(of: &riff) { try writeAll(fd: fd, $0, offset: 4) }
        try withUnsafeBytes(of: &data) { try writeAll(fd: fd, $0, offset: 40) }
    }

    static func header(sampleRate: Int, channels: Int, dataBytes: UInt32) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36) &+ dataBytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))  // PCM
        append(UInt16(channels))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * channels * 2))
        append(UInt16(channels * 2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(dataBytes)
        return data
    }

    /// Facts read from a WAV header written by this class.
    public struct Info: Equatable, Sendable {
        public var sampleRate: Int
        public var channels: Int
        public var frames: Int64
    }

    /// Reads the header of a 16-bit PCM WAV written by ``WAVWriter``.
    public static func readInfo(at url: URL) throws -> Info {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: headerSize), header.count == headerSize,
            header.prefix(4) == Data("RIFF".utf8), header[8..<12] == Data("WAVE".utf8),
            header[36..<40] == Data("data".utf8)
        else { throw CaptureError("\(url.lastPathComponent) is not a WAV file written by Observer") }
        func u16(_ at: Int) -> Int { Int(header[at]) | Int(header[at + 1]) << 8 }
        func u32(_ at: Int) -> Int64 { (0..<4).reduce(Int64(0)) { $0 | Int64(header[at + $1]) << (8 * $1) } }
        let channels = max(u16(22), 1)
        return Info(sampleRate: Int(u32(24)), channels: channels, frames: u32(40) / Int64(channels * 2))
    }

    /// Rewrites the size fields from the actual file length (dropping a trailing
    /// partial frame) and returns the number of complete frames.
    @discardableResult
    public static func repairHeader(at url: URL) throws -> Int64 {
        let info = try readInfo(at: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let frameBytes = Int64(info.channels * 2)
        let frames = max(0, size - Int64(headerSize)) / frameBytes
        let dataBytes = UInt32(clamping: frames * frameBytes)
        let fd = open(url.path, O_RDWR)
        guard fd >= 0 else { throw CaptureError("cannot open \(url.path): \(String(cString: strerror(errno)))") }
        defer { Darwin.close(fd) }
        ftruncate(fd, off_t(headerSize) + off_t(dataBytes))
        var riff = (dataBytes &+ 36).littleEndian
        var data = dataBytes.littleEndian
        try withUnsafeBytes(of: &riff) { try writeAll(fd: fd, $0, offset: 4) }
        try withUnsafeBytes(of: &data) { try writeAll(fd: fd, $0, offset: 40) }
        fsync(fd)
        return frames
    }
}

private func writeAll(fd: Int32, _ buffer: UnsafeRawBufferPointer, offset: off_t) throws {
    guard let base = buffer.baseAddress else { return }
    var written = 0
    while written < buffer.count {
        let result = pwrite(fd, base + written, buffer.count - written, offset + off_t(written))
        if result < 0 {
            if errno == EINTR { continue }
            throw CaptureError("write failed: \(String(cString: strerror(errno)))")
        }
        written += result
    }
}

public struct CaptureError: Error, CustomStringConvertible, LocalizedError, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
    public var errorDescription: String? { description }
}
