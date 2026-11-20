import Darwin
import Synchronization

/// A single-producer, single-consumer queue of fixed-size audio chunks.
///
/// The producer is a real-time audio callback: ``push`` does no allocation, takes
/// no lock and makes no system call; it down-mixes the incoming frames to mono
/// Float32 into a preallocated slot and publishes it with an atomic store. The
/// consumer (the track's writer queue) drains slots, converts and writes them.
/// When the consumer falls behind and the ring is full, frames are dropped and
/// counted; the writer pads the resulting gap with silence from the timestamps.
///
/// `@unchecked Sendable`: the raw slot memory is shared between exactly one
/// producer and one consumer, and ownership of each slot is transferred by the
/// acquire/release pair on `writeIndex` / `readIndex`. Swift's checker cannot
/// see that protocol, hence the unchecked conformance.
final class ChunkRing: @unchecked Sendable {
    struct Chunk {
        var samples: UnsafeBufferPointer<Float>
        var sampleRate: Double
        /// Session-timeline seconds (continuous clock, includes sleep) of the first frame.
        var time: Double
        /// Increments every time the source is rebuilt.
        var generation: Int
    }

    let slotCount: Int
    let slotCapacity: Int

    private let data: UnsafeMutablePointer<Float>
    private let counts: UnsafeMutablePointer<Int>
    private let rates: UnsafeMutablePointer<Double>
    private let times: UnsafeMutablePointer<Double>
    private let generations: UnsafeMutablePointer<Int>

    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)
    let droppedFrames = Atomic<Int>(0)

    init(slotCount: Int = 128, slotCapacity: Int = 4096) {
        self.slotCount = slotCount
        self.slotCapacity = slotCapacity
        data = .allocate(capacity: slotCount * slotCapacity)
        data.initialize(repeating: 0, count: slotCount * slotCapacity)
        counts = .allocate(capacity: slotCount)
        counts.initialize(repeating: 0, count: slotCount)
        rates = .allocate(capacity: slotCount)
        rates.initialize(repeating: 0, count: slotCount)
        times = .allocate(capacity: slotCount)
        times.initialize(repeating: 0, count: slotCount)
        generations = .allocate(capacity: slotCount)
        generations.initialize(repeating: 0, count: slotCount)
    }

    deinit {
        data.deallocate()
        counts.deallocate()
        rates.deallocate()
        times.deallocate()
        generations.deallocate()
    }

    /// Producer side (real-time safe). `channelPointers` holds one pointer per
    /// channel; for interleaved data pass a single pointer and `stride == channels`.
    /// Frame `i` of channel `c` is `channelPointers[c][i * stride + (interleaved ? c : 0)]`.
    func push(
        channelPointers: UnsafeBufferPointer<UnsafePointer<Float>>, interleavedChannels: Int,
        frameCount: Int, sampleRate: Double, time: Double, generation: Int
    ) {
        var offset = 0
        while offset < frameCount {
            let n = min(slotCapacity, frameCount - offset)
            let write = writeIndex.load(ordering: .relaxed)
            let read = readIndex.load(ordering: .acquiring)
            if write - read >= slotCount {
                droppedFrames.add(frameCount - offset, ordering: .relaxed)
                return
            }
            let slot = write % slotCount
            let destination = data + slot * slotCapacity
            if interleavedChannels > 1 {
                // One interleaved buffer: average the channels of each frame.
                let source = channelPointers[0]
                let scale = 1 / Float(interleavedChannels)
                for frame in 0..<n {
                    var sum: Float = 0
                    let base = (offset + frame) * interleavedChannels
                    for channel in 0..<interleavedChannels { sum += source[base + channel] }
                    destination[frame] = sum * scale
                }
            } else if channelPointers.count == 1 {
                (destination).update(from: channelPointers[0] + offset, count: n)
            } else {
                let scale = 1 / Float(channelPointers.count)
                for frame in 0..<n {
                    var sum: Float = 0
                    for pointer in channelPointers { sum += pointer[offset + frame] }
                    destination[frame] = sum * scale
                }
            }
            counts[slot] = n
            rates[slot] = sampleRate
            times[slot] = time + Double(offset) / sampleRate
            generations[slot] = generation
            writeIndex.store(write + 1, ordering: .releasing)
            offset += n
        }
    }

    /// Consumer side: calls `body` for every published chunk, oldest first.
    /// The chunk's memory is valid only during the call.
    func drain(_ body: (Chunk) -> Void) {
        var read = readIndex.load(ordering: .relaxed)
        let write = writeIndex.load(ordering: .acquiring)
        while read < write {
            let slot = read % slotCount
            body(
                Chunk(
                    samples: UnsafeBufferPointer(start: data + slot * slotCapacity, count: counts[slot]),
                    sampleRate: rates[slot], time: times[slot], generation: generations[slot]))
            read += 1
            readIndex.store(read, ordering: .releasing)
        }
    }
}

/// Converts between the audio host clock and Observer's timeline clock.
///
/// Audio timestamps use `mach_absolute_time`, which stops during sleep. The
/// timeline uses `mach_continuous_time`, which keeps counting, so a track that
/// resumes after a sleep is padded with the real length of the gap.
enum HostClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func seconds(ticks: UInt64) -> Double {
        Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }

    /// Continuous-clock seconds now.
    static func now() -> Double { seconds(ticks: mach_continuous_time()) }

    /// Converts an audio host time (`mach_absolute_time` ticks) to continuous seconds.
    /// Real-time safe.
    static func continuousSeconds(hostTime: UInt64) -> Double {
        let sleepTicks = mach_continuous_time() &- mach_absolute_time()
        return seconds(ticks: hostTime &+ sleepTicks)
    }
}
