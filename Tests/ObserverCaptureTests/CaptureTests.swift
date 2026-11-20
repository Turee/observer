import AVFAudio
import Foundation
import ObserverCore
import Testing

@testable import ObserverCapture

final class TempDir {
    let url: URL
    init() {
        url = FileManager.default.temporaryDirectory.appending(path: "observer-capture-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

@Suite struct WAVWriterTests {
    @Test func headerIsValidAfterEveryAppend() throws {
        let dir = TempDir()
        let url = dir.url.appending(path: "t.wav")
        let writer = try WAVWriter(url: url)
        try writer.append([Int16](repeating: 1000, count: 1600))
        // Without close(): the header must already describe the data (crash tolerance).
        #expect(try WAVWriter.readInfo(at: url) == .init(sampleRate: 16_000, channels: 1, frames: 1600))
        try writer.appendSilence(frames: 40_000)
        #expect(try WAVWriter.readInfo(at: url).frames == 41_600)
        writer.close()

        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 16_000)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.length == 41_600)
        let settings = file.fileFormat.settings
        #expect(settings[AVLinearPCMBitDepthKey] as? Int == 16)
    }

    @Test func repairFixesStaleHeaderAndPartialFrame() throws {
        let dir = TempDir()
        let url = dir.url.appending(path: "t.wav")
        let writer = try WAVWriter(url: url)
        try writer.append([Int16](repeating: 7, count: 100))
        writer.close()
        // Simulate a crash between a data write and the header update, mid-sample.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 1, count: 2 * 50 + 1))
        try handle.close()
        #expect(try WAVWriter.readInfo(at: url).frames == 100)
        #expect(try WAVWriter.repairHeader(at: url) == 150)
        #expect(try WAVWriter.readInfo(at: url).frames == 150)
        #expect(try AVAudioFile(forReading: url).length == 150)
    }
}

@Suite struct ChunkRingTests {
    @Test func downmixesInterleavedAndPlanar() {
        let ring = ChunkRing(slotCount: 4, slotCapacity: 8)
        let interleaved: [Float] = [1, 0, 0.5, 0.5, -1, 1]  // 3 stereo frames
        interleaved.withUnsafeBufferPointer { buffer in
            var pointer = buffer.baseAddress!
            withUnsafePointer(to: &pointer) { pointers in
                ring.push(
                    channelPointers: UnsafeBufferPointer(start: pointers, count: 1), interleavedChannels: 2,
                    frameCount: 3, sampleRate: 48_000, time: 1, generation: 0)
            }
        }
        let left: [Float] = [1, 1]
        let right: [Float] = [0, -1]
        left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in
                let pointers = [l.baseAddress!, r.baseAddress!]
                pointers.withUnsafeBufferPointer {
                    ring.push(channelPointers: $0, interleavedChannels: 1, frameCount: 2, sampleRate: 44_100, time: 2, generation: 1)
                }
            }
        }
        var chunks: [([Float], Double, Double, Int)] = []
        ring.drain { chunks.append((Array($0.samples), $0.sampleRate, $0.time, $0.generation)) }
        #expect(chunks.count == 2)
        #expect(chunks[0].0 == [0.5, 0.5, 0])
        #expect(chunks[0].1 == 48_000)
        #expect(chunks[1].0 == [0.5, 0])
        #expect(chunks[1].3 == 1)
    }

    @Test func splitsLargeBuffersAndDropsWhenFull() {
        let ring = ChunkRing(slotCount: 2, slotCapacity: 4)
        let samples = [Float](repeating: 0.25, count: 10)
        samples.withUnsafeBufferPointer { buffer in
            [buffer.baseAddress!].withUnsafeBufferPointer {
                ring.push(channelPointers: $0, interleavedChannels: 1, frameCount: 10, sampleRate: 4, time: 0, generation: 0)
            }
        }
        var times: [Double] = []
        var total = 0
        ring.drain {
            times.append($0.time)
            total += $0.samples.count
        }
        #expect(total == 8)
        #expect(times == [0, 1])  // second slot starts 4 frames (1 s at 4 Hz) later
        #expect(ring.droppedFrames.load(ordering: .relaxed) == 2)
    }
}

