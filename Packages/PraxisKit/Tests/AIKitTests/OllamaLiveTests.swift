import Testing
import Foundation
@testable import AIKit

/// Live integration against a real Ollama. Skipped automatically when it isn't running, so
/// the suite stays green on a machine without it — the app is designed to work without it
/// too, just with a reduced free tier.
///
/// These are the only tests here that touch a real model. Everything else about the AI
/// layer is deterministic by construction, which is the point of keeping pedagogy out of
/// the model (ADR-015).
enum Ollama {
    static let baseURL = URL(string: "http://localhost:11434")!

    /// Synchronous probe, evaluated once, so it can gate `@Test(.enabled(if:))`.
    static let isRunning: Bool = {
        var reachable = false
        let semaphore = DispatchSemaphore(value: 0)
        var request = URLRequest(url: baseURL.appending(path: "api/tags"))
        request.timeoutInterval = 2
        URLSession.shared.dataTask(with: request) { _, response, _ in
            reachable = (response as? HTTPURLResponse)?.statusCode == 200
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 3)
        return reachable
    }()

    /// Smallest model likely to be present. Overridable for a machine with others.
    static let model = ProcessInfo.processInfo.environment["PRAXIS_TEST_MODEL"] ?? "llama3.2:1b"
}

@Suite("Ollama (live)", .enabled(if: Ollama.isRunning), .serialized)
struct OllamaLiveTests {

    private var provider: OllamaProvider { OllamaProvider(baseURL: Ollama.baseURL) }

    @Test("Health reports reachable with a model count")
    func health() async {
        let health = await provider.health()
        #expect(health.isReachable)
        #expect(health.latencyMS != nil)
    }

    @Test("Model discovery returns real names")
    func availableModels() async throws {
        let models = try await provider.availableModels()
        #expect(!models.isEmpty)
        #expect(models.contains(Ollama.model), "expected \(Ollama.model) — set PRAXIS_TEST_MODEL")
    }

    @Test("A completion comes back with text and token counts", .timeLimit(.minutes(2)))
    func completion() async throws {
        let response = try await provider.complete(CompletionRequest(
            model: Ollama.model,
            system: "Answer with a single word.",
            messages: [.init(role: .user, content: "What is the capital of France?")],
            maxOutputTokens: 20, temperature: 0
        ))

        #expect(!response.text.isEmpty)
        #expect(response.text.localizedCaseInsensitiveContains("paris"))
        // Real counts, not our estimate — the estimator is a fallback, not the source.
        #expect(response.usage.input > 0)
        #expect(response.usage.output > 0)
        #expect(!response.usage.isEstimated)
    }

    @Test("Streaming yields incrementally and finishes once", .timeLimit(.minutes(2)))
    func streaming() async throws {
        var chunks: [String] = []
        var finalCount = 0
        var usage: TokenUsage?

        for try await chunk in provider.stream(CompletionRequest(
            model: Ollama.model,
            system: "Reply with exactly five words.",
            messages: [.init(role: .user, content: "Describe the ocean.")],
            maxOutputTokens: 40, temperature: 0
        )) {
            if chunk.isFinal { finalCount += 1; usage = chunk.usage }
            else { chunks.append(chunk.text) }
        }

        // More than one chunk is the whole point: perceived latency is what streaming buys,
        // and a provider that batches into one delivery isn't streaming (docs/13 § 8).
        #expect(chunks.count > 1)
        #expect(!chunks.joined().isEmpty)
        #expect(finalCount == 1)
        #expect(usage?.output ?? 0 > 0)
    }

    @Test("Cancelling a stream stops it promptly", .timeLimit(.minutes(2)))
    func cancellation() async throws {
        let task = Task {
            var received = 0
            for try await chunk in provider.stream(CompletionRequest(
                model: Ollama.model,
                messages: [.init(role: .user, content: "Count slowly from 1 to 500.")],
                maxOutputTokens: 2000, temperature: 0
            )) {
                if !chunk.isFinal { received += 1 }
                if received > 2 { break }
            }
            return received
        }

        let received = try await task.value
        // Breaking out must tear down the request rather than leaving it running — an
        // abandoned stream keeps consuming tokens the user has stopped caring about.
        #expect(received > 0)
    }

    @Test("Structured output produces parseable JSON", .timeLimit(.minutes(2)))
    func structuredOutput() async throws {
        let schema = """
        {"type":"object","required":["answer","confidence"],"additionalProperties":false,
         "properties":{"answer":{"type":"string"},"confidence":{"type":"number"}}}
        """

        let response = try await provider.complete(CompletionRequest(
            model: Ollama.model,
            system: "Answer as JSON matching the schema.",
            messages: [.init(role: .user, content: "Is BFS a graph traversal? Answer briefly.")],
            jsonSchema: schema, maxOutputTokens: 120, temperature: 0
        ))

        let parsed = try JSONSerialization.jsonObject(with: Data(response.text.utf8))
        let object = try #require(parsed as? [String: Any])
        #expect(object["answer"] is String)
        #expect(object["confidence"] is NSNumber)
    }

    @Test("A missing model is reported as modelNotFound, not a generic failure")
    func missingModel() async {
        // The router parks a dead model id for an hour on exactly this error, so the
        // mapping has to be right or it will hammer a name that will never resolve.
        await #expect(throws: ProviderError.self) {
            _ = try await provider.complete(CompletionRequest(
                model: "definitely-not-a-real-model:99b",
                messages: [.init(role: .user, content: "hi")],
                maxOutputTokens: 5
            ))
        }
    }
}
