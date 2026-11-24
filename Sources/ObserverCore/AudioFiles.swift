import AVFoundation
import Foundation

/// Audio file helpers for the processing pipeline: reading file information,
/// converting any AVFoundation-readable file to the 16 kHz mono 16-bit WAV the
/// recorder writes, and cutting time ranges out of a file.
public enum AudioFiles {
    /// Sample rate of every WAV Observer writes.
    public static let targetSampleRate: Double = 16_000

    public struct Info: Sendable, Equatable {
        public var sampleRate: Double
        public var channels: Int
        public var frames: Int64
        public var durationSeconds: Double { sampleRate > 0 ? Double(frames) / sampleRate : 0 }
    }

    /// Reads the format and length of an audio file.
    public static func info(of url: URL) throws -> Info {
        let file = try open(url)
        return Info(
            sampleRate: file.fileFormat.sampleRate, channels: Int(file.fileFormat.channelCount), frames: file.length)
    }

    /// Converts `input` (WAV, AIFF, CAF, M4A, MP3, ...) to a 16 kHz mono 16-bit WAV at
    /// `output`, mixing all channels down. Returns the written file's information.
    @discardableResult
    public static func convertToWAV(input: URL, output: URL) throws -> Info {
        let file = try open(input)
        return try convert(file: file, startFrame: 0, frameCount: file.length, output: output)
    }

    /// Writes the part of `input` between `start` and `end` seconds (file time,
    /// clamped to the file) as a 16 kHz mono 16-bit WAV at `output`.
    @discardableResult
    public static func slice(input: URL, from start: Double, to end: Double, output: URL) throws -> Info {
        let file = try open(input)
        let rate = file.processingFormat.sampleRate
        let first = max(0, min(file.length, Int64((max(0, start) * rate).rounded())))
        let last = max(first, min(file.length, Int64((max(0, end) * rate).rounded())))
        return try convert(file: file, startFrame: first, frameCount: last - first, output: output)
    }

    private static func open(_ url: URL) throws -> AVAudioFile {
        do {
            return try AVAudioFile(forReading: url)
        } catch {
            throw ObserverError.io("cannot read audio file \(url.path): \(error.localizedDescription)")
        }
    }

    private static func convert(file: AVAudioFile, startFrame: Int64, frameCount: Int64, output: URL) throws -> Info {
        let inputFormat = file.processingFormat
        guard
            let outputFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate, channels: 1, interleaved: false),
            let converter = AVAudioConverter(from: inputFormat, to: outputFormat)
        else {
            throw ObserverError.io("cannot convert \(file.url.lastPathComponent) from \(inputFormat)")
        }
        converter.downmix = true
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        file.framePosition = startFrame

        let writer = try PCM16WAVFile(url: output, sampleRate: Int(targetSampleRate))
        var remaining = frameCount
        let chunk: AVAudioFrameCount = 16_384
        var readError: Error?
        var finished = false
        while !finished {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: chunk) else {
                throw ObserverError.io("cannot allocate an audio buffer")
            }
            var conversionError: NSError?
            let status = converter.convert(to: buffer, error: &conversionError) { packets, inputStatus in
                guard remaining > 0, readError == nil else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                let count = AVAudioFrameCount(min(Int64(packets), remaining, Int64(chunk)))
                guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: count) else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: input, frameCount: count)
                } catch {
                    readError = error
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if input.frameLength == 0 {
                    remaining = 0
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                remaining -= Int64(input.frameLength)
                inputStatus.pointee = .haveData
                return input
            }
            if status == .error {
                throw ObserverError.io("audio conversion failed: \(conversionError?.localizedDescription ?? "unknown")")
            }
            if let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                try writer.append(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            }
            finished = status == .endOfStream || (status == .inputRanDry && remaining <= 0)
        }
        if let readError { throw ObserverError.io("cannot read \(file.url.path): \(readError.localizedDescription)") }
        try writer.finish()
        return Info(sampleRate: targetSampleRate, channels: 1, frames: writer.frames)
    }
}

/// A minimal mono 16-bit PCM WAV writer; the header is completed by ``finish()``.
package final class PCM16WAVFile {
    private let handle: FileHandle
    private let sampleRate: Int
    /// Frames written so far.
    package private(set) var frames: Int64 = 0

    /// Creates the file (and its directory) with a header for no frames yet.
    package init(url: URL, sampleRate: Int) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: url.path, contents: Self.header(sampleRate: sampleRate, frames: 0))
        else {
            throw ObserverError.io("cannot create \(url.path)")
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        self.sampleRate = sampleRate
    }

    /// Appends samples in -1...1, clipped, as 16-bit PCM.
    package func append(_ samples: UnsafeBufferPointer<Float>) throws {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for (index, sample) in samples.enumerated() {
                out[index] = Int16(littleEndian: Int16((max(-1, min(1, sample)) * 32767).rounded()))
            }
        }
        try handle.write(contentsOf: data)
        frames += Int64(samples.count)
    }

    /// Writes the final header and closes the file.
    package func finish() throws {
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Self.header(sampleRate: sampleRate, frames: frames))
        try handle.synchronize()
        try handle.close()
    }

    static func header(sampleRate: Int, frames: Int64) -> Data {
        let dataSize = UInt32(clamping: frames * 2)
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36) &+ dataSize)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))  // PCM
        append(UInt16(1))  // mono
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(dataSize)
        return data
    }
}