@Suite struct TrackPipelineTests {
    /// Pushes `seconds` of a 440 Hz tone at `rate`, in 10 ms buffers, starting at `start`.
    func pushTone(_ pipeline: TrackPipeline, rate: Double, start: Double, seconds: Double, generation: Int) {
        let frames = Int(rate / 100)
        var buffer = [Float](repeating: 0, count: frames)
        var time = start
        var phase = 0.0
        for _ in 0..<Int(seconds * 100) {
            for index in 0..<frames {
                buffer[index] = Float(0.5 * sin(phase))
                phase += 2 * .pi * 440 / rate
            }
            buffer.withUnsafeBufferPointer { b in
                [b.baseAddress!].withUnsafeBufferPointer {
                    pipeline.ring.push(channelPointers: $0, interleavedChannels: 1, frameCount: frames, sampleRate: rate, time: time, generation: generation)
                }
            }
            time += Double(frames) / rate
            // Let the writer keep up with the small test ring.
            if Int(time * 100) % 50 == 0 { pipeline.queue.sync {} ; Thread.sleep(forTimeInterval: 0.12) }
        }
    }

    @Test func resamplesPadsGapsAndRecordsOffset() throws {
        let dir = TempDir()
        let log = CaptureLog(directory: dir.url)
        let offsets = OffsetBox()
        let pipeline = TrackPipeline(role: .system, directory: dir.url, sessionStart: 100, log: log) { _, offset in
            offsets.set(offset)
        }
        pipeline.start()
        pushTone(pipeline, rate: 48_000, start: 100.5, seconds: 1, generation: 0)
        // A rebuild after a 2 s outage, now at 44.1 kHz.
        pushTone(pipeline, rate: 44_100, start: 103.5, seconds: 1, generation: 1)
        let result = pipeline.finish()
        log.close()

        #expect(result.error == nil)
        #expect(abs((result.startOffset ?? -1) - 0.5) < 1e-9)
        #expect(abs((offsets.value ?? -1) - 0.5) < 1e-9)
        // 1 s + 2 s gap + 1 s = 4 s at 16 kHz, within resampler latency.
        #expect(abs(Double(result.stats.frames) - 64_000) < 400)
        #expect(abs(Double(result.stats.paddedFrames) - 32_000) < 400)
        #expect(result.stats.peak > 0.45 && result.stats.peak <= 0.51)
        #expect(!result.stats.allZero)
        #expect(!result.stats.silent)
        let file = try AVAudioFile(forReading: dir.url.appending(path: "system.wav"))
        #expect(Int64(file.length) == result.stats.frames)
        let text = try String(contentsOf: log.url, encoding: .utf8)
        #expect(text.contains("padded"))
        #expect(text.contains("44100.0 Hz"))
    }

