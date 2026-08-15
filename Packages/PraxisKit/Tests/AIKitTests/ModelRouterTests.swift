import Testing
import Foundation
import LearningCore
import Persistence
import TestSupport
@testable import AIKit

@Suite("Model router")
struct ModelRouterTests {

    private struct Harness {
        let fixture: Fixtures.TestDatabase
        let catalogue: ModelCatalogue
        let quota: QuotaLedger
        let health: HealthCache
        let router: ModelRouter
        let clock: TestClock
        func cleanUp() { fixture.cleanUp() }
    }

    /// Local Ollama plus one free-tier cloud provider — the recommended two-provider setup.
    private func harness(includeLocal: Bool = true, includeCloud: Bool = true,
                         includePaid: Bool = false) async throws -> Harness {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
        let catalogue = ModelCatalogue(database: fixture.database, clock: clock)

        if includeLocal {
            try await catalogue.addProvider(.init(
                kind: .ollama, displayName: "Ollama", baseURL: "http://localhost:11434",
                models: [.init(modelID: "qwen3:8b", tier: .local, supportsJSONSchema: true)]
            ))
        }
        if includeCloud {
            try await catalogue.addProvider(.init(
                kind: .gemini, displayName: "Gemini", keychainRef: "gemini",
                trainsOnData: true,
                models: [.init(modelID: "gemini-flash", tier: .freeCloud,
                               contextTokens: 1_000_000, supportsJSONSchema: true,
                               requestsPerMinute: 10, requestsPerDay: 250)]
            ))
        }
        if includePaid {
            let id = try await catalogue.addProvider(.init(
                kind: .anthropic, displayName: "Paid",
                models: [.init(modelID: "expensive", tier: .freeCloud)]
            ))
            try await fixture.database.write { db in
                try db.execute(sql: """
                    UPDATE model SET input_cost_per_mtok = 3.0, output_cost_per_mtok = 15.0
                    WHERE provider_id = ?
                    """, arguments: [id])
            }
            await catalogue.invalidate()
        }

        let quota = QuotaLedger(database: fixture.database, clock: clock)
        let health = HealthCache(clock: clock)
        return Harness(fixture: fixture, catalogue: catalogue, quota: quota, health: health,
                       router: ModelRouter(catalogue: catalogue, quota: quota, health: health),
                       clock: clock)
    }

