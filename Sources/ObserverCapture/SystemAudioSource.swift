import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Counters the IO block updates, read when the source stops (diagnostics for capture.log).
final class IODiagnostics: Sendable {
    let cycles = Atomic<Int>(0)
    let emptyCycles = Atomic<Int>(0)
    let lastByteSize = Atomic<Int>(0)
    let lastBufferCount = Atomic<Int>(0)
}

/// Captures everything the Mac plays, through a Core Audio process tap.
///
/// A global stereo tap (no process exclusions, see `excludeOwnProcess`) is attached to a
/// private aggregate device whose clock is the current default output device.
/// The HAL runs the IO block synchronously within each IO cycle (dispatched onto
/// a dedicated queue); it only copies the frames into the track's ``ChunkRing``.
///
/// Creating the tap is what triggers the system-audio permission prompt
/// (NSAudioCaptureUsageDescription). When access is denied the tap still
/// delivers buffers, but every sample is zero.
final class SystemAudioSource: @unchecked Sendable {
    // @unchecked Sendable: start/stop are only called from the recorder's control
    // queue; the IOProc block captures only the ring and immutable values.

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var channelPointers: UnsafeMutablePointer<UnsafePointer<Float>>?
    private(set) var outputDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private(set) var formatDescription = ""
    private(set) var tapObjectID = AudioObjectID(kAudioObjectUnknown)
    /// The HAL dispatches the IO block synchronously onto this queue within each IO cycle.
    private let ioQueue = DispatchQueue(label: "observer.capture.system.io", qos: .userInteractive)

    /// See the comment in `build`: excluding ourselves stops the tap's IO on macOS 27.2.
    static let excludeOwnProcess = false

    var isRunning: Bool { procID != nil }

    /// Builds the tap and aggregate device and starts the IOProc.
    func start(ring: ChunkRing, generation: Int, log: CaptureLog) throws {
        stop()
        do {
            try build(ring: ring, generation: generation, log: log)
        } catch {
            stop()
            throw error
        }
    }

    private func build(ring: ChunkRing, generation: Int, log: CaptureLog) throws {
        // Observer's own process is deliberately NOT in the exclusion list. On
        // macOS 27.2 (verified 2026-11-19 with the signed bundle) a global tap that
        // excludes the process owning the aggregate device never runs its IOProc:
        // AudioDeviceStart succeeds but zero IO cycles arrive. Observer plays no
        // audio, so a global tap without exclusions captures the same content.
        let excluded: [AudioObjectID] = Self.excludeOwnProcess
            ? CoreAudioHelpers.processObject(pid: getpid()).map { [$0] } ?? [] : []
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.uuid = UUID()
        description.name = "Observer system audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { throw CaptureError("AudioHardwareCreateProcessTap failed: \(status)") }
        tapObjectID = tapID

        outputDeviceID = try CoreAudioHelpers.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        let outputUID = try CoreAudioHelpers.deviceUID(outputDeviceID)
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Observer system audio",
            kAudioAggregateDeviceUIDKey: "dev.ture.observer.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                ]
            ],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { throw CaptureError("AudioHardwareCreateAggregateDevice failed: \(status)") }

        var address = CoreAudioHelpers.address(kAudioTapPropertyFormat)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        guard status == noErr else { throw CaptureError("reading the tap format failed: \(status)") }
        guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            format.mBitsPerChannel == 32, format.mSampleRate > 0, format.mChannelsPerFrame > 0
        else { throw CaptureError("unsupported tap format: \(format)") }

