import Foundation
import LearningCore
import Persistence
import OSLog

/// Google Gemini. The primary free-tier provider (`docs/10 § 3`).
///
/// Its own request shape rather than the OpenAI one, so it gets its own adapter — which is
/// exactly the case the provider protocol exists to absorb.
public actor GeminiProvider: ModelProvider {
    public nonisolated let kind: ProviderKind = .gemini

    private let baseURL: URL
    private let keychainAccount: String
    private let session: URLSession
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "gemini")

    public init(baseURL: URL = URL(string: "https://generativelanguage.googleapis.com")!,
                keychainAccount: String = "gemini",
                session: URLSession = .shared) {
        self.baseURL = baseURL
        self.keychainAccount = keychainAccount
        self.session = session
    }

    public func availableModels() async throws -> [String] {
        var request = URLRequest(url: baseURL.appending(path: "v1beta/models"))
        try authorize(&request)
        let (data, response) = try await session.data(for: request)
        try Self.check(response, data: data)

        struct Models: Decodable {
            struct Model: Decodable { let name: String }
            let models: [Model]
        }
        // Names come back as "models/gemini-2.5-flash"; the catalogue stores the bare id.
        return (try? JSONDecoder().decode(Models.self, from: data).models
            .map { $0.name.replacingOccurrences(of: "models/", with: "") }) ?? []
    }

    public func health() async -> ProviderHealth {
        let start = ContinuousClock.now
        do {
            _ = try await availableModels()
            return ProviderHealth(isReachable: true,
                                  latencyMS: Int((ContinuousClock.now - start).inMilliseconds))
        } catch ProviderError.unauthorized {
            return ProviderHealth(isReachable: false, detail: "Key rejected")
        } catch {
            return ProviderHealth(isReachable: false, detail: "Unreachable")
        }
    }

    public func complete(_ request: CompletionRequest) async throws -> CompletionResponse {
        var urlRequest = URLRequest(
            url: baseURL.appending(path: "v1beta/models/\(request.model):generateContent"))
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = request.timeout
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try authorize(&urlRequest)
        urlRequest.httpBody = try Self.body(for: request)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch is CancellationError {
            throw ProviderError.cancelled
        } catch let error as URLError where error.code == .timedOut {
            throw ProviderError.timeout
        } catch {
            throw ProviderError.unreachable(error.localizedDescription)
        }
        try Self.check(response, data: data)

        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = object["candidates"] as? [[String: Any]],
              let first = candidates.first else {
            throw ProviderError.malformedResponse(String(decoding: data.prefix(200), as: UTF8.self))
        }

        let parts = (first["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
        let text = parts.compactMap { $0["text"] as? String }.joined()

        let usage = object["usageMetadata"] as? [String: Any]
        let finish = first["finishReason"] as? String

        return CompletionResponse(
            text: text,
            usage: TokenUsage(input: usage?["promptTokenCount"] as? Int ?? request.estimatedInputTokens,
                              output: usage?["candidatesTokenCount"] as? Int ?? 0,
                              cached: usage?["cachedContentTokenCount"] as? Int ?? 0,
                              isEstimated: usage == nil),
            finishReason: Self.finishReason(finish),
            modelID: request.model
        )
    }

    public nonisolated func stream(_ request: CompletionRequest)
        -> AsyncThrowingStream<StreamChunk, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var urlRequest = URLRequest(url: baseURL.appending(
                        path: "v1beta/models/\(request.model):streamGenerateContent")
                        .appending(queryItems: [URLQueryItem(name: "alt", value: "sse")]))
                    urlRequest.httpMethod = "POST"
                    urlRequest.timeoutInterval = request.timeout
                    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    try authorize(&urlRequest)
                    urlRequest.httpBody = try Self.body(for: request)

                    let (bytes, response) = try await session.bytes(for: urlRequest)
                    try Self.check(response, data: Data())

                    var usage: TokenUsage?
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data: ") else { continue }
                        guard let data = String(line.dropFirst(6)).data(using: .utf8),
                              let object = try? JSONSerialization.jsonObject(with: data)
                                as? [String: Any] else { continue }

                        if let metadata = object["usageMetadata"] as? [String: Any] {
                            usage = TokenUsage(
                                input: metadata["promptTokenCount"] as? Int ?? 0,
                                output: metadata["candidatesTokenCount"] as? Int ?? 0)
                        }

                        let candidates = object["candidates"] as? [[String: Any]] ?? []
                        let parts = (candidates.first?["content"] as? [String: Any])?["parts"]
                            as? [[String: Any]] ?? []
                        let text = parts.compactMap { $0["text"] as? String }.joined()
                        if !text.isEmpty { continuation.yield(StreamChunk(text: text)) }
                    }
                    continuation.yield(StreamChunk(text: "", isFinal: true, usage: usage))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: ProviderError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private nonisolated func authorize(_ request: inout URLRequest) throws {
        guard let key = try Keychain.string(service: .provider, account: keychainAccount) else {
            throw ProviderError.unauthorized
        }
        // Header rather than a query parameter: keys in URLs end up in logs and history
        // (`docs/14-security.md`).
        request.setValue(key.reveal(), forHTTPHeaderField: "x-goog-api-key")
    }

    private nonisolated static func body(for request: CompletionRequest) throws -> Data {
        var contents: [[String: Any]] = []
        for message in request.messages {
            contents.append([
                // Gemini has no "assistant" role; prior turns are "model".
                "role": message.role == .assistant ? "model" : "user",
                "parts": [["text": message.content]],
            ])
        }

        var config: [String: Any] = [
            "maxOutputTokens": request.maxOutputTokens,
            "temperature": request.temperature,
        ]
        if !request.stopSequences.isEmpty { config["stopSequences"] = request.stopSequences }

        if let schema = request.jsonSchema,
           let object = try? JSONSerialization.jsonObject(with: Data(schema.utf8)) {
            config["responseMimeType"] = "application/json"
            config["responseSchema"] = object
        }

        var body: [String: Any] = ["contents": contents, "generationConfig": config]
        if let system = request.system {
            body["systemInstruction"] = ["parts": [["text": system]]]
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    private static func finishReason(_ raw: String?) -> FinishReason {
        switch raw {
        case "MAX_TOKENS": .length
        case "SAFETY", "PROHIBITED_CONTENT": .contentFilter
        case "STOP", nil: .stop
        default: .other
        }
    }

    private static func check(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        switch http.statusCode {
        case 200..<300: return
        case 401, 403:
            throw ProviderError.unauthorized
        case 404:
            throw ProviderError.modelNotFound(String(decoding: data.prefix(200), as: UTF8.self))
        case 429:
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            throw ProviderError.rateLimited(retryAfter: retryAfter)
        case 400..<500:
            throw ProviderError.badRequest(String(decoding: data.prefix(200), as: UTF8.self))
        default:
            throw ProviderError.serverError(status: http.statusCode)
        }
    }
}
