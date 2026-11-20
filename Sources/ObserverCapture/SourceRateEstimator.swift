import Foundation

/// Measures the sample rate a source really delivers, from buffer timestamps.
///
/// A device can report one rate and deliver another: with Bluetooth headphones
/// in call mode the system-audio tap reports 48 kHz while the buffers arrive at
/// 24 kHz (seen on 2026-11-20 with AirPods Max on macOS 27.2). Converting with
/// the reported rate stores the audio at double speed with a gap after every
/// block. The rate measured here is frames per second of timeline, which is
/// what the converter has to be given.
struct SourceRateEstimator {
    /// Rates a measurement may be snapped to.
    static let standardRates: [Double] = [
        8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000,
    ]
    /// A measurement this close to the reported rate confirms it.
    static let confirmTolerance = 0.05
    /// A measurement this close to a standard rate is taken to be that rate.
    static let snapTolerance = 0.03
    /// Evidence needed for a first verdict.
    static let minimumUnits = 3
    static let minimumSpan = 0.2
    /// Evidence needed to change the rate of a source that is already running.
    static let changeUnits = 20
    static let changeSpan = 1.5
    /// Measurements older than this many seconds are forgotten.
    static let window = 3.0

    enum Verdict: Equatable {
        /// The measurement agrees with the reported rate (or there is none).
        case reported
        /// The source delivers this standard rate instead.
        case corrected(Double)
        /// The measurement fits neither the reported rate nor a standard one.
        case unexplained(Double)
    }

    private struct Unit {
        var start: Double
        var end: Double
        var rate: Double
    }

    /// A buffer larger than a ring slot arrives as several chunks; the later
    /// ones carry timestamps computed from the reported rate and must not count
    /// as measurements of their own.
    private let slotCapacity: Int
    private var units: [Unit] = []
    private var openStart: Double?
    private var openFrames = 0
    private var previousFilledSlot = false

    init(slotCapacity: Int) {
        self.slotCapacity = slotCapacity
    }

    /// Records a chunk of `frames` frames whose first frame is at `time`
    /// seconds, from a source that reports the rate `reported`.
    mutating func add(frames: Int, time: Double, reported: Double) {
        guard frames > 0, reported > 0 else { return }
        if let start = openStart, previousFilledSlot, openFrames < 4 * slotCapacity,
            abs(time - (start + Double(openFrames) / reported)) < 1e-6
        {
            // The rest of a split buffer (or a buffer that follows exactly on time).
            openFrames += frames
        } else {
            if let start = openStart, time > start {
                units.append(Unit(start: start, end: time, rate: Double(openFrames) / (time - start)))
                units.removeAll { $0.end < time - Self.window }
            }
            openStart = time
            openFrames = frames
        }
        previousFilledSlot = frames == slotCapacity
    }

    /// Forgets everything measured so far.
    mutating func reset() {
        units = []
        openStart = nil
        openFrames = 0
        previousFilledSlot = false
    }

    /// The median measured rate, or nil while there is too little evidence.
    func measured(minimumUnits: Int = minimumUnits, minimumSpan: Double = minimumSpan) -> Double? {
        guard units.count >= minimumUnits, let first = units.first, let last = units.last,
            last.end - first.start >= minimumSpan
        else { return nil }
        let sorted = units.map(\.rate).sorted()
        return sorted[sorted.count / 2]
    }

    /// Compares a measurement with the rate the source reports.
    static func verdict(reported: Double, measured: Double?) -> Verdict {
        guard let measured, reported > 0, measured > 0 else { return .reported }
        if abs(measured / reported - 1) <= confirmTolerance { return .reported }
        let nearest = standardRates.min { abs($0 - measured) < abs($1 - measured) } ?? reported
        if abs(measured / nearest - 1) <= snapTolerance, nearest != reported { return .corrected(nearest) }
        return .unexplained(measured)
    }

    /// The rate a running source has switched to, when the last seconds
    /// consistently show a standard rate other than `current`; otherwise nil.
    func change(from current: Double) -> Double? {
        guard let measured = measured(minimumUnits: Self.changeUnits, minimumSpan: Self.changeSpan),
            case .corrected(let rate) = Self.verdict(reported: current, measured: measured)
        else { return nil }
        return rate
    }
}
