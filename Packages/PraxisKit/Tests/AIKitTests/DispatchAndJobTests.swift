import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import TestSupport
@testable import AIKit

/// A provider that answers from a script, so the dispatch path can be tested without a
/// network or a model.
private actor StubProvider: ModelProvider {
    nonisolated let kind: ProviderKind
    private var responses: [Result<String, ProviderError>]
    private(set) var callCount = 0
    /// Every request as the provider actually received it. A stub that only returns text
    /// cannot catch the dispatcher mangling what it sends — and one that did exactly that
    /// shipped in M2, only surfacing against a real Ollama.
    private(set) var received: [CompletionRequest] = []

    init(kind: ProviderKind = .gemini, responses: [Result<String, ProviderError>]) {
        self.kind = kind
        self.responses = responses
    }

    func availableModels() async throws -> [String] { ["stub"] }
    func health() async -> ProviderHealth { ProviderHealth(isReachable: true) }

    func complete(_ request: CompletionRequest) async throws -> CompletionResponse {
        callCount += 1
        received.append(request)
        let next = responses.isEmpty ? .success("ok") : responses.removeFirst()
        switch next {
        case .success(let text):
            return CompletionResponse(text: text,
                                      usage: TokenUsage(input: 100, output: 50),
                                      modelID: request.model)
        case .failure(let error):
            throw error
        }
    }
}

private struct StubFactory: ProviderFactory {
    let byModelID: [String: StubProvider]
    func provider(for model: ModelDescriptor) throws -> any ModelProvider {
        guard let provider = byModelID[model.modelID] else {
            throw ProviderError.unreachable("no stub for \(model.modelID)")
        }
        return provider
    }
}

@Suite("Provider dispatcher")
struct ProviderDispatcherTests {

    private struct Harness {
        let fixture: Fixtures.TestDatabase
        let dispatcher: ProviderDispatcher
        let quota: QuotaLedger
        let catalogue: ModelCatalogue
        let cloud: StubProvider
        let local: StubProvider
        func cleanUp() { fixture.cleanUp() }
    }

    private func harness(cloud: [Result<String, ProviderError>] = [.success("cloud")],
                         local: [Result<String, ProviderError>] = [.success("local")])
        async throws -> Harness {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
        let catalogue = ModelCatalogue(database: fixture.database, clock: clock)

        try await catalogue.addProvider(.init(
            kind: .ollama, displayName: "Ollama",
            models: [.init(modelID: "local-model", tier: .local, supportsJSONSchema: true)]))
        try await catalogue.addProvider(.init(
            kind: .gemini, displayName: "Gemini", keychainRef: "gemini", trainsOnData: true,
            models: [.init(modelID: "cloud-model", tier: .freeCloud, contextTokens: 128_000,
                           supportsJSONSchema: true,
                           requestsPerMinute: 10, requestsPerDay: 250)]))

        let quota = QuotaLedger(database: fixture.database, clock: clock)
        let health = HealthCache(clock: clock)
        let cache = ResponseCache(database: fixture.database, clock: clock)
        let router = ModelRouter(catalogue: catalogue, quota: quota, health: health)

        let cloudStub = StubProvider(responses: cloud)
        let localStub = StubProvider(kind: .ollama, responses: local)

        return Harness(
            fixture: fixture,
            dispatcher: ProviderDispatcher(
                router: router, quota: quota, health: health, cache: cache,
                factory: StubFactory(byModelID: ["cloud-model": cloudStub,
                                                 "local-model": localStub]),
                database: fixture.database, clock: clock),
            quota: quota, catalogue: catalogue, cloud: cloudStub, local: localStub)
    }

    private func request() -> CompletionRequest {
        CompletionRequest(model: "ignored", system: "sys",
                          messages: [.init(role: .user, content: "hello")])
    }

    @Test("The outbound request carries the model the router picked")
    func stampsChosenModel() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        // Call sites cannot know which model they will get, so they leave this empty. If the
        // dispatcher doesn't fill it in, a real provider answers "model is required" — which
        // is precisely what happened until the M3 live flow test caught it.
        _ = try await h.dispatcher.dispatch(
            capability: .generateItems,
            request: CompletionRequest(model: "", messages: [.init(role: .user, content: "hi")],
                                       allowsReasoning: true),
            context: RoutingContext())

