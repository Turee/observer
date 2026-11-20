@preconcurrency import AVFAudio
import Foundation
import ObserverCore
import Synchronization

/// Live level of one track, for UI meters. Values are linear amplitudes 0...1.
public struct TrackLevel: Sendable, Equatable {
    public var rms: Float
    public var peak: Float
    public init(rms: Float = 0, peak: Float = 0) {
        self.rms = rms
        self.peak = peak
    }
}

/// Whole-recording statistics of one track, computed on the written 16 kHz samples.
public struct TrackStats: Sendable, Equatable, Codable {
    public var frames: Int64 = 0
    /// Frames of silence inserted to bridge gaps (rebuilds, sleep, dropped buffers).
    public var paddedFrames: Int64 = 0
    public var rms: Double = 0
    public var peak: Double = 0
    /// True when no written sample exceeds -66 dBFS (about 0.0005).
    public var silent: Bool { peak < 0.0005 }
    /// True when every captured sample was exactly zero, as a denied system-audio tap delivers.
    public var allZero: Bool = true

    public init() {}
}

/// Consumer half of a track: drains the ring on its own queue, resamples to
/// 16 kHz mono, pads timeline gaps with silence, writes the WAV and keeps levels.
///
/// The rate a source reports is checked against the rate its buffers arrive at
/// (``SourceRateEstimator``): the first buffers of every source are held for a
/// fraction of a second until that is known, then converted with the real rate.
final class TrackPipeline: @unchecked Sendable {
    // @unchecked Sendable: all mutable state below is confined to `queue`, except
    // `published`, which is guarded by a Mutex.

    static let outputRate = 16_000.0
    /// A gap shorter than this is treated as clock jitter and not padded.
    static let padThreshold = 0.2

    let role: TrackRole
    let ring = ChunkRing()
    let queue: DispatchQueue
    private let directory: URL
    private let sessionStart: Double
    private let log: CaptureLog
    private let onFirstFrame: @Sendable (TrackRole, Double) -> Void

