import Foundation

/// Replaces a speaker label in transcripts and notes after the user names a speaker.
enum SpeakerRelabel {
    /// Relabels the `track` segments that `record` attributes to speaker `index`.
    /// Returns the number of segments changed.
    static func transcript(
        _ transcript: inout Transcript, record: DiarizationRecord, index: Int, offset: Double, to name: String
    ) -> Int {
        var changed = 0
        for position in transcript.segments.indices where transcript.segments[position].track == record.track {
            let segment = transcript.segments[position]
            guard record.speakerIndex(atTrackTime: segment.start - offset) == index, segment.speaker != name else {
                continue
            }
            transcript.segments[position].speaker = name
            changed += 1
        }
        return changed
    }

    /// Whether `label` can be replaced in free text: generic words such as
    /// "Muut" or the user's own label also occur in ordinary prose.
    static func isReplaceableInText(_ label: String, userDisplayName: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty
            && ![TranscriptAssembler.othersLabel, Notes.userLabel, userDisplayName].contains(trimmed)
    }

    /// `notes` with every whole-word occurrence of `old` replaced by `new`
    /// (so "Puhuja 1" does not touch "Puhuja 12").
    static func notes(_ notes: Notes, replacing old: String, with new: String) -> Notes {
        func swap(_ text: String) -> String { replacingWholeWord(old, with: new, in: text) }
        var copy = notes
        copy.title = swap(copy.title)
        copy.summary = swap(copy.summary)
        copy.decisions = copy.decisions.map { Notes.Decision(decision: swap($0.decision), rationale: $0.rationale.map(swap)) }
        copy.actionItems = copy.actionItems.map {
            var item = $0
            item.task = swap(item.task)
            item.owner = item.owner.map(swap)
            return item
        }
        copy.openQuestions = copy.openQuestions.map(swap)
        copy.people = copy.people.map { Notes.Person(name: swap($0.name), role: $0.role.map(swap)) }
        copy.projects = copy.projects.map(swap)
        return copy
    }

    static func replacingWholeWord(_ word: String, with replacement: String, in text: String) -> String {
        guard !word.isEmpty, text.contains(word) else { return text }
        var result = ""
        var rest = text[...]
        while let range = rest.range(of: word) {
            let before = range.lowerBound > rest.startIndex ? rest[rest.index(before: range.lowerBound)] : nil
            let after = range.upperBound < rest.endIndex ? rest[range.upperBound] : nil
            let isWord = { (character: Character?) in character.map { $0.isLetter || $0.isNumber } ?? false }
            result += rest[..<range.lowerBound]
            result += isWord(before) || isWord(after) ? String(rest[range]) : replacement
            rest = rest[range.upperBound...]
        }
        return result + rest
    }
}