        let sampleRate = format.mSampleRate
        let channelCount = Int(format.mChannelsPerFrame)
        let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        formatDescription = "\(sampleRate) Hz, \(channelCount) ch, \(nonInterleaved ? "non-interleaved" : "interleaved") Float32"
        log.write(
            "system: tap on output \"\(CoreAudioHelpers.deviceName(outputDeviceID))\", \(formatDescription), excluding \(excluded.count) process(es)"
        )
        // The tap's format is not always the rate the buffers arrive at (Bluetooth
        // headphones in call mode: the tap says 48 kHz, the device runs at 24 kHz).
        // The track measures the real rate itself; these values are for diagnosis.
        let deviceRate = CoreAudioHelpers.nominalSampleRate(outputDeviceID)
        let aggregateRate = CoreAudioHelpers.nominalSampleRate(aggregateID)
        if deviceRate != sampleRate || aggregateRate != sampleRate {
            func text(_ rate: Double?) -> String { rate.map { "\($0) Hz" } ?? "unknown" }
            log.write("system: output device runs at \(text(deviceRate)), the capture device at \(text(aggregateRate))")
        }

        let diagnostics = IODiagnostics()
        self.diagnostics = diagnostics
        let pointers = UnsafeMutablePointer<UnsafePointer<Float>>.allocate(capacity: 32)
        channelPointers = pointers
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) { _, inputData, inputTime, _, _ in
            // Real-time thread: no allocation, no locks, no Objective-C, no I/O.
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            diagnostics.cycles.add(1, ordering: .relaxed)
            diagnostics.lastBufferCount.store(buffers.count, ordering: .relaxed)
            guard buffers.count > 0, let first = buffers[0].mData, buffers[0].mDataByteSize > 0 else {
                diagnostics.emptyCycles.add(1, ordering: .relaxed)
                return
            }
            diagnostics.lastByteSize.store(Int(buffers[0].mDataByteSize), ordering: .relaxed)
            let time =
                inputTime.pointee.mFlags.contains(.hostTimeValid)
                ? HostClock.continuousSeconds(hostTime: inputTime.pointee.mHostTime) : HostClock.now()
            if buffers.count == 1 {
                let channels = max(Int(buffers[0].mNumberChannels), 1)
                let frames = Int(buffers[0].mDataByteSize) / (channels * MemoryLayout<Float>.size)
                pointers[0] = UnsafePointer(first.assumingMemoryBound(to: Float.self))
                ring.push(
                    channelPointers: UnsafeBufferPointer(start: pointers, count: 1), interleavedChannels: channels,
                    frameCount: frames, sampleRate: sampleRate, time: time, generation: generation)
            } else {
                let count = min(buffers.count, 32)
                var frames = Int.max
                for index in 0..<count {
                    guard let data = buffers[index].mData else { return }
                    pointers[index] = UnsafePointer(data.assumingMemoryBound(to: Float.self))
                    frames = min(frames, Int(buffers[index].mDataByteSize) / MemoryLayout<Float>.size)
                }
                ring.push(
                    channelPointers: UnsafeBufferPointer(start: pointers, count: count), interleavedChannels: 1,
                    frameCount: frames, sampleRate: sampleRate, time: time, generation: generation)
            }
        }
        guard status == noErr, procID != nil else {
            throw CaptureError("AudioDeviceCreateIOProcIDWithBlock failed: \(status)")
        }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { throw CaptureError("AudioDeviceStart failed: \(status)") }
    }

    private var diagnostics: IODiagnostics?

    /// A one-line summary of IO activity since the last start, or nil if never started.
    var diagnosticSummary: String? {
        guard let diagnostics else { return nil }
        return "\(diagnostics.cycles.load(ordering: .relaxed)) IO cycles, \(diagnostics.emptyCycles.load(ordering: .relaxed)) empty, last \(diagnostics.lastBufferCount.load(ordering: .relaxed)) buffer(s) of \(diagnostics.lastByteSize.load(ordering: .relaxed)) bytes"
    }

    /// Stops the IOProc and destroys the aggregate device and the tap. Idempotent.
    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        procID = nil
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        tapObjectID = AudioObjectID(kAudioObjectUnknown)
        // Safe to free: AudioDeviceDestroyIOProcID returns only after the IOProc has finished.
        channelPointers?.deallocate()
        channelPointers = nil
    }

    deinit { stop() }
}
