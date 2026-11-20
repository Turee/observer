import Foundation
import FoundationModels
import ObserverCore

/// The kind of a suspect term, as the model judges it.
@Generable enum SuspectKind: String {
    case person, product, company, technology, other
}

/// What the model returns for one part of the transcript.
@Generable struct SuspectList {
    @Guide(description: "Words or short phrases that look misheard; empty when nothing does")
    var terms: [FoundSuspect]
}

@Generable struct FoundSuspect {
    @Guide(description: "The word or phrase exactly as written in the transcript")
    var heard: String
    @Guide(description: "What was probably meant, or empty when you cannot tell")
    var likely: String
    var kind: SuspectKind
}

/// A term the reviewer found suspect.
public struct ReviewSuspect: Codable, Sendable, Equatable {
    /// As written in the transcript.
    public var heard: String
    /// The model's guess of what was meant; empty when it had none.
    public var likely: String
    /// person, product, company, technology or other.
    public var kind: String
    /// Places the term occurs in the transcript (when it was found).
    public var occurrences: Int
    /// The heard form is the name of a knowledge-base page, so it was left as it is without asking the model.
    public var known: Bool
}

/// Everything one review did, for `observer review --dry-run` and the evaluation.
public struct ReviewReport: Sendable {
    public var outcome: ReviewOutcome
    /// The suspect terms, in order of first appearance (``ReviewSuspect/known`` ones were not settled).
    public var suspects: [ReviewSuspect]
    /// Parts the transcript was split into for finding suspects.
    public var parts: Int
    /// Parts whose suspects could not be read (the model's answer was not valid); they were skipped.
    public var skippedParts: Int
    public var suspectSeconds: Double
    public var settleSeconds: Double
    public var seconds: Double { suspectSeconds + settleSeconds }
}

/// Reviews a transcript with the chat model, in two passes that suit a small model:
///
/// 1. **Suspects.** The transcript is split into parts of about ``partWords``
///    words; for each part, structured output lists the words that look
///    misheard (`heard`, a guess, a kind). Terms that do not occur, case-only
///    differences and terms the glossary already put right are dropped.
/// 2. **Settling.** For each suspect the code looks up similar glossary entries
///    and searches gbrain (read-only) for the guess; then the suspects, with
///    excerpts and that evidence, go to the model in batches of
///    ``batchSize``, each in a ``LanguageModelSession`` with tools: correct a
///    term, ask the user, search gbrain, find a term in the transcript, look in
///    the glossary.
///
/// The tools keep the damage of a misled model small: only listed suspects can
/// be corrected; a `gbrain` correction needs a search result seen in this
/// review that contains the right form, a `glossary` one a glossary entry, and
/// a person's name is never corrected without either; questions stop at
/// `maxQuestions` (``ReviewWorkspace``). The message for the user is written
/// from what the workspace recorded, not by the model, so it cannot claim
/// corrections or questions that were not made.
public struct TranscriptReviewer<Model: LanguageModel>: TranscriptReviewing {
    public let model: Model
    public let modelName: String
    public var prompts: @Sendable () throws -> ReviewPrompts
    /// Words per part when finding suspects.
    public var partWords = 1_200
    /// Suspects settled in one session.
    public var batchSize = 6
    /// The most suspects settled in one review (the earliest first).
    public var maxSuspects = 30
    /// Searches left for the model in the settling sessions; the rest of the
    /// workspace's budget is spent on looking up the suspects first.
    public var searchReserve = 4
    /// Tool calls a settling session may make per suspect, and its longest run in seconds.
    public var toolCallsPerSuspect = 6
    public var batchSeconds: TimeInterval = 180

    public init(model: Model, modelName: String, prompts: @escaping @Sendable () throws -> ReviewPrompts = { try ReviewPrompts.load() }) {
        self.model = model
        self.modelName = modelName
        self.prompts = prompts
    }

    public func review(
        _ request: ReviewRequest, in workspace: ReviewWorkspace, progress: @escaping @Sendable (String) -> Void
    ) async throws -> ReviewOutcome {
        try await run(request, in: workspace, progress: progress).outcome
    }

