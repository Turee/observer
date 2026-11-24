import Foundation

/// The summariser's prompts and JSON schema, shipped as the package resource
/// `Observer_ObserverCore.bundle/…/llm` (copies of `eval/llm/prompts` and `eval/llm/schema.json`).
///
/// SwiftPM's generated `Bundle.module` only looks next to the executable and in
/// the build directory, and stops the process when it finds nothing, which
/// breaks in a hand-assembled `.app`. This loader instead searches, in order:
/// `Contents/Resources` of the main bundle (Observer.app, where
/// scripts/build-app.sh puts it), the main bundle's own directory and the
/// executable's directory (the `observer` CLI in `.build/…`), the directory of
/// the binary ObserverCore is linked into and its parents (test bundles), and
/// the directories of loaded bundles. It throws instead of crashing.
public struct PromptLibrary: Sendable {
    public static let bundleName = "Observer_ObserverCore.bundle"

    /// The prompt pairs: a meeting's notes, a saved thread's notes, the
    /// map-reduce merge, and reading a saved image (``ImageReadingRequest``).
    public enum Kind: String, Sendable, CaseIterable { case meeting, slack, reduce, image }

    /// Directory holding `prompts/` and `schema.json`.
    public let directory: URL
    /// The raw JSON schema (`schema.json`) sent as `response_format.json_schema.schema`.
    public let schema: Data
    private let prompts: [String: String]

    /// Loads from the first resource bundle found (see the type documentation).
    public static func load() throws -> PromptLibrary {
        for candidate in candidateBundleURLs() {
            let directory = candidate.appending(path: "Contents/Resources/llm", directoryHint: .isDirectory)
            let flat = candidate.appending(path: "llm", directoryHint: .isDirectory)
            for root in [directory, flat] where FileManager.default.fileExists(atPath: root.appending(path: "schema.json").path) {
                return try PromptLibrary(directory: root)
            }
        }
        throw ObserverError.notFound(
            "LLM prompts not found: no \(bundleName) in \(candidateBundleURLs().map { $0.deletingLastPathComponent().path }.joined(separator: ", "))")
    }

    /// Loads prompts from `directory` (containing `prompts/*.txt` and `schema.json`).
    public init(directory: URL) throws {
        self.directory = directory
        guard let schema = FileManager.default.contents(atPath: directory.appending(path: "schema.json").path),
            (try? JSONSerialization.jsonObject(with: schema)) is [String: Any]
        else {
            throw ObserverError.invalidValue("\(directory.path)/schema.json is missing or not a JSON object")
        }
        self.schema = schema
        var prompts: [String: String] = [:]
        for kind in Kind.allCases.map(\.rawValue) {
            for role in ["system", "user"] {
                let url = directory.appending(path: "prompts/\(kind).\(role).txt")
                guard let data = FileManager.default.contents(atPath: url.path) else {
                    throw ObserverError.notFound("prompt \(url.path) is missing")
                }
                prompts["\(kind).\(role)"] = String(decoding: data, as: UTF8.self)
            }
        }
        self.prompts = prompts
    }

    public func system(_ kind: Kind) -> String { prompts["\(kind.rawValue).system"] ?? "" }

    /// The user prompt of `kind` with every `{{NAME}}` placeholder replaced by `values[NAME]`.
    public func user(_ kind: Kind, _ values: [String: String]) -> String {
        Self.render(prompts["\(kind.rawValue).user"] ?? "", values)
    }

    /// Replaces `{{KEY}}` placeholders; unknown placeholders are left as they are.
    /// One pass over the template: a placeholder that appears inside a value
    /// (for example in text read from an image) is not filled.
    public static func render(_ template: String, _ values: [String: String]) -> String {
        var result = ""
        var rest = template[...]
        while let open = rest.range(of: "{{") {
            result += rest[..<open.lowerBound]
            let after = rest[open.upperBound...]
            if let close = after.range(of: "}}"), let value = values[String(after[..<close.lowerBound])] {
                result += value
                rest = after[close.upperBound...]
            } else {
                result += "{{"
                rest = after
            }
        }
        return result + rest
    }

    static func candidateBundleURLs() -> [URL] { resourceBundleCandidates(named: bundleName) }

    /// Where a SwiftPM resource bundle called `name` may be, in the order
    /// described on the type (shared with ObserverAgent's prompts).
    public static func resourceBundleCandidates(named name: String) -> [URL] {
        var directories: [URL] = []
        if let resources = Bundle.main.resourceURL { directories.append(resources) }
        directories.append(Bundle.main.bundleURL)
        if let executable = Bundle.main.executableURL { directories.append(executable.deletingLastPathComponent()) }
        // The binary ObserverCore is linked into (an app, a CLI, or a test bundle's
        // executable deep inside `X.xctest/Contents/MacOS/`), and its ancestors.
        var info = Dl_info()
        if dladdr(#dsohandle, &info) != 0, let name = info.dli_fname {
            var directory = URL(fileURLWithPath: String(cString: name)).deletingLastPathComponent()
            for _ in 0..<5 {
                directories.append(directory)
                directory = directory.deletingLastPathComponent()
            }
        }
        for bundle in Bundle.allBundles {
            directories.append(bundle.bundleURL.deletingLastPathComponent())
        }
        var seen = Set<String>()
        return directories.compactMap { directory in
            let url = directory.appending(path: name, directoryHint: .isDirectory).standardizedFileURL
            return seen.insert(url.path).inserted ? url : nil
        }
    }
}
