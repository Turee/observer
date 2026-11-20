import Foundation

/// Removes the other participants' speech from the microphone track.
///
/// Without headphones the microphone hears the speakers, so the system track's
/// words also appear on the microphone track at almost the same moment, often
/// recognised a little differently. The recogniser merges speech across short
/// pauses, so one microphone segment can hold both echo and the user's own
/// reply. A word on the microphone track counts as echo only with two kinds of
/// evidence:
///
/// - Text: it belongs to a run of at least ``minimumRunWords`` words that match
///   consecutive system words in order (words are normalised to lower case
///   without punctuation and compared with a small edit-distance tolerance; a
///   run may skip one misrecognised word on either side), or it is part of a
///   whole system segment of three or more words found word for word and in a
///   row (a short utterance such as "Selvä, hoidan sen." is shorter than a run).
/// - Time: only system segments that overlap the microphone segment (widened
///   by ``window``) are compared, and each matched pair of words must lie close
///   together in time. Word times are estimated by spreading a segment's words
///   evenly over its span, so the allowed gap is ``timingSlack`` seconds plus a
///   quarter of each segment's length.
/// - Short segments (fewer than ``minimumRunWords`` words) carry too little
///   text for that, so they are echo only when one system segment starts and
///   ends within ``window`` + ``timingSlack`` seconds of the microphone segment
///   (echo has the same voice-activity boundaries as its source) and *all*
///   their words match consecutive words of it.
///
/// So the user's "joo" or "se on niin" during or right after a long turn by
/// the other side is kept even though those words occur in that turn: they do
/// not form a long enough run, or they lie too far from where the other side
/// said them.
///
/// - No echo words: the segment is kept unchanged.
/// - Fewer than ``minimumResidualWords`` other words remain (counting only runs
///   of two or more): the segment is dropped as `echo`.
/// - Otherwise the echo is cut out and the rest kept (`partialEcho`; separate
///   remaining parts are joined with " … ").
///
/// A phrase the user repeats word for word while the other person says it is
/// indistinguishable from echo and is removed too.
public struct EchoSuppressor: Sendable {
    /// Seconds by which a system segment may miss the microphone segment and still be compared.
    public var window: Double
    /// Base tolerance, in seconds, between the estimated times of two matched words.
    public var timingSlack: Double
    public var minimumRunWords: Int
    public var minimumResidualWords: Int

    public init(window: Double = 0.5, timingSlack: Double = 1.0, minimumRunWords: Int = 4, minimumResidualWords: Int = 4) {
        self.window = window
        self.timingSlack = timingSlack
        self.minimumRunWords = minimumRunWords
        self.minimumResidualWords = minimumResidualWords
    }

    /// A normalised word with its estimated time on the session timeline.
    struct TimedWord {
        var word: String
        var time: Double
        /// How far off the estimate may be (a quarter of the segment's length).
        var uncertainty: Double
    }

    /// Returns the microphone segments to keep (some trimmed) and a record of what was removed.
    public func apply(
        mic: [TranscriptSegment], system: [TranscriptSegment]
    ) -> (kept: [TranscriptSegment], dropped: [DroppedSegment]) {
        let systemSorted = system.sorted { $0.start < $1.start }
        var kept: [TranscriptSegment] = []
        var dropped: [DroppedSegment] = []
        for segment in mic {
            let overlapping = systemSorted.filter {
                $0.end >= segment.start - window && $0.start <= segment.end + window
            }
            guard !overlapping.isEmpty else {
                kept.append(segment)
                continue
            }
            let micWords = Self.timedWords(segment)
            guard !micWords.isEmpty else { continue }
            let echo: Set<Int>
            if micWords.count < minimumRunWords {
                let tolerance = window + timingSlack
                let sameSpan = overlapping.filter {
                    abs($0.start - segment.start) <= tolerance && abs($0.end - segment.end) <= tolerance
                }
                echo = sameSpan.contains { Self.isWholeEcho(micWords.map(\.word), of: Self.words($0.text)) }
                    ? Set(0..<micWords.count) : []
            } else {
                echo = echoWords(micWords, overlapping.map(Self.timedWords))
            }
            guard !echo.isEmpty else {
                kept.append(segment)
                continue
            }
            let systemText = overlapping.map(\.text).joined(separator: " ")
            let fraction = Double(echo.count) / Double(micWords.count)
            let residual = Self.unmatchedRuns(segment.text, matched: echo)
            let residualWords = residual.reduce(0) { $0 + $1.count }
            if residualWords >= minimumResidualWords {
                let keptText = residual.map { $0.joined(separator: " ") }.joined(separator: " … ")
                var trimmed = segment
                trimmed.text = keptText
                kept.append(trimmed)
                dropped.append(
                    DroppedSegment(
                        segment: segment, reason: .partialEcho, matchFraction: fraction, systemText: systemText,
                        keptText: keptText))
            } else {
                dropped.append(
                    DroppedSegment(
                        segment: segment, reason: .echo, matchFraction: fraction, systemText: systemText, keptText: nil))
            }
        }
        return (kept, dropped)
    }