    /// Real meeting on 2026-11-20: with Bluetooth headphones in call mode the tap
    /// reported 48 kHz and delivered 24 kHz, and the track was stored at double
    /// speed with 0.21 s of silence after every 0.21 s of audio.
    @Test func convertsFromTheRateTheAudioArrivesAt() throws {
        let dir = TempDir()
        let log = CaptureLog(directory: dir.url)
        let pipeline = TrackPipeline(role: .system, directory: dir.url, sessionStart: 0, log: log) { _, _ in }
        pipeline.start()
        // 3 s of a 440 Hz tone sampled at 24 kHz, in 20 ms buffers that claim 48 kHz.
        var buffer = [Float](repeating: 0, count: 480)
        var phase = 0.0
        for cycle in 0..<150 {
            for index in 0..<480 {
                buffer[index] = Float(0.5 * sin(phase))
                phase += 2 * .pi * 440 / 24_000
            }
            buffer.withUnsafeBufferPointer { b in
                [b.baseAddress!].withUnsafeBufferPointer {
                    pipeline.ring.push(
                        channelPointers: $0, interleavedChannels: 1, frameCount: 480, sampleRate: 48_000,
                        time: Double(cycle) * 0.02, generation: 0)
                }
            }
            if cycle % 25 == 24 { pipeline.queue.sync {}; Thread.sleep(forTimeInterval: 0.12) }
        }
        let result = pipeline.finish()
        log.close()

        #expect(result.error == nil)
        #expect(result.stats.paddedFrames == 0)
        #expect(abs(Double(result.stats.frames) - 48_000) < 400)
        let text = try String(contentsOf: log.url, encoding: .utf8)
        #expect(text.contains("delivers 24000 Hz audio although it reports 48000 Hz"))
        #expect(!text.contains("padded"))
        // The tone is still 440 Hz: about 880 zero crossings per second.
        let data = try Data(contentsOf: dir.url.appending(path: "system.wav")).dropFirst(44)
        let pcm = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let second = pcm[16_000..<32_000]
        let crossings = zip(second, second.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        #expect(abs(crossings - 880) < 20)
    }

    @Test func rateEstimator() {
        var estimator = SourceRateEstimator(slotCapacity: 4096)
        #expect(estimator.measured() == nil)
        // 20 ms buffers of 480 frames: 24 kHz, whatever the source reports.
        for cycle in 0..<12 { estimator.add(frames: 480, time: 5 + Double(cycle) * 0.02, reported: 48_000) }
        let measured = estimator.measured()
        #expect(abs((measured ?? 0) - 24_000) < 1)
        #expect(SourceRateEstimator.verdict(reported: 48_000, measured: measured) == .corrected(24_000))
        #expect(SourceRateEstimator.verdict(reported: 24_000, measured: measured) == .reported)
        #expect(SourceRateEstimator.verdict(reported: 48_000, measured: nil) == .reported)
        #expect(SourceRateEstimator.verdict(reported: 48_000, measured: 47_000) == .reported)
        #expect(SourceRateEstimator.verdict(reported: 48_000, measured: 44_000) == .corrected(44_100))
        #expect(SourceRateEstimator.verdict(reported: 48_000, measured: 30_000) == .unexplained(30_000))
        #expect(estimator.change(from: 48_000) == nil)  // not enough evidence to change a running source

        // A 100 ms buffer of 4800 frames arrives as two chunks; the second has a computed time.
        var split = SourceRateEstimator(slotCapacity: 4096)
        for buffer in 0..<6 {
            let time = Double(buffer) * 0.1
            split.add(frames: 4096, time: time, reported: 48_000)
            split.add(frames: 704, time: time + 4096.0 / 48_000, reported: 48_000)
        }
        #expect(abs((split.measured() ?? 0) - 48_000) < 1)

        // One stalled cycle does not move the median.
        var stalled = SourceRateEstimator(slotCapacity: 4096)
        var time = 0.0
        for cycle in 0..<120 {
            stalled.add(frames: 480, time: time, reported: 48_000)
            time += cycle == 60 ? 0.5 : 0.01
        }
        #expect(abs((stalled.measured() ?? 0) - 48_000) < 1)
        #expect(stalled.change(from: 48_000) == nil)
        #expect(stalled.change(from: 24_000) == 48_000)
    }

    /// Review finding: stop padded up to the stop time before draining what was
    /// still in the ring, so the last audio landed after the silence.
    @Test func paddingAtStopDrainsTheRingFirst() throws {
        let dir = TempDir()
        let log = CaptureLog(directory: dir.url)
        let pipeline = TrackPipeline(role: .mic, directory: dir.url, sessionStart: 0, log: log) { _, _ in }
        let tone = [Float](repeating: 0.5, count: 1600)
        func push(_ time: Double) {
            tone.withUnsafeBufferPointer { b in
                [b.baseAddress!].withUnsafeBufferPointer {
                    pipeline.ring.push(channelPointers: $0, interleavedChannels: 1, frameCount: 1600, sampleRate: 16_000, time: time, generation: 0)
                }
            }
        }
        pipeline.start()
        push(0)
        Thread.sleep(forTimeInterval: 0.25)  // the timer drains the first chunk
        for index in 1...4 { push(Double(index) * 0.1) }  // 0.1-0.5 s still in the ring
        pipeline.padUpTo(time: 0.9)
        let result = pipeline.finish()
        log.close()
        #expect(result.stats.frames == 14_400)  // 0.9 s: audio to 0.5 s, then silence
        let data = try Data(contentsOf: dir.url.appending(path: "mic.wav")).dropFirst(44)
        let pcm = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        #expect(pcm[1600..<8000].allSatisfy { $0 != 0 })
        #expect(pcm[8000...].allSatisfy { $0 == 0 })
    }

    @Test func allZeroInputIsDetected() {
        let dir = TempDir()
        let log = CaptureLog(directory: dir.url)
        let pipeline = TrackPipeline(role: .system, directory: dir.url, sessionStart: 0, log: log) { _, _ in }
        pipeline.start()
        let zeros = [Float](repeating: 0, count: 4800)
        for index in 0..<40 {
            zeros.withUnsafeBufferPointer { b in
                [b.baseAddress!].withUnsafeBufferPointer {
                    pipeline.ring.push(channelPointers: $0, interleavedChannels: 1, frameCount: 4800, sampleRate: 48_000, time: Double(index) * 0.1, generation: 0)
                }
            }
            if index % 10 == 9 { Thread.sleep(forTimeInterval: 0.12) }
        }
        let result = pipeline.finish()
        #expect(result.stats.allZero)
        #expect(result.stats.silent)
        #expect(SystemAudioPermissionHint.evaluate(result.stats) == .probablyNotPermitted)
        var short = TrackStats()
        short.frames = 16_000
        #expect(SystemAudioPermissionHint.evaluate(short) == .unknown)
        short.allZero = false
        #expect(SystemAudioPermissionHint.evaluate(short) == .permitted)
    }
}

final class OffsetBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Double?
    var value: Double? { lock.withLock { stored } }
    func set(_ value: Double) { lock.withLock { stored = value } }
}

