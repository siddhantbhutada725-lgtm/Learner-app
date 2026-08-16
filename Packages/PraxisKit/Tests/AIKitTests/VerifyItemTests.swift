import Testing
import Foundation
import LearningCore
import Persistence
import TestSupport
@testable import AIKit

/// `verify_item` — the AI half of the verification ladder (`docs/08 § 7`).
///
/// The rule under test throughout: **disagreement is rejection, not a tie-break.** Two models
/// gave different answers to a question that is supposed to have one, so at least one is
/// wrong and nothing here can tell which. Discarding is cheap; teaching something false is
/// not.
@Suite("VerifyItem")
struct ItemAnswerVerifierTests {

    /// Key is option 1 ("about 10"), so a verifier choosing 1 agrees.
    private func loaded(keyIndex: Int = 1, kind: ItemKind = .mcq) -> ItemRepository.Loaded {
        let bodies = ["about 500", "about 10", "about 1000", "about 100"]
        return ItemRepository.Loaded(
            item: Item(id: 1, uuid: UUID(), skillID: 1, kind: kind, difficulty: .medium,
                       eloRating: 1200,
                       prompt: "Worst-case comparisons for binary search on 1000 items?",
                       verification: .unverified),
            options: bodies.enumerated().map {
                ItemOption(sortOrder: $0.offset, body: $0.element,
                           isCorrect: $0.offset == keyIndex)
            },
            tests: [], conceptIDs: [7])
    }