    /// Reviews like ``review(_:in:progress:)`` and reports what it found.
    public func run(
        _ request: ReviewRequest, in workspace: ReviewWorkspace, progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> ReviewReport {
        let prompts = try prompts()
        let started = Date()
        let lines = workspace.transcriptText(userDisplayName: request.userDisplayName)
            .split(separator: "\n").map(String.init)
        let parts = Self.split(lines, words: partWords)

        var found: [FoundSuspect] = []
        var skipped = 0
        for (index, part) in parts.enumerated() {
            progress("finding misheard terms: part \(index + 1) of \(parts.count)")
            do {
                found += try await suspects(in: part, prompts: prompts)
            } catch let error as ModelClientError {
                throw error
            } catch let error as URLError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The model's answer did not fit the schema: this part goes unreviewed.
                skipped += 1
                progress("part \(index + 1): no usable answer (\(error.localizedDescription)); skipped")
            }
        }
        let suspects = merge(found, workspace: workspace, glossary: request.glossary)
        let suspectSeconds = Date().timeIntervalSince(started)

        let settleStarted = Date()
        var known = Set<Int>()
        if !suspects.isEmpty {
            progress("settling \(suspects.count) suspect term(s)")
            known = try await settle(suspects, request: request, workspace: workspace, prompts: prompts, progress: progress)
        }
        let report = ReviewReport(
            outcome: ReviewOutcome(message: Self.message(suspects: suspects.count - known.count, workspace: workspace)),
            suspects: suspects.enumerated().map { index, suspect in
                ReviewSuspect(
                    heard: suspect.heard, likely: suspect.likely, kind: suspect.kind.rawValue,
                    occurrences: suspect.occurrences, known: known.contains(index))
            }, parts: parts.count, skippedParts: skipped, suspectSeconds: suspectSeconds,
            settleSeconds: Date().timeIntervalSince(settleStarted))
        return report
    }

    // MARK: Pass 1: suspects

    /// The transcript lines in parts of about `words` words (whole lines).
    static func split(_ lines: [String], words: Int) -> [String] {
        var parts: [String] = []
        var current: [String] = []
        var count = 0
        for line in lines {
            let lineWords = line.split(whereSeparator: \.isWhitespace).count
            if count + lineWords > words, !current.isEmpty {
                parts.append(current.joined(separator: "\n"))
                current = []
                count = 0
            }
            current.append(line)
            count += lineWords
        }
        if !current.isEmpty { parts.append(current.joined(separator: "\n")) }
        return parts
    }

    private func suspects(in part: String, prompts: ReviewPrompts) async throws -> [FoundSuspect] {
        let session = LanguageModelSession(model: model, instructions: prompts.text(.suspectsSystem))
        let response = try await session.respond(
            to: prompts.text(.suspectsUser, ["TRANSCRIPT": part]), generating: SuspectList.self,
            options: GenerationOptions(temperature: 0))
        return response.content.terms
    }

    struct Suspect {
        var heard: String
        var likely: String
        var kind: SuspectKind
        var occurrences: Int
    }

    /// One entry per term that occurs, in order of first mention; case-only
    /// differences and terms already right per the glossary dropped.
    func merge(_ found: [FoundSuspect], workspace: ReviewWorkspace, glossary: [GlossaryEntry]) -> [Suspect] {
        let rightForms = Set(glossary.map { $0.right.lowercased() })
        var seen = Set<String>()
        var result: [Suspect] = []
        for item in found {
            let heard = TermCorrector.normalized(item.heard.trimmingCharacters(in: .punctuationCharacters))
            let likely = TermCorrector.normalized(item.likely)
            let key = heard.lowercased()
            guard !heard.isEmpty, heard.count <= TermCorrector.maximumLength, !seen.contains(key) else { continue }
            // Only letter case or an inflection differ ("grafanaan" for "Grafana"): nothing was misheard.
            guard !rightForms.contains(key) else { continue }
            if !likely.isEmpty {
                guard let pair = TermEnding.correction(heard: heard, right: likely),
                    pair.wrong.lowercased() != pair.right.lowercased()
                else { continue }
            }
            let count = workspace.occurrences(of: heard)
            guard count > 0 else { continue }
            seen.insert(key)
            result.append(Suspect(heard: heard, likely: likely, kind: item.kind, occurrences: count))
            if result.count == maxSuspects { break }
        }
        return result
    }

