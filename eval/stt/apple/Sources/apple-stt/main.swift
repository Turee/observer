// Evaluation transcriber for Apple's Speech framework, on-device only.
//
//   apple-stt probe [LOCALE]                    what the framework reports (no audio is processed)
//   apple-stt authorize                         request SFSpeechRecognizer authorization (system dialog)
//   apple-stt install [LOCALE] [--dictation]    download the on-device model assets for LOCALE
//   apple-stt transcribe --engine E --name N --out-dir D [--context TERMS.txt] [--word-times]
//                        [--custom-lm DIR [--lm-count N] [--lm-weight W]]
//                        [--limit K] [--attempts N] [--chunk SECONDS] --manifest A.jsonl [B.jsonl ...]
//
// Engines:
//   transcriber  SpeechAnalyzer + SpeechTranscriber (the macOS 26+ long-form model)
//   dictation    SpeechAnalyzer + DictationTranscriber (the older dictation model, new API)
//   sfspeech     SFSpeechRecognizer with requiresOnDeviceRecognition = true; refuses to run
//                unless supportsOnDeviceRecognition is true for the locale
//
// Manifest rows: {"id", "audio", "duration", "ref"} (see ../prepare_data.py).
// Output: <out-dir>/<name>__<manifest stem>.jsonl with {"id", "hyp", "seconds", "duration",
// "segments": [{"start", "end", "text"}]} per row, the format ../score.py reads.
import AVFoundation
import CoreMedia
import Foundation
import Speech

setvbuf(stdout, nil, _IOLBF, 0)

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("apple-stt: \(message)\n".utf8))
    exit(1)
}

func seconds(_ t: CMTime) -> Double { t.isValid && t.isNumeric ? t.seconds : .nan }

func authName(_ s: SFSpeechRecognizerAuthorizationStatus) -> String {
    switch s {
    case .notDetermined: "notDetermined"
    case .denied: "denied"
    case .restricted: "restricted"
    case .authorized: "authorized"
    @unknown default: "unknown(\(s.rawValue))"
    }
}

func statusName(_ s: AssetInventory.Status) -> String {
    switch s {
    case .unsupported: "unsupported"
    case .downloading: "downloading"
    case .supported: "supported (not installed)"
    case .installed: "installed"
    @unknown default: "unknown"
    }
}

// MARK: - Arguments

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { fail("usage: apple-stt probe|install|transcribe ...") }
args.removeFirst()

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func flag(_ name: String) -> Bool { args.contains(name) }
func values(after name: String) -> [String] {
    guard let i = args.firstIndex(of: name) else { return [] }
    return Array(args[(i + 1)...].prefix { !$0.hasPrefix("--") })
}
let localeID = (args.first.flatMap { $0.hasPrefix("--") ? nil : $0 }) ?? option("--locale") ?? "fi_FI"
let requested = Locale(identifier: localeID)

// MARK: - Probe

func probe() async {
    print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("requested locale: \(requested.identifier)")

    print("\n== SpeechTranscriber")
    print("isAvailable: \(SpeechTranscriber.isAvailable)")
    let st = await SpeechTranscriber.supportedLocales.map(\.identifier).sorted()
    print("supportedLocales (\(st.count)): \(st.joined(separator: " "))")
    print("installedLocales: \(await SpeechTranscriber.installedLocales.map(\.identifier).sorted())")
    let stEq = await SpeechTranscriber.supportedLocale(equivalentTo: requested)
    print("supportedLocale(equivalentTo: \(requested.identifier)): \(stEq?.identifier ?? "nil")")
    if let stEq {
        let m = SpeechTranscriber(locale: stEq, preset: .transcription)
        print("asset status: \(statusName(await AssetInventory.status(forModules: [m])))")
        print("compatible formats: \(await m.availableCompatibleAudioFormats.map(\.description))")
    }

    print("\n== DictationTranscriber")
    let dt = await DictationTranscriber.supportedLocales.map(\.identifier).sorted()
    print("supportedLocales (\(dt.count)): \(dt.joined(separator: " "))")
    print("installedLocales: \(await DictationTranscriber.installedLocales.map(\.identifier).sorted())")
    let dtEq = await DictationTranscriber.supportedLocale(equivalentTo: requested)
    print("supportedLocale(equivalentTo: \(requested.identifier)): \(dtEq?.identifier ?? "nil")")
    if let dtEq {
        let m = DictationTranscriber(locale: dtEq, preset: .longDictation)
        print("asset status: \(statusName(await AssetInventory.status(forModules: [m])))")
    }

    print("\n== AssetInventory")
    print("maximumReservedLocales: \(AssetInventory.maximumReservedLocales)")
    print("reservedLocales: \(await AssetInventory.reservedLocales.map(\.identifier))")

    print("\n== SFSpeechRecognizer")
    print("authorizationStatus: \(authName(SFSpeechRecognizer.authorizationStatus()))")
    let sf = SFSpeechRecognizer.supportedLocales().map(\.identifier).sorted()
    print("supportedLocales (\(sf.count)): \(sf.joined(separator: " "))")
    if let r = SFSpeechRecognizer(locale: requested) {
        print("recognizer locale: \(r.locale.identifier) isAvailable: \(r.isAvailable) supportsOnDeviceRecognition: \(r.supportsOnDeviceRecognition)")
    } else {
        print("SFSpeechRecognizer(locale: \(requested.identifier)) = nil")
    }
    print("\n== SFCustomLanguageModelData")
    print("supportedPhonemes(\(requested.identifier)) count: \(SFCustomLanguageModelData.supportedPhonemes(locale: requested).count)")
}