        let sent = try #require(await h.cloud.received.first)
        #expect(sent.model == "cloud-model")
        // Everything else has to survive the rebuild too.
        #expect(sent.allowsReasoning)
        #expect(sent.messages.first?.content == "hi")
    }

    @Test("A successful dispatch records quota and logs the call")
    func happyPath() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        let result = try await h.dispatcher.dispatch(
            capability: .generateItems, request: request(), context: RoutingContext())

        #expect(result.text == "cloud")
        #expect(result.modelID == "cloud-model")
        #expect(!result.wasCached)
        #expect(result.trainsOnData)

        // Decoded inside the read: GRDB's Row is tied to its statement and must not escape.
        let logged = try await h.fixture.database.read { db -> [String: String] in
            let row = try #require(
                try Row.fetchOne(db, sql: "SELECT * FROM ai_call ORDER BY id DESC LIMIT 1"))
            return ["outcome": row["outcome"],
                    "tokensIn": String(row["tokens_in"] as Int),
                    "egress": row["egress_classes"],
                    "trains": String(row["trains_on_data"] as Int)]
        }

        #expect(logged["outcome"] == "ok")
        #expect(logged["tokensIn"] == "100")
        // The egress claim in Settings is only verifiable because this row exists.
        #expect(logged["egress"]?.contains("study_content") == true)
        #expect(logged["trains"] == "1")
    }

    @Test("A local answer records no egress at all")
    func localCallsRecordNoEgress() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        _ = try await h.dispatcher.dispatch(
            capability: .classifyMistake, request: request(), context: RoutingContext())

        let logged = try await h.fixture.database.read { db -> [String: String] in
            let row = try #require(
                try Row.fetchOne(db, sql: "SELECT * FROM ai_call ORDER BY id DESC LIMIT 1"))
            return ["egress": row["egress_classes"], "trains": String(row["trains_on_data"] as Int)]
        }
        // Nothing crossed a boundary, so the log says so plainly rather than listing
        // classes that never moved.
        #expect(logged["egress"] == "[]")
        #expect(logged["trains"] == "0")
    }

    @Test("The gate fires even for a model handed straight to dispatch")
    func gateHoldsWithoutTheRouter() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        // Private data must not reach the cloud model even though it is the preferred tier
        // for this capability. This is the guarantee the choke point exists to make.
        let result = try await h.dispatcher.dispatch(
            capability: .generateItems, request: request(),
            context: RoutingContext(dataClasses: [.libraryPrivate]))

        #expect(result.modelID == "local-model")
        #expect(result.isDegraded)
    }

    @Test("A recoverable failure falls over to the next model")
    func fallsOverOnFailure() async throws {
        let h = try await harness(cloud: [.failure(.serverError(status: 503))])
        defer { h.cleanUp() }

        let result = try await h.dispatcher.dispatch(
            capability: .generateItems, request: request(), context: RoutingContext())

        #expect(result.text == "local")
        #expect(result.isDegraded)
        #expect(await h.cloud.callCount == 1)   // tried once, not retried
    }

    @Test("A bad request is not retried anywhere")
    func badRequestStopsImmediately() async throws {
        let h = try await harness(cloud: [.failure(.badRequest("malformed"))])
        defer { h.cleanUp() }

        // Our bug or the user's config. Retrying burns quota without changing the outcome.
        await #expect(throws: ProviderError.badRequest("malformed")) {
            _ = try await h.dispatcher.dispatch(capability: .generateItems,
                                                request: request(),
                                                context: RoutingContext())
        }
        #expect(await h.local.callCount == 0)
    }

    @Test("A 429 parks the window and moves on")
    func rateLimitParksAndFallsOver() async throws {
        let h = try await harness(cloud: [.failure(.rateLimited(retryAfter: 30))])
        defer { h.cleanUp() }

        let result = try await h.dispatcher.dispatch(
            capability: .generateItems, request: request(), context: RoutingContext())
        #expect(result.modelID == "local-model")

        let cloud = try #require(await h.catalogue.model(id: "cloud-model"))
        #expect(await h.quota.headroom(for: cloud).blockedUntil != nil)
    }

    @Test("A cached capability answers the second call without touching the provider")
    func cacheAvoidsQuota() async throws {
        let h = try await harness(cloud: [.success("first"), .success("second")])
        defer { h.cleanUp() }

        // summarize_document is cached permanently by content hash, so a repeat costs
        // nothing — the cheapest free-tier request is the one not made.
        let first = try await h.dispatcher.dispatch(
            capability: .summarizeDocument, request: request(), context: RoutingContext())
        let second = try await h.dispatcher.dispatch(
            capability: .summarizeDocument, request: request(), context: RoutingContext())

        #expect(first.text == second.text)
        #expect(!first.wasCached)
        #expect(second.wasCached)
        #expect(await h.local.callCount == 1)
    }

    @Test("Item generation is deliberately not cached")
    func generationIsNotCached() async throws {
        let h = try await harness(cloud: [.success("one"), .success("two")])
        defer { h.cleanUp() }

        // Five identical practice questions is worse than none, so variety wins over quota
        // here.
        let first = try await h.dispatcher.dispatch(
            capability: .generateItems, request: request(), context: RoutingContext())
        let second = try await h.dispatcher.dispatch(
            capability: .generateItems, request: request(), context: RoutingContext())

        #expect(first.text == "one")
        #expect(second.text == "two")
        #expect(!second.wasCached)
    }

    @Test("The prompt hash is stable across processes")
    func hashIsStable() {
        // hashValue is per-process seeded; a cache keyed on it would miss every launch.
        let a = ProviderDispatcher.hash(request: request(), model: "m")
        let b = ProviderDispatcher.hash(request: request(), model: "m")
        #expect(a == b)
        #expect(a.count == 64)
        #expect(a != ProviderDispatcher.hash(request: request(), model: "other"))
    }
}

