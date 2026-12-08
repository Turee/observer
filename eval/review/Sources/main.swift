// The transcript review evaluation (see eval/review/README.md).
//
// swift run review-eval --model NAME [--runs N] [--case NAME] [--prompts DIR] [--out FILE] [--verbose]
//
// Builds synthetic transcripts from eval/llm/samples (cases.json), plants
// misrecognitions, runs the real reviewer (TranscriptReviewer on the configured
// chat model named by --model or OBSERVER_LLM_MODEL, on ChatEndpoint's default
// base URL with the usual key file) against a fake gbrain (brain.json), and
// scores corrections and questions. Only synthetic text is sent to the model.
// Run from the repository root.

import Foundation
import ObserverAgent
import ObserverCore
import ObserverOpenAI

struct Cases: Decodable {
    struct Edit: Decodable {
        var find: String
        var replace: String
    }
    struct Plant: Decodable {
        var right: String
        var heard: String
        var kind: String
    }
    struct Entry: Decodable {
        var wrong: String
        var right: String
    }
    struct Case: Decodable {
        var name: String
        var base: String
        var glossary: [Entry]?
        var known: [Plant]?
        var noBrain: Bool?
        var plants: [Plant]
    }
    var edits: [Edit]
    var cases: [Case]
}

struct Brain: Decodable {
    struct Page: Decodable {
        var slug: String
        var title: String
        var type: String
        var text: String
    }
    var pages: [Page]
}

/// A stand-in for gbrain's hybrid search: pages whose title, or a word of
/// whose text, is close to the query (character trigrams), best first. It
/// finds "Kubernetes" for "kuperneetes" only when they are close enough, as a
/// vector search might; it is a rough model of the real thing.
final class FakeBrain: BrainSearching {
    let pages: [Brain.Page]
    init(pages: [Brain.Page]) { self.pages = pages }

    static func trigrams(_ text: String) -> Set<String> {
        let chars = Array(" \(text.lowercased()) ")
        guard chars.count >= 3 else { return [String(chars)] }
        return Set((0..<(chars.count - 2)).map { String(chars[$0..<($0 + 3)]) })
    }

    static func similarity(_ a: String, _ b: String) -> Double {
        let x = trigrams(a)
        let y = trigrams(b)
        return Double(x.intersection(y).count) / Double(max(1, x.union(y).count))
    }

    func search(_ query: String, limit: Int) async throws -> [BrainSearchHit] {
        let words = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let scored = pages.map { page -> (Brain.Page, Double) in
            let pageWords = (page.title + " " + page.text).split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
            var best = Self.similarity(query, page.title)
            for word in words where word.count >= 3 {
                for pageWord in pageWords { best = max(best, Self.similarity(word, pageWord) * 0.9) }
            }
            return (page, best)
        }
        return scored.filter { $0.1 >= 0.3 }.sorted { $0.1 > $1.1 }.prefix(limit).map { page, score in
            BrainSearchHit(slug: page.slug, title: page.title, snippet: page.text, type: page.type, score: score)
        }
    }
}

// MARK: Arguments

var runs = 3
var model = ProcessInfo.processInfo.environment["OBSERVER_LLM_MODEL"]
var only: String?
var promptsDirectory: String?
var outFile: String?
var verbose = false
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    let argument = arguments.removeFirst()
    switch argument {
    case "--model": model = arguments.removeFirst()
    case "--runs": runs = Int(arguments.removeFirst()) ?? 3
    case "--case": only = arguments.removeFirst()
    case "--prompts": promptsDirectory = arguments.removeFirst()
    case "--out": outFile = arguments.removeFirst()
    case "--verbose": verbose = true
    default:
        FileHandle.standardError.write(Data("unknown argument \(argument)\n".utf8))
        exit(2)
    }
}