    @Test("Agreeing with the key at confidence promotes to cross_model")
    func agreementPromotes() async throws {
        let h = try await SharedHarness.make(
            local: [], cloud: [.success(#"{"answer":1,"confidence":0.95,"flaw":null}"#)], withCloud: true)
        defer { h.cleanUp() }

        let verdict = try await ItemAnswerVerifier(dispatcher: h.dispatcher,
                                                   prompts: h.prompts)
            .verify(loaded(), context: RoutingContext())

        #expect(verdict.status == .crossModel)
        #expect(verdict.agreed)
        #expect(verdict.status.contributesToMastery)
    }

    @Test("Choosing a different option rejects the item")
    func disagreementRejects() async throws {
        let h = try await SharedHarness.make(
            local: [], cloud: [.success(#"{"answer":2,"confidence":0.9,"flaw":null}"#)], withCloud: true)
        defer { h.cleanUp() }

        let verdict = try await ItemAnswerVerifier(dispatcher: h.dispatcher,
                                                   prompts: h.prompts)
            .verify(loaded(), context: RoutingContext())

        #expect(verdict.status == .rejected)
        #expect(!verdict.agreed)
        #expect(verdict.notes.contains("chose option 2"))
    }

    /// The case that matters most: the verifier picks the same option *and* says the question
    /// is broken. Agreement must not paper over that — an ambiguous item will mark a learner
    /// wrong for being right.
    @Test("A named flaw rejects even when the answer agrees")
    func flawOutranksAgreement() async throws {
        let h = try await SharedHarness.make(
            local: [], cloud: [.success("""
            {"answer":1,"confidence":0.95,"flaw":"options 1 and 3 are both defensible"}
            """)], withCloud: true)
        defer { h.cleanUp() }

        let verdict = try await ItemAnswerVerifier(dispatcher: h.dispatcher,
                                                   prompts: h.prompts)
            .verify(loaded(), context: RoutingContext())

        #expect(verdict.status == .rejected)
        #expect(verdict.agreed, "the verifier did agree — the flaw is why it was rejected")
        #expect(verdict.notes.contains("both defensible"))
    }

    /// A model that picked the right option while unsure has not independently confirmed
    /// anything — but nothing was shown to be wrong either, so the item is left alone.
    @Test("Unconfident agreement leaves the item unverified rather than promoting or rejecting")
    func lowConfidenceIsNeither() async throws {
        let h = try await SharedHarness.make(
            local: [], cloud: [.success(#"{"answer":1,"confidence":0.3,"flaw":null}"#)], withCloud: true)
        defer { h.cleanUp() }

        let verdict = try await ItemAnswerVerifier(dispatcher: h.dispatcher,
                                                   prompts: h.prompts)
            .verify(loaded(), context: RoutingContext())

        #expect(verdict.status == .unverified)
        #expect(!verdict.status.contributesToMastery)
        #expect(verdict.agreed)
    }

    @Test("A missing confidence is treated as certain")
    func absentConfidence() async throws {
        let h = try await SharedHarness.make(
            local: [], cloud: [.success(#"{"answer":1,"flaw":null}"#)], withCloud: true)
        defer { h.cleanUp() }

        let verdict = try await ItemAnswerVerifier(dispatcher: h.dispatcher,
                                                   prompts: h.prompts)
            .verify(loaded(), context: RoutingContext())
        #expect(verdict.status == .crossModel)
    }

    /// A key-less item cannot grade anyone correctly, so it never reaches the model at all.
    @Test("An item with no correct option is rejected without a model call")
    func noKeyRejectsImmediately() async throws {
        let h = try await SharedHarness.make(local: [])
        defer { h.cleanUp() }

        let verdict = try await ItemAnswerVerifier(dispatcher: h.dispatcher,
                                                   prompts: h.prompts)
            .verify(loaded(keyIndex: -1), context: RoutingContext())

        #expect(verdict.status == .rejected)
        #expect(verdict.notes.contains("no correct option"))
        #expect(verdict.modelID.isEmpty, "a model was called for an item with no key")
    }

    @Test("An out-of-range answer fails rather than being clamped to something plausible")
    func outOfRangeAnswerFails() async throws {
        let h = try await SharedHarness.make(
            local: [], cloud: [.success(#"{"answer":9,"confidence":1.0,"flaw":null}"#),
                    .success(#"{"answer":9,"confidence":1.0,"flaw":null}"#)], withCloud: true)
        defer { h.cleanUp() }

        // Asserted on the *specific* failure. Written as `(any Error).self` first, and it
        // passed against a routing error instead — the harness had no cloud model, so no
        // model was ever called and the out-of-range branch was never reached.
        await #expect(throws: OutputValidator.Failure.self) {
            _ = try await ItemAnswerVerifier(dispatcher: h.dispatcher, prompts: h.prompts)
                .verify(loaded(), context: RoutingContext())
        }
    }

    /// The gate that makes this whole capability honest on a local-only setup: it **defers**
    /// rather than degrading to the generator's own tier. Two models from the same family
    /// agreeing is not verification, so no verdict is better than a fake one.
    @Test("With only a local model, verification refuses rather than degrading")
    func localOnlyDefers() async throws {
        let h = try await SharedHarness.make(
            local: [.success(#"{"answer":1,"confidence":1.0,"flaw":null}"#)])
        defer { h.cleanUp() }

        await #expect(throws: RoutingFailure.noModelConfigured(capability: .verifyItem)) {
            _ = try await ItemAnswerVerifier(dispatcher: h.dispatcher, prompts: h.prompts)
                .verify(loaded(), context: RoutingContext())
        }
    }

    /// The `executed` tier handles coding items; this path is for questions with options.
    @Test("A coding item is refused rather than verified by opinion")
    func codingItemsUnsupported() async throws {
        let h = try await SharedHarness.make(local: [])
        defer { h.cleanUp() }

        await #expect(throws: ItemAnswerVerifier.Failure.unsupportedKind(.coding)) {
            _ = try await ItemAnswerVerifier(dispatcher: h.dispatcher, prompts: h.prompts)
                .verify(loaded(kind: .coding), context: RoutingContext())
        }
    }

    /// The prompt must not leak the key. If it did, the verifier would be confirming the
    /// generator rather than checking it, and every item would pass.
    @Test("The rendered prompt never reveals which option is correct")
    func promptIsBlind() async throws {
        let h = try await SharedHarness.make(local: [])
        defer { h.cleanUp() }

        let rendered = try await h.prompts.render("verify_item", values: [
            "question": "Q?",
            "options": "  0. a\n  1. b\n  2. c\n  3. d",
        ])
        let text = rendered.text.lowercased()
        #expect(!text.contains("correct answer is"))
        #expect(!text.contains("is_correct"))
        #expect(!text.contains("the key"))
        // And it says so explicitly, because a model told only "answer this" may still try
        // to reverse-engineer the intended pick.
        #expect(rendered.text.contains("not being shown"))
    }
}