    private var timer: DispatchSourceTimer?
    private var writer: WAVWriter?
    private var firstTime: Double?
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioFormat?
    private var generation = -1
    /// Chunks of a source whose real rate is still being measured.
    private struct HeldChunk {
        var samples: [Float]
        var time: Double
    }
    private var held: [HeldChunk] = []
    /// When the oldest held chunk arrived (``HostClock/now()``).
    private var heldSince: Double?
    /// How long chunks may wait for a verdict before the reported rate is used.
    static let holdLimit = 0.6
    private lazy var estimator = SourceRateEstimator(slotCapacity: ring.slotCapacity)
    private var sourceGeneration: Int?
    private var reportedRate = 0.0
    /// The rate the current source is converted from; nil while it is measured.
    private var sourceRate: Double?
    private var reportedDrops = 0
    private var sumSquares = 0.0
    private var stats = TrackStats()
    private var writeError: String?
    private let outputFormat: AVAudioFormat? = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: outputRate, channels: 1, interleaved: false)

    private struct Published {
        var level = TrackLevel()
        var stats = TrackStats()
        var startOffset: Double?
    }
    private let published = Mutex(Published())

    init(
        role: TrackRole, directory: URL, sessionStart: Double, log: CaptureLog,
        onFirstFrame: @escaping @Sendable (TrackRole, Double) -> Void
    ) {
        self.role = role
        self.directory = directory
        self.sessionStart = sessionStart
        self.log = log
        self.onFirstFrame = onFirstFrame
        queue = DispatchQueue(label: "observer.capture.\(role.rawValue)", qos: .userInitiated)
    }

    var fileURL: URL { directory.appending(path: role.fileName) }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.drain() }
        timer.resume()
        queue.sync { self.timer = timer }
    }

    /// Drains what is left, closes the file and returns the final statistics.
    func finish() -> (stats: TrackStats, startOffset: Double?, error: String?) {
        queue.sync {
            timer?.cancel()
            timer = nil
            drain()
            settleRate(force: true)
            writer?.close()
            writer = nil
            return (stats, firstTime.map { $0 - sessionStart }, writeError)
        }
    }

    var level: TrackLevel { published.withLock { $0.level } }
    var currentStats: TrackStats { published.withLock { $0.stats } }
    var startOffset: Double? { published.withLock { $0.startOffset } }

    /// Pads the track with silence up to the timeline position `time`. Used when a
    /// source stays down (for example during sleep) and at stop, so the file
    /// length keeps up. Audio still waiting in the ring is written first, so it
    /// keeps its place on the timeline and the silence follows it.
    func padUpTo(time: Double) {
        queue.async {
            self.drain()
            self.settleRate(force: true)
            self.pad(to: time, reason: "source unavailable")
        }
    }

    // MARK: Queue-confined work

    private func drain() {
        var chunkPeak: Float = 0
        var chunkSquares: Float = 0
        var chunkCount = 0
        ring.drain { chunk in
            guard !chunk.samples.isEmpty, chunk.sampleRate > 0 else { return }
            for sample in chunk.samples {
                chunkPeak = max(chunkPeak, abs(sample))
                chunkSquares += sample * sample
            }
            chunkCount += chunk.samples.count
            process(chunk)
        }
        if let heldSince, HostClock.now() - heldSince > Self.holdLimit { settleRate(force: true) }
        let dropped = ring.droppedFrames.load(ordering: .relaxed)
        if dropped > reportedDrops {
            log.write("\(role.rawValue): writer fell behind, dropped \(dropped - reportedDrops) source frames (gap will be padded)")
            reportedDrops = dropped
        }
        let level = TrackLevel(rms: chunkCount > 0 ? (chunkSquares / Float(chunkCount)).squareRoot() : 0, peak: chunkPeak)
        let snapshot = stats
        published.withLock {
            if chunkCount > 0 { $0.level = level }
            $0.stats = snapshot
        }
    }

    private func process(_ chunk: ChunkRing.Chunk) {
        if firstTime == nil {
            do {
                writer = try WAVWriter(url: fileURL)
            } catch {
                fail("cannot create \(role.fileName): \(error)")
                return
            }
            firstTime = chunk.time
            let offset = chunk.time - sessionStart
            published.withLock { $0.startOffset = offset }
            log.write("\(role.rawValue): first audio at +\(String(format: "%.3f", offset)) s, \(chunk.sampleRate) Hz source")
            onFirstFrame(role, offset)
        }
        if chunk.generation != sourceGeneration || chunk.sampleRate != reportedRate {
            // A new source: finish the previous one, then measure this one.
            settleRate(force: true)
            sourceGeneration = chunk.generation
            reportedRate = chunk.sampleRate
            sourceRate = nil
            estimator.reset()
        }
        estimator.add(frames: chunk.samples.count, time: chunk.time, reported: chunk.sampleRate)
        guard let rate = sourceRate else {
            held.append(HeldChunk(samples: Array(chunk.samples), time: chunk.time))
            if heldSince == nil { heldSince = HostClock.now() }
            settleRate(force: false)
            return
        }
        if let changed = estimator.change(from: rate) {
            log.write(
                "\(role.rawValue): the source now delivers \(Int(changed)) Hz audio although it reports \(Int(reportedRate)) Hz; converting from \(Int(changed)) Hz"
            )
            sourceRate = changed
            estimator.reset()
        }
        emit(chunk.samples, time: chunk.time, rate: sourceRate ?? rate)
    }

    /// Decides the rate of the source being measured and writes the chunks held
    /// for it. Without `force` it waits until there is enough evidence.
    private func settleRate(force: Bool) {
        guard sourceRate == nil, sourceGeneration != nil else { return }
        let measured = estimator.measured()
        guard measured != nil || force else { return }
        let rate: Double
        switch SourceRateEstimator.verdict(reported: reportedRate, measured: measured) {
        case .reported:
            rate = reportedRate
        case .corrected(let real):
            rate = real
            log.write(
                "\(role.rawValue): the source delivers \(Int(real)) Hz audio although it reports \(Int(reportedRate)) Hz; converting from \(Int(real)) Hz"
            )
        case .unexplained(let value):
            rate = reportedRate
            log.write(
                "\(role.rawValue): the source delivers about \(Int(value)) Hz but reports \(Int(reportedRate)) Hz; keeping \(Int(reportedRate)) Hz (the track may have gaps)"
            )
        }
        sourceRate = rate
        let chunks = held
        held = []
        heldSince = nil
        for chunk in chunks {
            chunk.samples.withUnsafeBufferPointer { emit($0, time: chunk.time, rate: rate) }
        }
    }

    /// Pads up to `time`, converts `samples` from `rate` and writes them.
    private func emit(_ samples: UnsafeBufferPointer<Float>, time: Double, rate: Double) {
        guard let sourceGeneration else { return }
        pad(to: time, reason: sourceGeneration != generation ? "source rebuilt" : "gap in source audio")
        if sourceGeneration != generation || converterInput?.sampleRate != rate {
            if generation >= 0, converterInput?.sampleRate != rate {
                log.write("\(role.rawValue): source sample rate is now \(rate) Hz")
            }
            generation = sourceGeneration
            makeConverter(sampleRate: rate)
        }
        write(convert(samples))
    }

    private func pad(to time: Double, reason: String) {
        guard let firstTime, let writer else { return }
        let expected = Int64(((time - firstTime) * Self.outputRate).rounded())
        let gap = expected - writer.frames
        guard Double(gap) > Self.padThreshold * Self.outputRate else { return }
        do {
            try writer.appendSilence(frames: gap)
            stats.frames = writer.frames
            stats.paddedFrames += gap
            log.write("\(role.rawValue): padded \(String(format: "%.2f", Double(gap) / Self.outputRate)) s of silence (\(reason))")
        } catch {
            fail("padding \(role.fileName) failed: \(error)")
        }
    }

    private func makeConverter(sampleRate: Double) {
        guard sampleRate != Self.outputRate else {
            converter = nil
            converterInput = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
            return
        }
        guard
            let input = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
            let outputFormat
        else {
            converterInput = nil
            converter = nil
            fail("no audio format for \(sampleRate) Hz")
            return
        }
        converterInput = input
        converter = AVAudioConverter(from: input, to: outputFormat)
        converter?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        if converter == nil { fail("no converter from \(sampleRate) Hz to 16 kHz") }
    }

    private func convert(_ samples: UnsafeBufferPointer<Float>) -> [Float] {
        guard let converterInput else { return [] }
        guard let converter else { return Array(samples) }
        guard let source = samples.baseAddress, let outputFormat,
            let input = AVAudioPCMBuffer(pcmFormat: converterInput, frameCapacity: AVAudioFrameCount(samples.count)),
            let inputChannel = input.floatChannelData?[0]
        else { return [] }
        input.frameLength = AVAudioFrameCount(samples.count)
        inputChannel.update(from: source, count: samples.count)
        let capacity = AVAudioFrameCount(Double(samples.count) * Self.outputRate / converterInput.sampleRate) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return [] }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error {
            fail("resampling failed: \(error?.localizedDescription ?? "unknown error")")
            return []
        }
        guard let channel = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    private func write(_ samples: [Float]) {
        guard let writer, !samples.isEmpty else { return }
        var pcm = [Int16](repeating: 0, count: samples.count)
        var peak = stats.peak
        for (index, sample) in samples.enumerated() {
            let clamped = max(-1, min(1, sample))
            pcm[index] = Int16((clamped * 32767).rounded())
            let magnitude = Double(abs(clamped))
            peak = max(peak, magnitude)
            sumSquares += magnitude * magnitude
            if sample != 0 { stats.allZero = false }
        }
        do {
            try writer.append(pcm)
        } catch {
            fail("writing \(role.fileName) failed: \(error)")
            return
        }
        stats.peak = peak
        stats.frames = writer.frames
        let written = writer.frames - stats.paddedFrames
        stats.rms = written > 0 ? (sumSquares / Double(written)).squareRoot() : 0
    }

    private func fail(_ message: String) {
        if writeError == nil { writeError = message }
        log.write("\(role.rawValue): ERROR \(message)")
    }
}