@Suite struct RecoveryTests {
    @Test func interruptedSessionIsRecovered() throws {
        let dir = TempDir()
        let paths = ObserverPaths(root: dir.url)
        let store = SessionStore(paths: paths)
        let profile = try ProfileID("work")
        var meta = try store.create(profile: profile, kind: .meeting, title: "Crashed")
        meta.mark(.recorded, .running)
        try store.update(meta)
        let directory = store.directory(for: meta)

        // What a killed recorder leaves behind: WAVs with a stale header and the sidecar.
        for (role, frames) in [(TrackRole.mic, 32_000), (.system, 16_000)] {
            let writer = try WAVWriter(url: directory.appending(path: role.fileName))
            try writer.append([Int16](repeating: 100, count: frames))
            writer.close()
            let handle = try FileHandle(forWritingTo: directory.appending(path: role.fileName))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(count: 3200))  // 100 ms written after the last header update
            try handle.close()
        }
        var deadPID: Int32 = 99_999
        while kill(deadPID, 0) == 0 || errno == EPERM { deadPID -= 1 }
        let state = CaptureState(
            pid: deadPID, processStartTime: nil, active: true, startedAt: meta.startedAt,
            tracks: [
                TrackInfo(role: .mic, file: "mic.wav", sampleRate: 16_000, channels: 1, startOffsetSeconds: 0.2, frames: 0),
                TrackInfo(role: .system, file: "system.wav", sampleRate: 16_000, channels: 1, startOffsetSeconds: 0.4, frames: 0),
            ])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(state).write(to: directory.appending(path: CaptureState.fileName))

        // A session owned by a live process is left alone.
        var live = try store.create(profile: profile, kind: .meeting)
        live.mark(.recorded, .running)
        try store.update(live)
        let liveState = CaptureState(
            pid: getppid(), processStartTime: CaptureRecovery.startTime(of: getppid()), active: true,
            startedAt: live.startedAt, tracks: [])
        try encoder.encode(liveState).write(to: store.directory(for: live).appending(path: CaptureState.fileName))

        // Review finding: a live process that merely reuses the recorder's pid
        // (different start time) must not block recovery forever.
        var reused = try store.create(profile: profile, kind: .meeting)
        reused.mark(.recorded, .running)
        try store.update(reused)
        let reusedState = CaptureState(
            pid: getppid(), processStartTime: 1_000, active: true, startedAt: reused.startedAt, tracks: [])
        try encoder.encode(reusedState).write(to: store.directory(for: reused).appending(path: CaptureState.fileName))

        let outcomes = try CaptureRecovery.recoverInterruptedSessions(store: store, profile: profile)
        #expect(Set(outcomes.map(\.sessionID)) == [meta.id, reused.id])
        let recovered = try store.load(profile: profile, id: meta.id)
        #expect(recovered.status.recorded.state == .done)
        #expect(recovered.track(.mic)?.frames == 33_600)
        #expect(recovered.track(.mic)?.startOffsetSeconds == 0.2)
        #expect(recovered.track(.system)?.frames == 17_600)
        #expect(recovered.endedAt != nil)
        #expect(try store.load(profile: profile, id: live.id).status.recorded.state == .running)
        // Idempotent.
        #expect(try CaptureRecovery.recoverInterruptedSessions(store: store, profile: profile).isEmpty)
    }

    @Test func summaryAppliesToMeta() throws {
        var meta = SessionMeta(id: try SessionID("20260101-000000-meeting-abcdef"), profileID: try ProfileID("p"), kind: .meeting, title: "", startedAt: Date())
        var stats = TrackStats()
        stats.frames = 16_000
        let summary = CaptureSummary(
            startedAt: meta.startedAt, endedAt: meta.startedAt.addingTimeInterval(1),
            tracks: [
                .init(role: .mic, info: TrackInfo(role: .mic, file: "mic.wav", sampleRate: 16_000, channels: 1, startOffsetSeconds: 0.1, frames: 16_000), stats: stats, error: nil),
                .init(role: .system, info: nil, stats: TrackStats(), error: "tap failed"),
            ],
            systemAudioHint: .unknown)
        summary.apply(to: &meta)
        #expect(meta.tracks.count == 1)
        #expect(meta.status.recorded.state == .done)
        #expect(meta.status.recorded.error == "system: tap failed")
        #expect(meta.endedAt == summary.endedAt.roundedToMilliseconds)
    }
}
