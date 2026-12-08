import Foundation
import ObserverCore

/// An OpenAI-compatible chat endpoint and model: the settings of
/// ``OpenAIChatProvider`` with the base URL's default filled in. The model has
/// no default: it is whatever the user's endpoint serves. Stores a key *file
/// path*, never a key; without one, requests carry no Authorization header.
public struct ChatEndpoint: Sendable, Hashable {
    public static let defaultBaseURL = "http://127.0.0.1:11434/v1"

    public var baseURL: String
    public var model: String
    /// The file the Bearer key is read from for each request; nil sends no key.
    public var apiKeyFile: String?

    public init(baseURL: String = defaultBaseURL, model: String, apiKeyFile: String? = nil) {
        self.baseURL = baseURL
        self.model = model
        self.apiKeyFile = apiKeyFile
    }

    /// The endpoint an `llm` connection describes; an unset base URL takes its
    /// default. Throws ``ProviderUnavailable`` when the model is not set.
    public init(_ connection: ProviderConnection) throws {
        self.init(
            baseURL: connection[OpenAISettings.baseURL] ?? Self.defaultBaseURL,
            model: try OpenAISettings.model(of: connection, role: .chat),
            apiKeyFile: connection[OpenAISettings.apiKeyFile])
    }
}

/// An OpenAI-compatible transcription endpoint, model and language: the
/// settings of ``OpenAISpeechProvider`` with the base URL's and the language's
/// defaults filled in. The model has no default. The key file is optional
/// (local servers need none).
public struct SpeechEndpoint: Sendable, Equatable {
    public static let defaultBaseURL = "http://127.0.0.1:8178/v1"
    public static let defaultLanguage = "fi"

    public var baseURL: String
    public var model: String
    public var language: String
    /// The file the Bearer key is read from for each request; nil sends no key.
    public var apiKeyFile: String?

    public init(
        baseURL: String = defaultBaseURL, model: String, language: String = defaultLanguage,
        apiKeyFile: String? = nil
    ) {
        self.baseURL = baseURL
        self.model = model
        self.language = language
        self.apiKeyFile = apiKeyFile
    }

    /// The endpoint an `stt` connection describes; an unset base URL or
    /// language takes its default. Throws ``ProviderUnavailable`` when the model is not set.
    public init(_ connection: ProviderConnection) throws {
        self.init(
            baseURL: connection[OpenAISettings.baseURL] ?? Self.defaultBaseURL,
            model: try OpenAISettings.model(of: connection, role: .speech),
            language: connection[OpenAISettings.language] ?? Self.defaultLanguage,
            apiKeyFile: connection[OpenAISettings.apiKeyFile])
    }
}

/// The setting keys of the OpenAI-compatible providers: the keys `llm` and
/// `stt` had before they named their provider, so `observer config set
/// llm.baseURL` and older `config.json` files keep working.
public enum OpenAISettings {
    public static let baseURL = "baseURL"
    public static let model = "model"
    public static let apiKeyFile = "apiKeyFile"
    public static let language = "language"

    /// The connection's model. It has no default, because a model name is
    /// whatever the user's endpoint serves; throws ``ProviderUnavailable``
    /// saying how to set it.
    static func model(of connection: ProviderConnection, role: ProviderRole) throws -> String {
        guard let model = connection[Self.model] else { throw ProviderUnavailable(message: modelNotSet(role)) }
        return model
    }

    /// What the user is told when the model is not set.
    static func modelNotSet(_ role: ProviderRole) -> String {
        "\(role.configKey).\(Self.model) is not set: run observer config set \(role.configKey).\(Self.model) MODEL, "
            + "with a model your endpoint serves"
    }

    /// The model as the user reads it: the setting, or a note that it is not set.
    static func modelName(_ connection: ProviderConnection) -> String { connection[Self.model] ?? "(no model set)" }
}

extension URLRequest {
    /// Sets `Authorization: Bearer <key>` from the key file, read now; sets
    /// nothing when there is no key file. Throws when the file is not readable or empty.
    mutating func setBearerKey(fromFile keyFile: String?) throws {
        guard let keyFile else { return }
        setValue("Bearer \(try KeyFile.read(keyFile))", forHTTPHeaderField: "Authorization")
    }
}