// MARK: - Install

func install() async throws {
    let module: any SpeechModule
    if flag("--dictation") {
        guard let l = await DictationTranscriber.supportedLocale(equivalentTo: requested) else { fail("DictationTranscriber does not support \(requested.identifier)") }
        module = DictationTranscriber(locale: l, preset: .longDictation)
    } else {
        guard let l = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else { fail("SpeechTranscriber does not support \(requested.identifier)") }
        module = SpeechTranscriber(locale: l, preset: .transcription)
    }
    print("status before: \(statusName(await AssetInventory.status(forModules: [module])))")
    if let req = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
        let t0 = Date()
        let progress = req.progress
        let ticker = Task {
            while !Task.isCancelled {
                print(String(format: "  %.0f%% (%lld/%lld)", progress.fractionCompleted * 100, progress.completedUnitCount, progress.totalUnitCount))
                try? await Task.sleep(for: .seconds(5))
            }
        }
        try await req.downloadAndInstall()
        ticker.cancel()
        print(String(format: "downloaded and installed in %.0f s", Date().timeIntervalSince(t0)))
    } else {
        print("no installation request (already installed)")
    }
    print("status after: \(statusName(await AssetInventory.status(forModules: [module])))")
    print("reservedLocales: \(await AssetInventory.reservedLocales.map(\.identifier))")
}

// MARK: - Transcription

struct Segment: Encodable { var start: Double; var end: Double; var text: String; var words: [Word]? }
struct Word: Encodable { var start: Double; var end: Double; var text: String }
struct Row: Encodable { var id: String; var hyp: String; var seconds: Double; var duration: Double; var segments: [Segment]; var errors: [String]? }
struct ManifestRow: Decodable { var id: String; var audio: String; var duration: Double }

let wordTimes = flag("--word-times")
let contextTerms: [String] = option("--context").map { p in
    ((try? String(contentsOfFile: p, encoding: .utf8)) ?? "").split(separator: "\n")
        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
} ?? []

/// --custom-lm DIR: builds an on-device custom language model from the --context terms
/// (SFCustomLanguageModelData, each term as a phrase with count --lm-count, default 100) in
/// DIR and passes it to DictationTranscriber as a .customizedLanguage content hint.
var customLM: SFSpeechLanguageModel.Configuration? = nil

func prepareCustomLM(dir: String, locale: Locale) async throws -> SFSpeechLanguageModel.Configuration {
    let count = option("--lm-count").flatMap(Int.init) ?? 100
    let weight = option("--lm-weight").flatMap(Double.init)
    let base = URL(fileURLWithPath: dir)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let data = SFCustomLanguageModelData(locale: locale, identifier: "dev.ture.observer.eval.glossary", version: "1")
    for t in contextTerms { data.insert(phraseCount: .init(phrase: t, count: count)) }
    let asset = base.appending(path: "glossary.bin")
    try await data.export(to: asset)
    let config = SFSpeechLanguageModel.Configuration(languageModel: base.appending(path: "lm"), vocabulary: base.appending(path: "vocab"),
                                                     weight: weight.map { NSNumber(value: $0) })
    try await SFSpeechLanguageModel.prepareCustomLanguageModel(for: asset, configuration: config, ignoresCache: true)
    return config
}

func words(of text: AttributedString) -> [Word]? {
    guard wordTimes else { return nil }
    var out: [Word] = []
    for run in text.runs {
        guard let r = run.audioTimeRange else { continue }
        let s = String(text[run.range].characters)
        out.append(Word(start: seconds(r.start), end: seconds(r.end), text: s))
    }
    return out
}