    // MARK: Pass 2: settling

    /// What the code found out about the suspects before the model settles them.
    struct Lookup {
        /// Search results for each suspect, as text for the model.
        var found: [Int: String] = [:]
        /// Suspects whose heard form is the title of a knowledge-base page: already right.
        var known: Set<Int> = []
        var canSearch: Bool
    }

    /// Searches gbrain for each suspect's heard form and guess while the
    /// budget lasts (keeping ``searchReserve`` for the model).
    private func lookUp(
        _ suspects: [Suspect], workspace: ReviewWorkspace, evidence: ReviewEvidence,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> Lookup {
        var lookup = Lookup(canSearch: workspace.canSearch)
        var budget = max(0, workspace.limits.maxSearches - searchReserve)
        for (index, suspect) in suspects.enumerated() where lookup.canSearch {
            var queries = [suspect.heard]
            if !suspect.likely.isEmpty, suspect.likely.lowercased() != suspect.heard.lowercased() {
                queries.append(suspect.likely)
            }
            guard budget >= queries.count else { break }
            var texts: [String] = []
            for query in queries {
                do {
                    let hits = try await workspace.search(query, limit: 3)
                    budget -= 1
                    evidence.record(hits)
                    texts.append(describe(hits, query: query))
                    if query == suspect.heard, hits.contains(where: { Self.names(suspect.heard, $0.title) }) {
                        lookup.known.insert(index)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lookup.canSearch = false
                    progress("knowledge base search failed (\(Pipeline.describeError(error))); going on without it")
                    break
                }
            }
            if !texts.isEmpty { lookup.found[index] = texts.joined(separator: "\n") }
        }
        return lookup
    }

    /// Whether `heard` is the page title `title`, or one of its words of four or more letters.
    static func names(_ heard: String, _ title: String) -> Bool {
        let heard = TermCorrector.normalized(heard).lowercased()
        let title = TermCorrector.normalized(title).lowercased()
        if heard == title { return true }
        return title.split(separator: " ").contains { $0.count >= 4 && $0 == heard }
    }

    private func settle(
        _ suspects: [Suspect], request: ReviewRequest, workspace: ReviewWorkspace, prompts: ReviewPrompts,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> Set<Int> {
        let evidence = ReviewEvidence(glossary: request.glossary)
        // Look every suspect up first, while the search budget lasts.
        let lookup = try await lookUp(suspects, workspace: workspace, evidence: evidence, progress: progress)
        let open = suspects.indices.filter { !lookup.known.contains($0) }
        if !lookup.known.isEmpty {
            progress("\(lookup.known.count) suspect term(s) are names in the knowledge base; left as they are")
        }
        guard !open.isEmpty else { return lookup.known }

        let kinds = Dictionary(suspects.map { ($0.heard.lowercased(), $0.kind) }, uniquingKeysWith: { first, _ in first })
        let tools: [any Tool] =
            [
                ReviewerCorrectTool(workspace: workspace, evidence: evidence, suspects: kinds),
                ReviewerAskTool(workspace: workspace, suspects: Set(kinds.keys)),
                FindInTranscriptTool(transcript: { workspace.transcript }),
                LookupGlossaryTool(glossary: { request.glossary }),
            ]
            + (lookup.canSearch
                ? [
                    SearchKnowledgeBaseTool(
                        search: { try await workspace.search($0, limit: workspace.limits.maxSearchHits) },
                        evidence: evidence)
                ] : [])

        var start = 0
        while start < open.count {
            let batch = Array(open[start..<min(start + batchSize, open.count)])
            progress("settling terms \(start + 1)-\(start + batch.count) of \(open.count)")
            var blocks: [String] = []
            for (number, index) in batch.enumerated() {
                let suspect = suspects[index]
                var block = "\(number + 1). heard \"\(suspect.heard)\" (\(suspect.occurrences) time(s)), kind \(suspect.kind.rawValue)"
                block += suspect.likely.isEmpty ? ", no guess" : ", guess \"\(suspect.likely)\""
                for context in workspace.contexts(of: suspect.heard, limit: 2) { block += "\n   excerpt: \(context)" }
                let similar = TermSimilarity.similar([suspect.heard, suspect.likely], in: request.glossary)
                if !similar.isEmpty {
                    block += "\n   " + describe(similar, term: suspect.heard).replacingOccurrences(of: "\n", with: "\n   ")
                }
                if let found = lookup.found[index] {
                    block += "\n   " + found.replacingOccurrences(of: "\n", with: "\n   ")
                } else if !lookup.canSearch {
                    block += "\n   (no knowledge base to search)"
                }
                blocks.append(block)
            }
            let questionsLeft = max(0, workspace.limits.maxQuestions - workspace.questions.count)
            // A model that keeps calling tools would never return: stop the batch
            // and keep what the tools recorded.
            let limit = ToolLimit(maxCalls: batch.count * toolCallsPerSuspect + 6, seconds: batchSeconds)
            let session = LanguageModelSession(
                model: model, tools: limit.bound(tools),
                instructions: prompts.text(.settleSystem, ["MAX_QUESTIONS": String(workspace.limits.maxQuestions)]))
            do {
                _ = try await session.respond(
                    to: prompts.text(
                        .settleUser,
                        ["SUSPECTS": blocks.joined(separator: "\n\n"), "QUESTIONS_LEFT": String(questionsLeft)]),
                    options: GenerationOptions(temperature: 0, maximumResponseTokens: 2_048))
            } catch {
                guard limit.exceeded else { throw error }
                progress("stopped settling terms \(start + 1)-\(start + batch.count): the model did not finish; going on")
            }
            start += batchSize
        }
        return lookup.known
    }

    // MARK: The message

    /// The first message of the chat: what the review did and what it asks,
    /// from what the workspace recorded.
    static func message(suspects: Int, workspace: ReviewWorkspace) -> String {
        let corrections = workspace.corrections
        let questions = workspace.questions
        var lines: [String] = []
        if suspects == 0 {
            lines.append("I reviewed the transcript: no term looked misheard.")
        } else {
            lines.append("I reviewed the transcript: \(suspects) term(s) looked possibly misheard.")
        }
        let fromGlossary = corrections.filter { $0.source == .glossary }
        let mine = corrections.filter { $0.source != .glossary }
        if !fromGlossary.isEmpty {
            lines.append("")
            lines.append("From your glossary:")
            lines += fromGlossary.map { "- \"\($0.wrong)\" → \"\($0.right)\" (\($0.count) place(s))" }
        }
        if !mine.isEmpty {
            lines.append("")
            lines.append("I corrected:")
            lines += mine.map {
                "- \"\($0.wrong)\" → \"\($0.right)\" (\($0.count) place(s); \($0.source == .gbrain ? "found in gbrain" : "well-known term"))"
            }
        }
        if questions.isEmpty {
            if suspects > 0, mine.isEmpty { lines.append("Nothing needed a correction or a question.") }
        } else {
            lines.append("")
            lines.append("Please check:")
            lines += questions.map { "- \($0.id): \($0.text)" }
            lines.append("")
            lines.append("Answer here, or say \"send it as it is\".")
        }
        if !corrections.isEmpty, questions.isEmpty {
            lines.append("")
            lines.append("Tell me here if a correction is wrong.")
        }
        return lines.joined(separator: "\n")
    }
}

extension Pipeline {
    /// A short description of an error, as the pipeline stores it.
    static func describeError(_ error: any Error) -> String {
        switch error {
        case let error as GbrainServerError: error.description
        case let error as ReviewWorkspace.Refusal: error.message
        case let error as ObserverError: error.description
        default: error.localizedDescription
        }
    }
}
