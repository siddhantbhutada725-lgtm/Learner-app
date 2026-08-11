import Testing
import Foundation
import LearningCore
import Persistence
import TestSupport
@testable import AIKit

@Suite("Quota ledger")
struct QuotaLedgerTests {

    private func make() throws -> (Fixtures.TestDatabase, QuotaLedger, TestClock) {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
        return (fixture, QuotaLedger(database: fixture.database, clock: clock), clock)
    }

    /// Quota rows reference real model rows, so the fixture creates them. Without this the
    /// inserts fail the foreign key and the ledger silently believes it has full headroom —
    /// the exact failure the logging in `record` now shouts about.
    @discardableResult
    private func install(_ fixture: Fixtures.TestDatabase, _ model: ModelDescriptor)
        async throws -> ModelDescriptor {
        try await fixture.database.write { db in
            try db.execute(sql: """
                INSERT OR IGNORE INTO provider (id, uuid, kind, display_name, created_at, updated_at)
                VALUES (?, ?, ?, ?, 0, 0)
                """, arguments: [model.providerID, "p\(model.providerID)",
                                 model.providerKind.rawValue, model.modelID])
            try db.execute(sql: """
                INSERT INTO model (id, provider_id, model_id, tier, requests_per_minute,
                                   requests_per_day, tokens_per_day, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, 0)
                """, arguments: [model.id, model.providerID, model.modelID, model.tier.rawValue,
                                 model.requestsPerMinute, model.requestsPerDay,
                                 model.tokensPerDay])
        }
        return model
    }

    private func limited(id: Int64 = 1, name: String = "gemini-flash",
                         rpm: Int? = 10, rpd: Int? = 100, tpd: Int? = nil) -> ModelDescriptor {
        ModelDescriptor(id: id, providerID: id, providerKind: .gemini, modelID: name,
                        tier: .freeCloud, trainsOnData: true,
                        requestsPerMinute: rpm, requestsPerDay: rpd, tokensPerDay: tpd)
    }

    private let unlimited = ModelDescriptor(id: 99, providerID: 99, providerKind: .ollama,
                                            modelID: "qwen3:8b", tier: .local)