func analyzerTranscribe(_ url: URL, dictation: Bool, locale: Locale, range: Range<Int64>?, leadPad: Double) async throws -> [Segment] {
    let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)
    if dictation {
        let m = DictationTranscriber(locale: locale, contentHints: customLM.map { [.customizedLanguage(modelConfiguration: $0)] } ?? [],
                                     transcriptionOptions: [.punctuation],
                                     reportingOptions: [], attributeOptions: [.audioTimeRange])
        let collector = Task { () -> [Segment] in
            var segs: [Segment] = []
            for try await r in m.results where r.isFinal { segs.append(segment(r.range, r.text, shift: leadPad)) }
            return segs
        }
        try await run(SpeechAnalyzer(modules: [m], options: options), module: m, url: url, range: range, leadPad: leadPad)
        return try await collector.value
    } else {
        let m = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                  attributeOptions: [.audioTimeRange])
        let collector = Task { () -> [Segment] in
            var segs: [Segment] = []
            for try await r in m.results where r.isFinal { segs.append(segment(r.range, r.text, shift: leadPad)) }
            return segs
        }
        try await run(SpeechAnalyzer(modules: [m], options: options), module: m, url: url, range: range, leadPad: leadPad)
        return try await collector.value
    }
}

func segment(_ range: CMTimeRange, _ text: AttributedString, shift: Double) -> Segment {
    var w = words(of: text)
    if shift > 0 { w = w?.map { Word(start: $0.start - shift, end: $0.end - shift, text: $0.text) } }
    return Segment(start: seconds(range.start) - shift, end: seconds(range.end) - shift,
                   text: String(text.characters), words: w)
}

/// Feeds the file (or the frame range `range` of it) to the analyzer. With leadPad > 0 the
/// audio is prefixed with that much digital silence (the workaround for the RecogFailed
/// failures, see README); the caller shifts the returned times back.
func run(_ analyzer: SpeechAnalyzer, module: any SpeechModule, url: URL, range: Range<Int64>?, leadPad: Double) async throws {
    if !contextTerms.isEmpty {
        let ctx = AnalysisContext()
        ctx.contextualStrings[.general] = contextTerms
        try await analyzer.setContext(ctx)
    }
    let file = try AVAudioFile(forReading: url)
    if leadPad <= 0 && range == nil {
        if let last = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return
    }
    let fmt = file.processingFormat
    let r = range ?? 0..<file.length
    file.framePosition = r.lowerBound
    let padFrames = AVAudioFrameCount(max(0, leadPad) * fmt.sampleRate)
    let bodyFrames = AVAudioFrameCount(r.count)
    let total = padFrames + bodyFrames
    guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: total),
          let body = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: bodyFrames) else { fail("buffer allocation") }
    try file.read(into: body, frameCount: bodyFrames)
    buf.frameLength = padFrames + body.frameLength
    for ch in 0..<Int(fmt.channelCount) {
        let dst = buf.floatChannelData![ch]
        dst.initialize(repeating: 0, count: Int(padFrames))
        (dst + Int(padFrames)).update(from: body.floatChannelData![ch], count: Int(body.frameLength))
    }
    let conv = try await AnalyzerInputConverter.converter(compatibleWith: [module])
    var inputs = try conv.convert(buf, at: nil)
    inputs += try conv.flush()
    let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
    for i in inputs { cont.yield(i) }
    cont.finish()
    try await analyzer.start(inputSequence: stream)
    try await analyzer.finalizeAndFinishThroughEndOfInput()
}

/// Cut points for --chunk: windows of at most `maxSeconds`, each ending at the quietest 20 ms
/// frame of its last 8 s (a crude stand-in for the whisper adapter's Silero VAD cuts).
func chunkRanges(_ url: URL, maxSeconds: Double) throws -> [Range<Int64>] {
    let file = try AVAudioFile(forReading: url)
    let sr = file.processingFormat.sampleRate
    let n = file.length
    let maxLen = Int64(maxSeconds * sr)
    if n <= maxLen { return [0..<n] }
    guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(n)) else { fail("buffer allocation") }
    try file.read(into: buf)
    let x = buf.floatChannelData![0]
    let hop = Int64(0.02 * sr)
    var out: [Range<Int64>] = []
    var pos: Int64 = 0
    while n - pos > maxLen {
        let searchFrom = pos + maxLen - Int64(8 * sr)
        var best = pos + maxLen, bestE = Float.greatestFiniteMagnitude
        var f = searchFrom
        while f + hop <= pos + maxLen {
            var e: Float = 0
            for i in f..<(f + hop) { e += x[Int(i)] * x[Int(i)] }
            if e < bestE { bestE = e; best = f + hop / 2 }
            f += hop
        }
        out.append(pos..<best)
        pos = best
    }
    out.append(pos..<n)
    return out
}