    @Test("A quota-consuming capability prefers the free cloud model")
    func prefersPreferredTier() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let route = try await h.router.route(capability: .generateItems,
                                             context: RoutingContext())
        #expect(route.model.modelID == "gemini-flash")
        #expect(!route.isDegraded)
    }

    @Test("A local-tier capability never reaches for the cloud")
    func localCapabilityStaysLocal() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        // classify_mistake prefers local. Sending it to a free cloud model would spend
        // quota that item generation needs more.
        let route = try await h.router.route(capability: .classifyMistake,
                                             context: RoutingContext())
        #expect(route.model.modelID == "qwen3:8b")
        #expect(!route.isDegraded)
    }

    @Test("Offline drops a cloud capability to local, flagged as degraded")
    func offlineDegradesToLocal() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        var offline = RoutingContext(); offline.isOnline = false

        let route = try await h.router.route(capability: .generateItems, context: offline)
        #expect(route.model.modelID == "qwen3:8b")
        // The badge matters: the user should know these items came from a weaker model.
        #expect(route.isDegraded)
    }

    @Test("Exhausted quota falls to local rather than failing")
    func quotaExhaustionDegrades() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let flash = try #require(await h.catalogue.model(id: "gemini-flash"))
        for _ in 0..<10 { await h.quota.record(model: flash, tokens: 100) }

        let route = try await h.router.route(capability: .generateItems,
                                             context: RoutingContext())
        #expect(route.model.modelID == "qwen3:8b")
        #expect(route.isDegraded)
    }

    @Test("A capability with a cloud floor reports exhaustion instead of self-confirming")
    func floorTierIsRespected() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let flash = try #require(await h.catalogue.model(id: "gemini-flash"))
        for _ in 0..<10 { await h.quota.record(model: flash, tokens: 100) }

        // verify_item's floor is freeCloud on purpose: two models from the same family
        // agreeing is not verification, so leaving the item unverified is the honest
        // outcome (ADR-016).
        await #expect(throws: (any Error).self) {
            _ = try await h.router.route(capability: .verifyItem, context: RoutingContext())
        }
    }

    @Test("A paid model is never routed to, even as a last resort")
    func paidModelNeverRouted() async throws {
        let h = try await harness(includeLocal: false, includeCloud: false,
                                  includePaid: true)
        defer { h.cleanUp() }

        // The only configured model costs money. Failing is correct; spending is not.
        await #expect(throws: (any Error).self) {
            _ = try await h.router.route(capability: .generateItems, context: RoutingContext())
        }
    }

    @Test("Private data routes locally even for a cloud-preferring capability")
    func privateDataForcesLocal() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let route = try await h.router.route(
            capability: .tutorTurn,
            context: RoutingContext(dataClasses: [.studyContent, .libraryPrivate])
        )
        #expect(route.model.isLocal)
    }

    @Test("Private data with no local model fails rather than leaking")
    func privateDataWithoutLocalFails() async throws {
        let h = try await harness(includeLocal: false); defer { h.cleanUp() }

        await #expect(throws: RoutingFailure.privateDataNoLocalModel) {
            _ = try await h.router.route(
                capability: .tutorTurn,
                context: RoutingContext(dataClasses: [.libraryPrivate])
            )
        }
    }

    @Test("Local-only mode keeps everything on device")
    func localOnlyMode() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let route = try await h.router.route(
            capability: .generateItems,
            context: RoutingContext(localOnlyMode: true)
        )
        #expect(route.model.isLocal)
        #expect(route.isDegraded)
    }

    @Test("An unhealthy model is routed around")
    func unhealthyModelSkipped() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        for _ in 0..<6 {
            await h.health.recordFailure(modelID: "gemini-flash", error: .serverError(status: 500))
        }
        let route = try await h.router.route(capability: .generateItems,
                                             context: RoutingContext())
        #expect(route.model.modelID == "qwen3:8b")
    }

    @Test("A retired model id is parked for an hour, not retried forever")
    func deadModelParked() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        // Free tiers retire model ids with no notice; hammering a dead name wastes every
        // request behind it.
        await h.health.recordFailure(modelID: "gemini-flash", error: .modelNotFound("gone"))
        #expect(await h.health.isHealthy("gemini-flash") == false)

        h.clock.advance(by: 3601)
        #expect(await h.health.isHealthy("gemini-flash") == true)
    }

    @Test("Fallback tries the next model after a recoverable failure")
    func fallbackAfterFailure() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let first = try await h.router.route(capability: .generateItems,
                                             context: RoutingContext())
        #expect(first.model.modelID == "gemini-flash")

        let next = await h.router.fallback(after: first, error: .serverError(status: 503),
                                           context: RoutingContext())
        #expect(next?.model.modelID == "qwen3:8b")
    }

    @Test("A 429 during fallback marks the window spent")
    func fallbackRecordsRateLimit() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let route = try await h.router.route(capability: .generateItems,
                                             context: RoutingContext())

        _ = await h.router.fallback(after: route, error: .rateLimited(retryAfter: 45),
                                    context: RoutingContext())

        let flash = try #require(await h.catalogue.model(id: "gemini-flash"))
        #expect(await h.quota.headroom(for: flash).blockedUntil != nil)
    }

    @Test("Cancellation does not fall over to another model")
    func cancellationDoesNotFallOver() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let route = try await h.router.route(capability: .generateItems,
                                             context: RoutingContext())
        // The user stopped it. Quietly spending a second model's quota to answer a question
        // they withdrew would be the wrong kind of helpful.
        #expect(await h.router.fallback(after: route, error: .cancelled,
                                        context: RoutingContext()) == nil)
    }

    @Test("With nothing configured the failure names the capability")
    func noModelConfigured() async throws {
        let h = try await harness(includeLocal: false, includeCloud: false)
        defer { h.cleanUp() }

        await #expect(throws: RoutingFailure.noModelConfigured(capability: .generateItems)) {
            _ = try await h.router.route(capability: .generateItems, context: RoutingContext())
        }
    }

    @Test("An unknown capability is rejected rather than guessed at")
    func unknownCapability() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let made_up = CapabilityID(rawValue: "summon_demon")
        await #expect(throws: RoutingFailure.unknownCapability(made_up)) {
            _ = try await h.router.route(capability: made_up, context: RoutingContext())
        }
    }

    @Test("A prompt too large to fit says so, rather than blaming quota")
    func contextWindowRespected() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        // classify_mistake is capped at the local tier, and qwen3:8b holds 32k. A 40k
        // prompt fits nowhere it is allowed to go. Reporting "quota exhausted" here would
        // send the user to wait for a window that was never the problem.
        await #expect(throws: RoutingFailure.contextTooLarge(tokens: 40_000,
                                                             largestContext: 32_768)) {
            _ = try await h.router.route(
                capability: .classifyMistake,
                context: RoutingContext(estimatedInputTokens: 40_000)
            )
        }
    }

    @Test("A prompt that fits the cloud model still routes there")
    func largePromptUsesLargerContext() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        // tutor_turn may use the cloud tier, and gemini-flash holds far more.
        let route = try await h.router.route(
            capability: .tutorTurn,
            context: RoutingContext(estimatedInputTokens: 40_000)
        )
        #expect(route.model.modelID == "gemini-flash")
    }

    /// The failure a single-local-model setup actually hits.
    ///
    /// Before this, a retry after one timeout emptied the candidate list and the router
    /// reported `quotaExhausted` — for a local model with no quota. The seeding run for the
    /// first dogfooding session hit it twice and the message sent the reader looking for a
    /// free-tier window that does not exist.
    @Test("A model already tried and failed is reported as such, not as quota")
    func retryAfterFailureIsNotQuota() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        // Everything that could serve this capability has already failed in this dispatch.
        let all = await h.catalogue.models()
        let tried = Set(all.map(\.modelID))

        await #expect(throws: RoutingFailure.self) {
            _ = try await h.router.route(
                capability: .classifyMistake,
                context: RoutingContext(priorFailures: tried))
        }
        do {
            _ = try await h.router.route(
                capability: .classifyMistake,
                context: RoutingContext(priorFailures: tried))
            Issue.record("expected a failure")
        } catch let failure as RoutingFailure {
            guard case .allCandidatesFailed = failure else {
                Issue.record("got \(failure), which blames the wrong thing")
                return
            }
        }
    }

    @Test("Every routing failure has a message worth showing")
    func failuresExplainThemselves() {
        let failures: [RoutingFailure] = [
            .paidModelBlocked(model: "x"), .privateDataNoLocalModel,
            .quotaExhausted(resetAt: Timestamp(millis: 1_767_225_600_000)),
            .offline, .noModelConfigured(capability: .generateItems),
            .unknownCapability(.tutorTurn),
            .contextTooLarge(tokens: 40_000, largestContext: 32_768),
            .allCandidatesFailed(models: ["qwen3:8b"]),
            .allCandidatesFailed(models: ["a", "b"]),
        ]
        for failure in failures {
            #expect(!failure.userMessage.isEmpty)
            #expect(!failure.userMessage.lowercased().contains("error"),
                    "\(failure) reads like a stack trace")
        }
    }
}