    @Test("An unlimited local model always has room")
    func unlimitedNeverBlocks() async throws {
        let (fixture, ledger, _) = try make()
        defer { fixture.cleanUp() }

        try await install(fixture, unlimited)
        for _ in 0..<500 { await ledger.record(model: unlimited, tokens: 5000) }

        await #expect(throws: Never.self) {
            try await ledger.authorize(unlimited, estimatedTokens: 1000)
        }
        #expect(await ledger.headroom(for: unlimited).fraction == 1)
    }

    @Test("Headroom falls as the per-minute window fills")
    func perMinuteWindow() async throws {
        let (fixture, ledger, _) = try make()
        defer { fixture.cleanUp() }
        let model = try await install(fixture, limited(rpm: 10, rpd: 100))

        for _ in 0..<5 { await ledger.record(model: model, tokens: 100) }
        let headroom = await ledger.headroom(for: model)
        #expect(abs(headroom.fraction - 0.5) < 1e-9)
        #expect(headroom.requestsUsedThisMinute == 5)
    }

    @Test("An exhausted window refuses, and reports when it resets")
    func exhaustionRefuses() async throws {
        let (fixture, ledger, _) = try make()
        defer { fixture.cleanUp() }
        let model = try await install(fixture, limited(rpm: 3, rpd: 100))

        for _ in 0..<3 { await ledger.record(model: model, tokens: 100) }

        await #expect(throws: (any Error).self) {
            try await ledger.authorize(model, estimatedTokens: 100)
        }
        let reset = await ledger.nextReset(for: model)
        #expect(reset != nil)
    }

    @Test("The minute window slides — spent quota comes back")
    func windowSlides() async throws {
        let (fixture, ledger, clock) = try make()
        defer { fixture.cleanUp() }
        let model = try await install(fixture, limited(rpm: 3, rpd: 100))

        for _ in 0..<3 { await ledger.record(model: model, tokens: 100) }
        #expect(await ledger.headroom(for: model).fraction == 0)

        // This is why the ledger tracks windows rather than a balance: a dollar budget only
        // goes down, a free tier refills on its own schedule.
        clock.advance(by: 61)

        let recovered = await ledger.headroom(for: model)
        #expect(recovered.requestsUsedThisMinute == 0)
        // The daily window still counts them, correctly — only the minute window slid.
        #expect(recovered.requestsUsedToday == 3)
        #expect(recovered.fraction > 0.9)
        await #expect(throws: Never.self) {
            try await ledger.authorize(model, estimatedTokens: 100)
        }
    }

    @Test("A request that would blow the token ceiling is refused before it starts")
    func tokenCeilingCheckedUpFront() async throws {
        let (fixture, ledger, _) = try make()
        defer { fixture.cleanUp() }
        let model = try await install(fixture, limited(rpm: nil, rpd: nil, tpd: 10_000))

        await ledger.record(model: model, tokens: 9_500)

        // Better refused now than discovered as a 429 halfway through a stream.
        await #expect(throws: (any Error).self) {
            try await ledger.authorize(model, estimatedTokens: 1_000)
        }
        await #expect(throws: Never.self) {
            try await ledger.authorize(model, estimatedTokens: 200)
        }
    }

    @Test("A 429 blocks the window immediately, without retrying against a wall")
    func rateLimitIsARoutingSignal() async throws {
        let (fixture, ledger, clock) = try make()
        defer { fixture.cleanUp() }
        let model = try await install(fixture, limited(rpm: 100, rpd: 1000))

        // Our own count says there is plenty of room; the provider disagrees, and the
        // provider is authoritative.
        await ledger.recordRateLimit(model: model, retryAfter: 30)

        let headroom = await ledger.headroom(for: model)
        #expect(headroom.blockedUntil != nil)
        #expect(headroom.isExhausted)
        await #expect(throws: (any Error).self) {
            try await ledger.authorize(model, estimatedTokens: 100)
        }

        clock.advance(by: 31)
        #expect(await ledger.headroom(for: model).blockedUntil == nil)
    }

    @Test("Candidates are ordered by headroom, spreading load")
    func spreadsLoadAcrossProviders() async throws {
        let (fixture, ledger, _) = try make()
        defer { fixture.cleanUp() }

        let busy = try await install(fixture, limited(id: 1, name: "busy", rpm: 10, rpd: 100))
        let fresh = try await install(fixture, limited(id: 2, name: "fresh", rpm: 10, rpd: 100))

        for _ in 0..<7 { await ledger.record(model: busy, tokens: 100) }

        // They are all free, so "cheapest" is meaningless. Spreading is what delays the
        // moment any single window runs dry.
        let available = await ledger.filterAvailable([busy, fresh], estimatedTokens: 100)
        #expect(available.map(\.modelID) == ["fresh", "busy"])
    }

    @Test("Exhausted models are dropped from the candidate list entirely")
    func exhaustedModelsFiltered() async throws {
        let (fixture, ledger, _) = try make()
        defer { fixture.cleanUp() }

        let spent = try await install(fixture, limited(id: 1, name: "spent", rpm: 2, rpd: 100))
        try await install(fixture, unlimited)
        for _ in 0..<2 { await ledger.record(model: spent, tokens: 100) }

        let available = await ledger.filterAvailable([spent, unlimited], estimatedTokens: 100)
        #expect(available.map(\.modelID) == ["qwen3:8b"])
    }

    @Test("Quota survives a relaunch")
    func persistsAcrossLaunches() async throws {
        let (fixture, ledger, clock) = try make()
        defer { fixture.cleanUp() }
        let model = try await install(fixture, limited(rpm: 5, rpd: 100))

        for _ in 0..<4 { await ledger.record(model: model, tokens: 100) }

        // A fresh ledger on the same database is what the next launch sees. Resetting here
        // would let a relaunch loop spend a provider's daily allowance many times over.
        let afterRelaunch = QuotaLedger(database: fixture.database, clock: clock)
        #expect(await afterRelaunch.headroom(for: model).requestsUsedThisMinute == 4)
    }

    @Test("Spend is zero and stays zero")
    func spendIsAlwaysZero() async throws {
        let (fixture, ledger, _) = try make()
        defer { fixture.cleanUp() }
        // Cost accounting is retained so raising the ceiling later is one setting, but
        // under ADR-021 nothing can ever write a non-zero cost.
        #expect(await ledger.spent(since: Timestamp(millis: 0)) == 0)
    }
}