guard let model, !model.isEmpty else {
    FileHandle.standardError.write(Data("name the chat model with --model NAME or OBSERVER_LLM_MODEL\n".utf8))
    exit(2)
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let evalDirectory = root.appending(path: "eval/review")
let samples = root.appending(path: "eval/llm/samples")

func load<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T {
    try JSONDecoder().decode(T.self, from: try Data(contentsOf: url))
}

let cases = try load(Cases.self, evalDirectory.appending(path: "cases.json"))
let brain = FakeBrain(pages: try load(Brain.self, evalDirectory.appending(path: "brain.json")).pages)
let prompts: ReviewPrompts =
    try promptsDirectory.map { try ReviewPrompts(directory: URL(fileURLWithPath: $0)) } ?? ReviewPrompts.load()
// The key file the chat model had before it became optional, so the requests stay the same.
let config = ChatEndpoint(model: model, apiKeyFile: ObserverConfig.legacyLLMKeyFile)
let reviewer = TranscriptReviewer(
    model: GatewayLanguageModel(config: config), modelName: config.model, prompts: { prompts })
let sessionID = try SessionID("20261118-130600-meeting-eval0001")
let profile = Profile(id: try ProfileID("eval"), name: "Eval")
let userName = "Ture"

/// `[hh:mm:ss] Speaker: text` lines as a transcript; "Minä" is the user's microphone.
func transcript(_ text: String) -> ObserverCore.Transcript {
    var segments: [TranscriptSegment] = []
    for line in text.split(separator: "\n") {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
        let clock = line[line.index(after: line.startIndex)..<close].split(separator: ":").compactMap { Double($0) }
        let start = clock.count == 3 ? clock[0] * 3600 + clock[1] * 60 + clock[2] : 0
        let rest = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
        guard let colon = rest.firstIndex(of: ":") else { continue }
        let speaker = String(rest[..<colon])
        let body = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        let mine = speaker == "Minä"
        segments.append(
            TranscriptSegment(
                start: start, end: start + 5, speaker: mine ? userName : speaker, track: mine ? .mic : .system,
                text: body))
    }
    return ObserverCore.Transcript(sessionID: sessionID, segments: segments)
}

// MARK: Scoring

func key(_ term: String) -> String { TermCorrector.normalized(term).lowercased() }

struct PlantResult: Codable {
    var right: String
    var heard: String
    var kind: String
    var places: Int
    /// corrected, wrong, asked, missed
    var outcome: String
}

struct RunResult: Codable {
    var run: Int
    var seconds: Double
    var suspectSeconds: Double
    var settleSeconds: Double
    var parts: Int
    var skippedParts: Int
    var suspects: Int
    var rightCorrections: Int
    var wrongCorrections: Int
    /// Case-only corrections, and right corrections of misrecognitions the sample already had.
    var neutralCorrections: Int
    var plantsCorrected: Int
    var plantsAsked: Int
    var plantsMissed: Int
    var questions: Int
    var questionsOnPlants: Int
    var questionsOnKnown: Int
    var corrections: [String]
    var wrong: [String]
    var questionTexts: [String]
    var plants: [PlantResult]
    var message: String
}

struct CaseResult: Codable {
    var name: String
    var words: Int
    var plants: Int
    var runs: [RunResult]
}

/// Which plant a term refers to: the heard form contains it or it contains the heard form.
func plant(for term: String, in plants: [Cases.Plant]) -> Cases.Plant? {
    let term = key(term)
    return plants.first { plant in
        let heard = key(plant.heard)
        return term.contains(heard) || (heard.contains(term) && term.count >= 3)
    }
}

/// Whether `right` is the planted right form (with or without a case ending, any case).
func isRight(_ right: String, for plant: Cases.Plant) -> Bool {
    let given = key(right)
    let expected = key(plant.right)
    if given == expected { return true }
    // "Laura Nyqvist" for "Nyqvist", "Datadogin" for "Datadog".
    return given.hasSuffix(" " + expected) || (given.hasPrefix(expected) && given.count - expected.count <= 4)
}

var results: [CaseResult] = []
for item in cases.cases where only == nil || item.name == only {
    let url = samples.appending(path: "\(item.base).txt")
    var text = try String(contentsOf: url, encoding: .utf8)
    for edit in cases.edits { text = text.replacingOccurrences(of: edit.find, with: edit.replace) }
    var base = transcript(text)
    var planted: [(Cases.Plant, Int)] = []
    for plant in item.plants {
        let corrector = try TermCorrector(wrong: plant.right, right: plant.heard)
        planted.append((plant, corrector.apply(to: &base)))
    }
    let now = Date()
    let glossary = (item.glossary ?? []).map {
        GlossaryEntry(wrong: $0.wrong, right: $0.right, source: .user, addedAt: now, updatedAt: now)
    }
    print("== \(item.name): \(base.wordCount) words, \(item.plants.count) planted term(s) "
        + planted.map { "\($0.0.heard)×\($0.1)" }.joined(separator: " "))
    var caseResult = CaseResult(name: item.name, words: base.wordCount, plants: item.plants.count, runs: [])
    for run in 1...runs {
        let workspace = ReviewWorkspace(
            transcript: base, limits: .init(maxQuestions: 5), search: item.noBrain == true ? nil : brain)
        for entry in glossary { _ = try? workspace.correct(entry.wrong, to: entry.right, source: .glossary) }
        let preApplied = workspace.corrections.count
        let meta = SessionMeta(id: sessionID, profileID: profile.id, kind: .meeting, title: "", startedAt: now)
        let request = ReviewRequest(
            meta: meta, directory: FileManager.default.temporaryDirectory, profile: profile, glossary: glossary,
            userDisplayName: userName, limits: workspace.limits)
        let report: ReviewReport
        do {
            let showProgress = verbose
            report = try await reviewer.run(request, in: workspace) { if showProgress { print("   … \($0)") } }
        } catch {
            print("   run \(run) failed: \(error)")
            continue
        }

        var right = 0
        var wrong: [String] = []
        var neutral = 0
        var fixed: [String: String] = [:]
        let corrections = Array(workspace.corrections.dropFirst(preApplied))
        let known = item.known ?? []
        for correction in corrections {
            let line = "\(correction.wrong) → \(correction.right) [\(correction.source.rawValue) ×\(correction.count)]"
            if let plant = plant(for: correction.wrong, in: item.plants) {
                if isRight(correction.right, for: plant) {
                    right += 1
                    fixed[key(plant.heard)] = "corrected"
                } else {
                    wrong.append(line)
                    fixed[key(plant.heard)] = "wrong"
                }
            } else if let error = plant(for: correction.wrong, in: known), isRight(correction.right, for: error) {
                neutral += 1
            } else if key(correction.wrong) == key(correction.right) {
                neutral += 1
            } else {
                wrong.append(line)
            }
        }
        let questions = workspace.questions
        var asked = 0
        var askedKnown = 0
        for question in questions {
            if let plant = plant(for: question.term, in: item.plants) {
                asked += 1
                if fixed[key(plant.heard)] == nil { fixed[key(plant.heard)] = "asked" }
            } else if plant(for: question.term, in: known) != nil {
                askedKnown += 1
            }
        }
        let plants = planted.map { plant, places in
            PlantResult(
                right: plant.right, heard: plant.heard, kind: plant.kind, places: places,
                outcome: fixed[key(plant.heard)] ?? "missed")
        }
        let result = RunResult(
            run: run, seconds: report.seconds, suspectSeconds: report.suspectSeconds, settleSeconds: report.settleSeconds,
            parts: report.parts, skippedParts: report.skippedParts, suspects: report.suspects.count,
            rightCorrections: right, wrongCorrections: wrong.count, neutralCorrections: neutral,
            plantsCorrected: plants.filter { $0.outcome == "corrected" }.count,
            plantsAsked: plants.filter { $0.outcome == "asked" }.count,
            plantsMissed: plants.filter { $0.outcome == "missed" }.count, questions: questions.count,
            questionsOnPlants: asked, questionsOnKnown: askedKnown,
            corrections: corrections.map { "\($0.wrong) → \($0.right) [\($0.source.rawValue) ×\($0.count)]" },
            wrong: wrong, questionTexts: questions.map { "\($0.term): \($0.text)" }, plants: plants,
            message: report.outcome.message)
        caseResult.runs.append(result)
        print(
            String(
                format: "   run %d: %.1f s (suspects %.1f s, settle %.1f s), %d suspect(s); corrections right %d wrong %d neutral %d; plants corrected %d asked %d missed %d; questions %d (%d on plants, %d on known)",
                run, result.seconds, result.suspectSeconds, result.settleSeconds, result.suspects, right, wrong.count,
                neutral, result.plantsCorrected, result.plantsAsked, result.plantsMissed, questions.count, asked, askedKnown))
        if verbose || !wrong.isEmpty {
            for line in wrong { print("      WRONG \(line)") }
        }
        if verbose {
            for line in result.corrections { print("      correction \(line)") }
            for line in result.questionTexts { print("      question \(line)") }
            for suspect in report.suspects {
                print("      suspect \(suspect.heard) → \(suspect.likely) (\(suspect.kind)\(suspect.known ? ", known name" : ""))")
            }
            print(report.outcome.message.split(separator: "\n").map { "      | \($0)" }.joined(separator: "\n"))
        }
    }
    results.append(caseResult)
}

if let outFile {
    struct Output: Encodable {
        var model: String
        var date: String
        var runsPerCase: Int
        var cases: [CaseResult]
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let output = Output(
        model: config.model, date: ISO8601DateFormatter().string(from: Date()), runsPerCase: runs, cases: results)
    try encoder.encode(output).write(to: URL(fileURLWithPath: outFile))
    print("wrote \(outFile)")
}
