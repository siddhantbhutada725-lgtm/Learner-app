import Foundation
import LearningCore
import OSLog

/// Local inference over `localhost` HTTP (ADR-007).
///
/// Out-of-process on purpose: a 7B model in-process adds 4–8 GB to the app's resident set
/// and makes the memory profile hostage to model choice. Here the OS can page and evict the
/// model independently, Ollama handles download and quantisation, and the app stays inside
/// its 180 MB budget.
public actor OllamaProvider: ModelProvider {
    public nonisolated let kind: ProviderKind = .ollama

    private let baseURL: URL
    private let session: URLSession
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "ollama")

    public init(baseURL: URL = URL(string: "http://localhost:11434")!,
                session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public func availableModels() async throws -> [String] {
        let (data, response) = try await session.data(from: baseURL.appending(path: "api/tags"))
        try Self.check(response, data: data)
        struct Tags: Decodable {
            struct Model: Decodable { let name: String }
            let models: [Model]
        }
        return (try? JSONDecoder().decode(Tags.self, from: data).models.map(\.name)) ?? []
    }

    public func health() async -> ProviderHealth {
        let start = ContinuousClock.now
        do {
            let models = try await availableModels()
            return ProviderHealth(
                isReachable: true,
                latencyMS: Int((ContinuousClock.now - start).inMilliseconds),
                detail: "\(models.count) model\(models.count == 1 ? "" : "s")"
            )
        } catch {
            // Ollama not running is the common case, not an emergency. The app works
            // without it, with a reduced free tier.
            return ProviderHealth(isReachable: false, detail: "Ollama isn't running")
        }
    }

    public func complete(_ request: CompletionRequest) async throws -> CompletionResponse {
        var urlRequest = URLRequest(url: baseURL.appending(path: "api/chat"))
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = request.timeout
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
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
            struct Message: Decodable { let content: String }
            let message: Message
            let promptEvalCount: Int?
            let evalCount: Int?
            let doneReason: String?

            enum CodingKeys: String, CodingKey {
                case message
                case promptEvalCount = "prompt_eval_count"
                case evalCount = "eval_count"
                case doneReason = "done_reason"
            }
        }

        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw ProviderError.malformedResponse(String(decoding: data.prefix(200), as: UTF8.self))
        }

        // A thinking model that ran out of budget mid-thought returns an empty string with
        // `done_reason: length`. Say what actually happened rather than letting an empty
        // string travel on to the validator and come back as "not JSON".
        if reply.message.content.isEmpty, reply.doneReason == "length" {
            throw ProviderError.outputBudgetExhausted
        }

        return CompletionResponse(
            text: reply.message.content,
            usage: TokenUsage(input: reply.promptEvalCount ?? request.estimatedInputTokens,
                              output: reply.evalCount ?? 0,
                              isEstimated: reply.promptEvalCount == nil),
            finishReason: reply.doneReason == "length" ? .length : .stop,
            modelID: request.model
        )
    }

    public nonisolated func stream(_ request: CompletionRequest)
        -> AsyncThrowingStream<StreamChunk, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var urlRequest = URLRequest(url: baseURL.appending(path: "api/chat"))
                    urlRequest.httpMethod = "POST"
                    urlRequest.timeoutInterval = request.timeout
                    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    urlRequest.httpBody = try Self.body(for: request, stream: true)

                    let (bytes, response) = try await session.bytes(for: urlRequest)
                    try Self.check(response, data: Data())

                    // Ollama streams newline-delimited JSON rather than SSE.
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard let data = line.data(using: .utf8),
                              let object = try? JSONSerialization.jsonObject(with: data)
                                as? [String: Any] else { continue }

                        let text = (object["message"] as? [String: Any])?["content"] as? String
                        let done = object["done"] as? Bool ?? false

                        if done {
                            continuation.yield(StreamChunk(
                                text: text ?? "", isFinal: true,
                                usage: TokenUsage(input: object["prompt_eval_count"] as? Int ?? 0,
                                                  output: object["eval_count"] as? Int ?? 0)))
                        } else if let text, !text.isEmpty {
                            continuation.yield(StreamChunk(text: text))
                        }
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

    /// `nonisolated` and returning `Data`: it touches no actor state, and `[String: Any]`
    /// is not `Sendable` so it must not cross the boundary into the streaming task.
    private nonisolated static func body(for request: CompletionRequest,
                                         stream: Bool) throws -> Data {
        var messages: [[String: String]] = []
        if let system = request.system {
            messages.append(["role": "system", "content": system])
        }
        messages += request.messages.map { ["role": $0.role.rawValue, "content": $0.content] }

        var options: [String: Any] = [
            "temperature": request.temperature,
            "num_predict": request.maxOutputTokens,
            // **Ollama's default context is 4,096 tokens regardless of what the model can
            // do**, and it is not inferred from `num_predict`. Asking for 8,192 output
            // tokens in a 4,096 window does not fail — `--context-shift` silently slides the
            // window, so the model loses the start of its own reply while still writing the
            // end of it. A batch that context-shifts mid-array produces exactly the
            // structurally broken JSON this app has been repairing, and generation crawls.
            //
            // Sized from the actual request: what goes in, what may come out, and a margin
            // for the estimate being a character-count approximation. Capped at 32k because
            // the window is allocated as KV cache whether it is used or not.
            "num_ctx": min(max(request.estimatedInputTokens + request.maxOutputTokens
                               + 1_024, 4_096), 32_768),
        ]
        if !request.stopSequences.isEmpty { options["stop"] = request.stopSequences }

        var body: [String: Any] = [
            "model": request.model,
            "messages": messages,
            "stream": stream,
            "options": options,
            // Harmless on models that don't reason; decisive on ones that do. See
            // `CompletionRequest.allowsReasoning`.
            "think": request.allowsReasoning,
            // Without this Ollama unloads the model after ~5 minutes, and the next call
            // pays a multi-second reload. Keeping it warm is the difference between a
            // usable local tier and one that feels broken.
            "keep_alive": "10m",
        ]

        if let schema = request.jsonSchema,
           let object = try? JSONSerialization.jsonObject(with: Data(schema.utf8)) {
            body["format"] = object
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    private static func check(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        switch http.statusCode {
        case 200..<300: return
        case 404:
            throw ProviderError.modelNotFound(String(decoding: data.prefix(200), as: UTF8.self))
        case 429:
            throw ProviderError.rateLimited(retryAfter: nil)
        case 400..<500:
            throw ProviderError.badRequest(String(decoding: data.prefix(200), as: UTF8.self))
        default:
            throw ProviderError.serverError(status: http.statusCode)
        }
    }
}