final class SFBox: @unchecked Sendable { var done = false }

func sfTranscribe(_ url: URL, recognizer: SFSpeechRecognizer) async throws -> [Segment] {
    // Hard rule: never let SFSpeechRecognizer fall back to Apple's servers.
    precondition(recognizer.supportsOnDeviceRecognition)
    let req = SFSpeechURLRecognitionRequest(url: url)
    req.requiresOnDeviceRecognition = true
    req.shouldReportPartialResults = false
    req.addsPunctuation = true
    req.taskHint = .dictation
    if !contextTerms.isEmpty { req.contextualStrings = contextTerms }
    let box = SFBox()
    return try await withCheckedThrowingContinuation { cont in
        var finals: [Segment] = []
        _ = recognizer.recognitionTask(with: req) { result, error in
            if box.done { return }
            if let result {
                if result.isFinal {
                    let segs = result.bestTranscription.segments
                    let w: [Word]? = wordTimes ? segs.map { Word(start: $0.timestamp, end: $0.timestamp + $0.duration, text: $0.substring) } : nil
                    let start = segs.first?.timestamp ?? 0
                    let end = segs.last.map { $0.timestamp + $0.duration } ?? 0
                    finals.append(Segment(start: start, end: end, text: result.bestTranscription.formattedString, words: w))
                    box.done = true
                    cont.resume(returning: finals)
                }
            } else if let error {
                box.done = true
                let ns = error as NSError
                // "No speech detected" is an empty transcript, not a failure.
                if ns.domain == "kAFAssistantErrorDomain" && (ns.code == 1110 || ns.code == 203) {
                    cont.resume(returning: [])
                } else {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}

func transcribe() async throws {
    let engine = option("--engine") ?? "transcriber"
    guard let name = option("--name"), let outDir = option("--out-dir") else { fail("--name and --out-dir are required") }
    let manifests = values(after: "--manifest")
    guard !manifests.isEmpty else { fail("--manifest is required") }
    let limit = option("--limit").flatMap(Int.init)
    let maxAttempts = option("--attempts").flatMap(Int.init) ?? 4
    // Leading silence for attempts 2, 3, ... (seconds).
    let padSchedule = [0.2, 0.5, 1.0]
    // --chunk S: cut files longer than S seconds into separately transcribed pieces.
    let chunkSeconds = option("--chunk").flatMap(Double.init)
    try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

    var locale = requested
    var recognizer: SFSpeechRecognizer?
    switch engine {
    case "transcriber":
        guard let l = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else { fail("SpeechTranscriber: \(requested.identifier) unsupported") }
        let st = await AssetInventory.status(forModules: [SpeechTranscriber(locale: l, preset: .transcription)])
        guard st == .installed else { fail("SpeechTranscriber assets for \(l.identifier) are \(statusName(st)); run 'apple-stt install'") }
        locale = l
    case "dictation":
        guard let l = await DictationTranscriber.supportedLocale(equivalentTo: requested) else { fail("DictationTranscriber: \(requested.identifier) unsupported") }
        let st = await AssetInventory.status(forModules: [DictationTranscriber(locale: l, preset: .longDictation)])
        guard st == .installed else { fail("DictationTranscriber assets for \(l.identifier) are \(statusName(st)); run 'apple-stt install --dictation'") }
        locale = l
    case "sfspeech":
        guard let r = SFSpeechRecognizer(locale: requested) else { fail("SFSpeechRecognizer: \(requested.identifier) unsupported") }
        guard r.supportsOnDeviceRecognition else {
            fail("SFSpeechRecognizer(\(requested.identifier)).supportsOnDeviceRecognition = false: refusing (would use Apple's servers)")
        }
        let auth = SFSpeechRecognizer.authorizationStatus()
        guard auth == .authorized else { fail("SFSpeechRecognizer authorizationStatus = \(authName(auth)); not requesting from here") }
        r.queue = OperationQueue()
        recognizer = r
    default:
        fail("unknown engine \(engine)")
    }
    if !contextTerms.isEmpty { print("contextual strings: \(contextTerms.count)") }
    if let dir = option("--custom-lm") {
        customLM = try await prepareCustomLM(dir: dir, locale: locale)
        print("custom language model prepared in \(dir)")
    }

    let enc = JSONEncoder()
    enc.outputFormatting = [.withoutEscapingSlashes]
    for manifest in manifests {
        let stem = URL(fileURLWithPath: manifest).deletingPathExtension().lastPathComponent
        let lines = try String(contentsOfFile: manifest, encoding: .utf8).split(separator: "\n")
        var rows = try lines.map { try JSONDecoder().decode(ManifestRow.self, from: Data($0.utf8)) }
        if let limit { rows = Array(rows.prefix(limit)) }
        let outURL = URL(fileURLWithPath: outDir).appending(path: "\(name)__\(stem).jsonl")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        let out = try FileHandle(forWritingTo: outURL)
        var audio = 0.0, wall = 0.0, retriedRows = 0, failedRows = 0
        for r in rows {
            let url = URL(fileURLWithPath: r.audio)
            let clock = ContinuousClock()
            let t0 = clock.now
            var segs: [Segment] = []
            var errors: [String] = []
            var chunkFailed = false
            let ranges: [Range<Int64>?] = chunkSeconds.map { c in (try? chunkRanges(url, maxSeconds: c))?.map { Optional($0) } ?? [nil] } ?? [nil]
            let sampleRate = (try? AVAudioFile(forReading: url).processingFormat.sampleRate) ?? 16000
            for range in ranges {
            let offset = range.map { Double($0.lowerBound) / sampleRate } ?? 0
            var chunkSegs: [Segment] = []
            var chunkErrors: [String] = []
            // A failed request is retried; after the last attempt the row is written with an
            // empty hypothesis (scored as all deletions) and the error, so failures cost WER.
            for attempt in 1...maxAttempts {
                do {
                    switch engine {
                    case "sfspeech": chunkSegs = try await sfTranscribe(url, recognizer: recognizer!)
                    default: chunkSegs = try await analyzerTranscribe(url, dictation: engine == "dictation", locale: locale, range: range,
                                                                  leadPad: attempt == 1 ? 0 : padSchedule[min(attempt - 2, padSchedule.count - 1)])
                    }
                    break
                } catch {
                    chunkErrors.append("\(error)")
                    FileHandle.standardError.write(Data("  \(r.id) attempt \(attempt): \(error)\n".utf8))
                }
            }
            if chunkErrors.count == maxAttempts { chunkFailed = true }
            errors += chunkErrors
            segs += chunkSegs.map { s in
                Segment(start: s.start + offset, end: s.end + offset, text: s.text,
                        words: s.words?.map { Word(start: $0.start + offset, end: $0.end + offset, text: $0.text) })
            }
            }
            let el = clock.now - t0
            let dt = Double(el.components.seconds) + Double(el.components.attoseconds) / 1e18
            let hyp = segs.map { $0.text.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
            audio += r.duration; wall += dt
            if !errors.isEmpty { failedRows += chunkFailed ? 1 : 0; retriedRows += 1 }
            try out.write(contentsOf: enc.encode(Row(id: r.id, hyp: hyp, seconds: dt, duration: r.duration, segments: segs,
                                                     errors: errors.isEmpty ? nil : errors)))
            try out.write(contentsOf: Data("\n".utf8))
        }
        try out.close()
        print(String(format: "%@ %@: %d files, %.0fs audio in %.1fs -> %.1fx; rows with errors %d, failed after %d attempts %d",
                     name, stem, rows.count, audio, wall, wall > 0 ? audio / wall : 0, retriedRows, maxAttempts, failedRows))
    }
}

/// Asks for SFSpeechRecognizer authorization (may show a system dialog); waits at most 30 s.
func authorize() async {
    print("before: \(authName(SFSpeechRecognizer.authorizationStatus()))")
    let result = await withTaskGroup(of: String.self) { group in
        group.addTask {
            await withCheckedContinuation { cont in
                SFSpeechRecognizer.requestAuthorization { cont.resume(returning: authName($0)) }
            }
        }
        group.addTask { try? await Task.sleep(for: .seconds(30)); return "timed out after 30 s (dialog unanswered?)" }
        let first = await group.next()!
        group.cancelAll()
        return first
    }
    print("requestAuthorization: \(result)")
    exit(0)
}

switch command {
case "probe": await probe()
case "authorize": await authorize()
case "install": try await install()
case "transcribe": try await transcribe()
default: fail("unknown command \(command)")
}