/// The connection check of an OpenAI-compatible endpoint: `GET <baseURL>/models`
/// with the key read from its key file at that moment; the key never appears in the result.
enum EndpointCheck {
    /// The check of a connection: fails with ``OpenAISettings/modelNotSet(_:)``
    /// when the model is not set, otherwise ``run(baseURL:keyFile:transport:timeout:)``.
    static func run(
        _ connection: ProviderConnection, role: ProviderRole, defaultBaseURL: String,
        transport: any HTTPTransport, timeout: TimeInterval
    ) async -> ProviderCheck {
        guard let model = connection[OpenAISettings.model] else {
            return ProviderCheck(ok: false, summary: OpenAISettings.modelNotSet(role))
        }
        return await run(
            baseURL: connection[OpenAISettings.baseURL] ?? defaultBaseURL, keyFile: connection[OpenAISettings.apiKeyFile],
            model: model, transport: transport, timeout: timeout)
    }

    /// `GET <baseURL>/models`: ok when it answers with success. When it lists
    /// models and `model` is not one of them, a notice says so; that is not a
    /// failure, because some servers serve any name they are given.
    static func run(
        baseURL: String, keyFile: String?, model: String? = nil, transport: any HTTPTransport, timeout: TimeInterval
    ) async -> ProviderCheck {
        guard let base = URL(string: baseURL), base.scheme != nil, base.host() != nil else {
            return ProviderCheck(ok: false, summary: "Invalid URL \(baseURL)")
        }
        var request = URLRequest(url: base.appending(path: "models"), timeoutInterval: timeout)
        do {
            try request.setBearerKey(fromFile: keyFile)
        } catch {
            return ProviderCheck(ok: false, summary: "\(error)")
        }
        var notices = [keyFile.map { "key file \(expandTilde($0)) is readable" } ?? "no key file: requests carry no key"]
        let started = Date()
        do {
            let (data, response) = try await transport.send(request)
            let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
            if response.isSuccess, let model, let listed = modelIDs(data), !listed.isEmpty, !listed.contains(model) {
                notices.append("the endpoint does not list the model \(model) (it lists \(listed.joined(separator: ", "))); it may still accept it")
            }
            return ProviderCheck(
                ok: response.isSuccess, summary: "\(baseURL) answered HTTP \(response.statusCode) in \(milliseconds) ms",
                notices: notices)
        } catch {
            var summary = "\(baseURL) is not reachable (\(describe(error)))"
            if (error as? URLError)?.code == .notConnectedToInternet {
                summary += ". If the host is on your local network, allow Observer under Privacy & Security › Local Network"
            }
            return ProviderCheck(ok: false, summary: summary, notices: notices)
        }
    }

    /// `GET <baseURL>/models`: the ids of the models listed, sorted. Throws
    /// ``ProviderUnavailable`` saying what went wrong, never with the key in it.
    static func models(
        baseURL: String, keyFile: String?, transport: any HTTPTransport, timeout: TimeInterval
    ) async throws -> [String] {
        guard let base = URL(string: baseURL), base.scheme != nil, base.host() != nil else {
            throw ProviderUnavailable(message: "Invalid URL \(baseURL)")
        }
        var request = URLRequest(url: base.appending(path: "models"), timeoutInterval: timeout)
        do {
            try request.setBearerKey(fromFile: keyFile)
        } catch {
            throw ProviderUnavailable(message: describe(error))
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch {
            throw ProviderUnavailable(message: "\(baseURL) is not reachable (\(describe(error)))")
        }
        guard response.isSuccess else {
            throw ProviderUnavailable(message: "\(baseURL) answered HTTP \(response.statusCode) for its model list")
        }
        guard let ids = modelIDs(data) else {
            throw ProviderUnavailable(message: "\(baseURL) answered without a model list")
        }
        return ids
    }

    /// The model ids of an OpenAI `GET /models` answer (`{"data": [{"id": …}]}`),
    /// sorted and without repeats; nil when the answer is not such a list.
    static func modelIDs(_ data: Data) -> [String]? {
        struct List: Decodable {
            struct Model: Decodable { var id: String }
            var data: [Model]
        }
        guard let list = try? JSONDecoder().decode(List.self, from: data) else { return nil }
        return Array(Set(list.data.map(\.id))).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func describe(_ error: any Error) -> String {
        if let error = error as? URLError { return error.localizedDescription }
        if let error = error as? ModelClientError { return error.description }
        return "\(error)"
    }
}
