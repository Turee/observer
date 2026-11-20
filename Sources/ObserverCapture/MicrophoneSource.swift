@preconcurrency import AVFAudio
import Foundation

/// Captures the default input device with AVAudioEngine.
///
/// Uses the macOS 27 `installAudioTap(onBus:bufferSize:format:tapProvider:)`,
/// which replaces the deprecated `installTap(onBus:bufferSize:format:block:)` and
/// hands over a Sendable `AVReadOnlyAudioPCMBuffer`. The tap block runs on an
/// AVAudioEngine-internal thread; it only down-mixes into the track's ring.
/// A fresh engine is created for every start, so a rebuild after a device or
/// format change always binds to the current default input device.
final class MicrophoneSource: @unchecked Sendable {
    // @unchecked Sendable: start/stop are only called from the recorder's control queue.

    private var engine: AVAudioEngine?
    private var observer: (any NSObjectProtocol)?
    private(set) var formatDescription = ""

    var isRunning: Bool { engine?.isRunning ?? false }

    /// - Parameter onConfigurationChange: called (on an arbitrary thread) when the
    ///   engine reports that its I/O configuration changed and it has stopped.
    func start(
        ring: ChunkRing, generation: Int, log: CaptureLog,
        onConfigurationChange: @escaping @Sendable () -> Void
    ) throws {
        stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw CaptureError("the default input device has no usable format (\(format))")
        }
        guard format.commonFormat == .pcmFormatFloat32 else {
            throw CaptureError("unexpected microphone format \(format)")
        }
        let sampleRate = format.sampleRate
        formatDescription = "\(sampleRate) Hz, \(format.channelCount) ch"
        log.write("mic: input format \(formatDescription)")

        // AVAudioEngine accepts 100-400 ms; ~100 ms keeps meters responsive.
        let bufferSize = AVAudioFrameCount(sampleRate / 10)
        try input.installAudioTap(onBus: 0, bufferSize: bufferSize, format: format) { buffer, when in
            let time =
                when.isHostTimeValid ? HostClock.continuousSeconds(hostTime: when.hostTime) : HostClock.now()
            buffer.withUnsafeAudioBufferList { list in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
                let frames = buffer.frameLength
                guard buffers.count > 0, frames > 0 else { return }
                withUnsafeTemporaryAllocation(of: UnsafePointer<Float>.self, capacity: buffers.count) { pointers in
                    var count = 0
                    for audioBuffer in buffers {
                        guard let data = audioBuffer.mData else { continue }
                        pointers[count] = UnsafePointer(data.assumingMemoryBound(to: Float.self))
                        count += 1
                    }
                    guard count > 0 else { return }
                    let interleaved = count == 1 ? max(Int(buffers[0].mNumberChannels), 1) : 1
                    ring.push(
                        channelPointers: UnsafeBufferPointer(rebasing: pointers[0..<count]),
                        interleavedChannels: interleaved, frameCount: frames, sampleRate: sampleRate,
                        time: time, generation: generation)
                }
            }
        }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in onConfigurationChange() }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            throw CaptureError("starting the microphone failed: \(error.localizedDescription)")
        }
        self.engine = engine
    }

    /// Stops the engine and removes the tap. Idempotent.
    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }

    deinit { stop() }
}
