import Foundation
import LearningCore
import Persistence
import OSLog

/// One adapter covering LM Studio, DeepSeek, Groq, OpenRouter, Mistral, Together, and
/// OpenAI itself.
///
/// The `/v1/chat/completions` shape is the closest thing this space has to a standard, so a
/// single conformance covers most of the field — which is the point of the provider
/// protocol (`FR-AIO-04`).
public actor OpenAICompatibleProvider: ModelProvider {
    public nonisolated let kind: ProviderKind
    private let baseURL: URL
    private let keychainAccount: String?
    private let session: URLSession
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "openai-compatible")

    public init(kind: ProviderKind = .openAICompatible, baseURL: URL,
                keychainAccount: String?, session: URLSession = .shared) {
        self.kind = kind
        self.baseURL = baseURL
        self.keychainAccount = keychainAccount
        self.session = session
    }

    public func availableModels() async throws -> [String] {
        var request = URLRequest(url: baseURL.appending(path: "v1/models"))
        try authorize(&request)
        let (data, response) = try await session.data(for: request)
        try Self.check(response, data: data)

        struct Models: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        return (try? JSONDecoder().decode(Models.self, from: data).data.map(\.id)) ?? []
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
        var urlRequest = URLRequest(url: baseURL.appending(path: "v1/chat/completions"))
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = request.timeout
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try authorize(&urlRequest)
        urlRequest.httpBody = try Self.body(for: request, stream: false)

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

        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message
                let finishReason: String?
                enum CodingKeys: String, CodingKey { case message, finishReason = "finish_reason" }
            }
            struct Usage: Decodable {
                let promptTokens: Int?
                let completionTokens: Int?
                enum CodingKeys: String, CodingKey {
                    case promptTokens = "prompt_tokens"
                    case completionTokens = "completion_tokens"
                }
            }
            let choices: [Choice]
            let usage: Usage?
        }

        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let choice = reply.choices.first else {
            throw ProviderError.malformedResponse(String(decoding: data.prefix(200), as: UTF8.self))
        }

        return CompletionResponse(
            text: choice.message.content ?? "",
            usage: TokenUsage(input: reply.usage?.promptTokens ?? request.estimatedInputTokens,
                              output: reply.usage?.completionTokens ?? 0,
                              isEstimated: reply.usage == nil),
            finishReason: choice.finishReason == "length" ? .length : .stop,
            modelID: request.model
        )
    }

    public nonisolated func stream(_ request: CompletionRequest)
        -> AsyncThrowingStream<StreamChunk, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var urlRequest = URLRequest(url: baseURL.appending(path: "v1/chat/completions"))
                    urlRequest.httpMethod = "POST"
                    urlRequest.timeoutInterval = request.timeout
                    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    try authorize(&urlRequest)
                    urlRequest.httpBody = try Self.body(for: request, stream: true)

                    let (bytes, response) = try await session.bytes(for: urlRequest)
                    try Self.check(response, data: Data())

                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data: ") else { continue }
                        let payload = String(line.dropFirst(6))
                        if payload == "[DONE]" {
                            continuation.yield(StreamChunk(text: "", isFinal: true))
                            break
                        }
                        guard let data = payload.data(using: .utf8),
                              let object = try? JSONSerialization.jsonObject(with: data)
                                as? [String: Any],
                              let choices = object["choices"] as? [[String: Any]],
                              let delta = choices.first?["delta"] as? [String: Any],
                              let text = delta["content"] as? String, !text.isEmpty
                        else { continue }
                        continuation.yield(StreamChunk(text: text))
                    }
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

    /// `nonisolated`: reads only immutable configuration and the Keychain, both of which
    /// are safe from any isolation domain.
    private nonisolated func authorize(_ request: inout URLRequest) throws {
        guard let account = keychainAccount else { return }   // LM Studio needs no key
        guard let key = try Keychain.string(service: .provider, account: account) else {
            throw ProviderError.unauthorized
        }
        // `reveal()` is the only way out of Redacted, and it happens here, at the last
        // possible moment, never near a log statement.
        request.setValue("Bearer \(key.reveal())", forHTTPHeaderField: "Authorization")
    }

    private nonisolated static func body(for request: CompletionRequest,
                                         stream: Bool) throws -> Data {
        var messages: [[String: String]] = []
        if let system = request.system {
            messages.append(["role": "system", "content": system])
        }
        messages += request.messages.map { ["role": $0.role.rawValue, "content": $0.content] }

        var body: [String: Any] = [
            "model": request.model,
            "messages": messages,
            "stream": stream,
            "max_tokens": request.maxOutputTokens,
            "temperature": request.temperature,
        ]
        if !request.stopSequences.isEmpty { body["stop"] = request.stopSequences }

        if let schema = request.jsonSchema,
           let object = try? JSONSerialization.jsonObject(with: Data(schema.utf8)) {
            body["response_format"] = [
                "type": "json_schema",
                "json_schema": ["name": "output", "strict": true, "schema": object],
            ]
        }
        return try JSONSerialization.data(withJSONObject: body)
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
            // Honour Retry-After when the provider sends it; the quota ledger uses it to
            // park the window rather than retrying blind.
            let retryAfter = (http.value(forHTTPHeaderField: "Retry-After")).flatMap(TimeInterval.init)
            throw ProviderError.rateLimited(retryAfter: retryAfter)
        case 400..<500:
            throw ProviderError.badRequest(String(decoding: data.prefix(200), as: UTF8.self))
        default:
            throw ProviderError.serverError(status: http.statusCode)
        }
    }
}