@Suite("AI job queue")
struct AIJobQueueTests {

    private func make() throws -> (Fixtures.TestDatabase, AIJobQueue, TestClock) {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
        return (fixture, AIJobQueue(database: fixture.database, clock: clock), clock)
    }

    @Test("A job runs and records its result")
    func runsToCompletion() async throws {
        let (fixture, queue, _) = try make(); defer { fixture.cleanUp() }

        await queue.register(.classifyMistake) { _ in #"{"category":"careless"}"# }
        let id = try await queue.enqueue(capability: .classifyMistake, payload: #"{"a":1}"#)

        let outcome = await queue.drain()
        #expect(outcome.succeeded == 1)
        #expect(await queue.job(id: id)?.state == .succeeded)
        #expect(await queue.job(id: id)?.result == #"{"category":"careless"}"#)
    }

    @Test("Jobs run in priority order")
    func priorityOrder() async throws {
        let (fixture, queue, _) = try make(); defer { fixture.cleanUp() }

        actor Order { var seen: [String] = []; func add(_ s: String) { seen.append(s) } }
        let order = Order()
        await queue.register(.classifyMistake) { job in
            await order.add(job.payload); return "{}"
        }

        try await queue.enqueue(capability: .classifyMistake, payload: #"{"tag":"provisioning"}"#,
                                priority: AIJobQueue.Priority.provisioning)
        try await queue.enqueue(capability: .classifyMistake, payload: #"{"tag":"urgent"}"#,
                                priority: AIJobQueue.Priority.userWaiting)

        await queue.drain()
        #expect(await order.seen == [#"{"tag":"urgent"}"#, #"{"tag":"provisioning"}"#])
    }

    @Test("An idempotency key prevents duplicates")
    func idempotency() async throws {
        let (fixture, queue, _) = try make(); defer { fixture.cleanUp() }

        // What makes retrying after a partial success safe (FR-ITM-10).
        let first = try await queue.enqueue(capability: .generateItems, payload: "{}",
                                            idempotencyKey: "concept-7-medium")
        let second = try await queue.enqueue(capability: .generateItems, payload: "{}",
                                             idempotencyKey: "concept-7-medium")
        #expect(first == second)
        #expect(await queue.snapshot().queued == 1)
    }

    @Test("Interrupted jobs are requeued at launch, not lost")
    func crashRecovery() async throws {
        let (fixture, queue, clock) = try make(); defer { fixture.cleanUp() }

        // A job stuck in `running` is what a crash looks like from the next launch's point
        // of view. Handlers are idempotent, so replaying is safe and losing it is not.
        try await fixture.database.write { db in
            try db.execute(sql: """
                INSERT INTO ai_job (uuid, capability, payload_json, state, created_at, updated_at)
                VALUES ('u', 'classify_mistake', '{}', 'running', 0, 0)
                """)
        }

        let afterRelaunch = AIJobQueue(database: fixture.database, clock: clock)
        #expect(await afterRelaunch.start() == 1)
        #expect(await afterRelaunch.snapshot().queued == 1)
        #expect(await afterRelaunch.snapshot().running == 0)
    }

    @Test("Failures back off and eventually die visibly")
    func retriesThenDies() async throws {
        let (fixture, queue, clock) = try make(); defer { fixture.cleanUp() }

        struct Boom: Error {}
        await queue.register(.classifyMistake) { _ in throw Boom() }
        let id = try await queue.enqueue(capability: .classifyMistake, payload: "{}",
                                         maxAttempts: 2)

        await queue.drain()
        #expect(await queue.job(id: id)?.attempts == 1)

        // Backoff is real: the job isn't runnable again until its delay has passed.
        clock.advance(by: 60)
        await queue.drain()

        let dead = await queue.job(id: id)
        #expect(dead?.state == .dead)
        // Dead jobs are listed in Diagnostics with a retry button — silent permanent
        // failure is what this design most wants to avoid.
        #expect(await queue.deadJobs().count == 1)
        #expect(dead?.errorMessage != nil)
    }

    @Test("A plain-text result is stored rather than stranding the job")
    func nonJSONResultIsWrapped() async throws {
        let (fixture, queue, _) = try make(); defer { fixture.cleanUp() }

        // The column stores JSON and handlers return text. Before this was handled, the
        // write failed silently and the job sat in `running` forever — invisible until the
        // next launch requeued it and redid the work.
        await queue.register(.classifyMistake) { _ in "a bare sentence, not JSON" }
        let id = try await queue.enqueue(capability: .classifyMistake, payload: "{}")
        await queue.drain()

        #expect(await queue.job(id: id)?.state == .succeeded)
        #expect(await queue.job(id: id)?.result == #""a bare sentence, not JSON""#)
    }

    @Test("A non-JSON payload is rejected with a readable error")
    func payloadMustBeJSON() async throws {
        let (fixture, queue, _) = try make(); defer { fixture.cleanUp() }
        await #expect(throws: AIJobQueue.Failure.payloadNotJSON("not json")) {
            _ = try await queue.enqueue(capability: .classifyMistake, payload: "not json")
        }
    }

    @Test("A dead job can be retried by hand")
    func manualRetry() async throws {
        let (fixture, queue, _) = try make(); defer { fixture.cleanUp() }

        struct Boom: Error {}
        await queue.register(.classifyMistake) { _ in throw Boom() }
        let id = try await queue.enqueue(capability: .classifyMistake, payload: "{}",
                                         maxAttempts: 1)
        await queue.drain()
        #expect(await queue.job(id: id)?.state == .dead)

        await queue.register(.classifyMistake) { _ in "{}" }
        await queue.retry(id)
        await queue.drain()
        #expect(await queue.job(id: id)?.state == .succeeded)
    }

    @Test("Offline holds network jobs and still runs local ones")
    func offlineDefersNetworkWork() async throws {
        let (fixture, queue, _) = try make(); defer { fixture.cleanUp() }

        await queue.register(.generateItems) { _ in "{}" }
        await queue.register(.classifyMistake) { _ in "{}" }

        let network = try await queue.enqueue(capability: .generateItems, payload: "{}",
                                              requiresNetwork: true)
        let localOnly = try await queue.enqueue(capability: .classifyMistake, payload: "{}",
                                                requiresNetwork: false)

        await queue.drain(isOnline: false)
        #expect(await queue.job(id: localOnly)?.state == .succeeded)
        // Offline is a normal state, not an error. The work simply waits.
        #expect(await queue.job(id: network)?.state == .queued)

        await queue.drain(isOnline: true)
        #expect(await queue.job(id: network)?.state == .succeeded)
    }

    @Test("A routing refusal defers rather than burning attempts")
    func routingFailuresDefer() async throws {
        let (fixture, queue, _) = try make(); defer { fixture.cleanUp() }

        await queue.register(.generateItems) { _ in
            throw RoutingFailure.quotaExhausted(resetAt: nil)
        }
        let id = try await queue.enqueue(capability: .generateItems, payload: "{}")
        await queue.drain()

        // Quota is "later", not "again" — spending retry attempts on it would kill a job
        // that was never broken.
        let job = await queue.job(id: id)
        #expect(job?.state == .deferred)
        #expect(job?.attempts == 0)
    }

    @Test("A cancelled job does not run")
    func cancellation() async throws {
        let (fixture, queue, _) = try make(); defer { fixture.cleanUp() }

        await queue.register(.classifyMistake) { _ in "should not run" }
        let id = try await queue.enqueue(capability: .classifyMistake, payload: "{}")
        await queue.cancel(id)
        await queue.drain()

        #expect(await queue.job(id: id)?.state == .cancelled)
    }

    @Test("A job with no handler dies visibly instead of spinning")
    func missingHandler() async throws {
        let (fixture, queue, _) = try make(); defer { fixture.cleanUp() }

        let id = try await queue.enqueue(capability: .tutorTurn, payload: "{}")
        await queue.drain()
        #expect(await queue.job(id: id)?.state == .dead)
    }
}