    /// Indices of the microphone words (a segment of at least ``minimumRunWords``
    /// words) that are echo: aligned runs with consistent timing.
    func echoWords(_ micWords: [TimedWord], _ systemSegments: [[TimedWord]]) -> Set<Int> {
        let systemWords = systemSegments.flatMap { $0 }
        let pairs = Self.align(micWords.map(\.word), systemWords.map(\.word)) { i, j in
            let mic = micWords[i]
            let system = systemWords[j]
            return abs(mic.time - system.time) <= timingSlack + mic.uncertainty + system.uncertainty
        }
        guard !pairs.isEmpty else { return [] }
        var echo = Set<Int>()
        var run = [pairs[0]]
        func close() {
            guard run.count >= minimumRunWords, let first = run.first, let last = run.last else { return }
            echo.formUnion(first.0...last.0)
        }
        for pair in pairs.dropFirst() {
            if let last = run.last, pair.0 - last.0 <= 2, pair.1 - last.1 <= 2 {
                run.append(pair)
            } else {
                close()
                run = [pair]
            }
        }
        close()
        // A whole short utterance of the other side (at least three words, such
        // as "Selvä, hoidan sen."), found word for word at the same moment, is
        // echo even though it is shorter than a run.
        let micBySystem = Dictionary(pairs.map { ($0.1, $0.0) }, uniquingKeysWith: { first, _ in first })
        var offset = 0
        for segment in systemSegments {
            defer { offset += segment.count }
            guard segment.count >= 3, segment.count < minimumRunWords else { continue }
            let matched = (offset..<(offset + segment.count)).compactMap { micBySystem[$0] }
            if matched.count == segment.count, zip(matched, matched.dropFirst()).allSatisfy({ $1 == $0 + 1 }) {
                echo.formUnion(matched)
            }
        }
        return echo
    }

    /// True when every word of `mic` matches consecutive words of `system`, in order.
    static func isWholeEcho(_ mic: [String], of system: [String]) -> Bool {
        guard !mic.isEmpty, system.count >= mic.count else { return false }
        return (0...(system.count - mic.count)).contains { offset in
            mic.indices.allSatisfy { similar(mic[$0], system[offset + $0]) }
        }
    }

    /// The segment's normalised words, spread evenly over its time span.
    static func timedWords(_ segment: TranscriptSegment) -> [TimedWord] {
        let words = words(segment.text)
        let duration = max(0, segment.end - segment.start)
        return words.enumerated().map { index, word in
            TimedWord(
                word: word, time: segment.start + duration * (Double(index) + 0.5) / Double(words.count),
                uncertainty: duration / 4)
        }
    }

    // MARK: Text comparison

    /// Normalised words: lower case, compatibility-normalised, punctuation and symbols removed.
    static func words(_ text: String) -> [String] {
        rawWords(text).map(normalise).filter { !$0.isEmpty }
    }

    private static func rawWords(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static func normalise(_ word: String) -> String {
        let folded = word.precomposedStringWithCompatibilityMapping.lowercased()
        return String(String.UnicodeScalarView(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }

    /// Two recognised words are the same when equal, or (both at least four
    /// characters) within an edit distance of a quarter of the longer one.
    static func similar(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard a.count >= 4, b.count >= 4 else { return false }
        let limit = max(1, max(a.count, b.count) / 4)
        guard abs(a.count - b.count) <= limit else { return false }
        return editDistance(Array(a), Array(b), limit: limit) <= limit
    }

    /// Longest common subsequence of similar words for which `allowed(micIndex, systemIndex)`
    /// also holds; returns matched (mic, system) index pairs.
    static func align(
        _ mic: [String], _ system: [String], allowed: (Int, Int) -> Bool = { _, _ in true }
    ) -> [(Int, Int)] {
        func matches(_ i: Int, _ j: Int) -> Bool { similar(mic[i], system[j]) && allowed(i, j) }
        guard !mic.isEmpty, !system.isEmpty else { return [] }
        let rows = mic.count + 1
        let columns = system.count + 1
        var table = [Int](repeating: 0, count: rows * columns)
        for i in 1..<rows {
            for j in 1..<columns {
                table[i * columns + j] =
                    matches(i - 1, j - 1)
                    ? table[(i - 1) * columns + j - 1] + 1
                    : max(table[(i - 1) * columns + j], table[i * columns + j - 1])
            }
        }
        var pairs: [(Int, Int)] = []
        var i = mic.count
        var j = system.count
        while i > 0, j > 0 {
            if matches(i - 1, j - 1), table[i * columns + j] == table[(i - 1) * columns + j - 1] + 1 {
                pairs.append((i - 1, j - 1))
                i -= 1
                j -= 1
            } else if table[(i - 1) * columns + j] >= table[i * columns + j - 1] {
                i -= 1
            } else {
                j -= 1
            }
        }
        return pairs.reversed()
    }

    /// Runs of at least two consecutive unmatched words, in the original spelling.
    /// Indices refer to the normalised word list, which skips punctuation-only tokens.
    static func unmatchedRuns(_ text: String, matched: Set<Int>) -> [[String]] {
        var runs: [[String]] = []
        var current: [String] = []
        var index = 0
        for raw in rawWords(text) {
            guard !normalise(raw).isEmpty else {
                if !current.isEmpty { current.append(raw) }
                continue
            }
            if matched.contains(index) {
                if current.count >= 2 { runs.append(current) }
                current = []
            } else {
                current.append(raw)
            }
            index += 1
        }
        if current.count >= 2 { runs.append(current) }
        return runs
    }

    static func editDistance(_ a: [Character], _ b: [Character], limit: Int) -> Int {
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            var rowMinimum = current[0]
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                rowMinimum = min(rowMinimum, current[j])
            }
            if rowMinimum > limit { return limit + 1 }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
