import Testing
import Foundation
import LearningCore
import Persistence
import TestSupport
@testable import AIKit

/// `generate_cards` — the capability whose bad output does the most lasting damage.
///
/// A wrong flashcard is re-taught on an expanding interval for months, getting more
/// entrenched the better the scheduler works. So the assertions that matter here are the
/// rejections: what the layer refuses to turn into a card, and that nothing it produces is
/// approved.
@Suite("GenerateCards")
struct CardGeneratorTests {

    private var concept: Concept {
        Concept(id: 7, uuid: UUID(), skillID: 1, name: "Hash tables",
                summary: "Key-value storage with average O(1) lookup")
    }

    private static let goodBatch = """
    {"cards":[
      {"front":"Why is a hash table's worst-case lookup O(n)?",
       "back":"Every key can collide into one bucket, degrading it to a linear scan."},
      {"front":"When does chaining beat open addressing?",
       "back":"At high load factors, where probing degrades faster than list traversal."}
    ]}
    """

    @Test("A well-formed batch becomes storable cards")
    func happyPath() async throws {
        let h = try await SharedHarness.make(local: [.success(Self.goodBatch)])
        defer { h.cleanUp() }

        let result = try await CardGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillName: "DSA", concept: concept, material: "notes on hashing",
                      context: RoutingContext())

        #expect(result.cards.count == 2)
        #expect(result.rejected.isEmpty)
        #expect(result.cards.allSatisfy { $0.conceptID == 7 })
        #expect(result.cards[0].front.hasPrefix("Why is"))
    }

    /// `FR-SRS-06`. The gate that makes the whole capability safe to run at all.
    @Test("Generated cards are never approved")
    func nothingIsApproved() async throws {
        let h = try await SharedHarness.make(local: [.success(Self.goodBatch)])
        defer { h.cleanUp() }

        let result = try await CardGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillName: "DSA", concept: concept, material: "notes",
                      context: RoutingContext())

        #expect(result.cards.allSatisfy { !$0.isApproved },
                "a generated card came back already in the schedule")
        #expect(result.cards.allSatisfy { $0.origin == .ai })
    }

    /// A card that only makes sense with the source material in front of you is unanswerable
    /// six months later, which is exactly when it will be asked.
    @Test("Cards referring to the material are rejected")
    func danglingReferencesRejected() async throws {
        let batch = """
        {"cards":[
          {"front":"What does the example above return for an empty input?","back":"nil"},
          {"front":"In the passage, which structure was recommended?","back":"a hash table"},
          {"front":"Why does a hash collision degrade lookup?","back":"It forces a scan."}
        ]}
        """
        let h = try await SharedHarness.make(local: [.success(batch)])
        defer { h.cleanUp() }

        let result = try await CardGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillName: "DSA", concept: concept, material: "notes",
                      context: RoutingContext())

        #expect(result.cards.count == 1)
        #expect(result.cards[0].front.hasPrefix("Why does"))
        #expect(result.rejected.count == 2)
    }

    /// A paragraph on the back cannot be recalled in ten seconds, so it is failed forever and
    /// becomes a leech — a review-queue problem created here.
    @Test("An answer too long to recall is rejected")
    func longAnswersRejected() async throws {
        let long = String(repeating: "a reason it works this way, ", count: 20)
        let batch = """
        {"cards":[{"front":"Why use a hash table?","back":"\(long)"},
                  {"front":"What is a load factor?","back":"Entries divided by buckets."}]}
        """
        let h = try await SharedHarness.make(local: [.success(batch)])
        defer { h.cleanUp() }

        let result = try await CardGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillName: "DSA", concept: concept, material: "notes",
                      context: RoutingContext())

        #expect(result.cards.count == 1)
        #expect(result.cards[0].front == "What is a load factor?")
        #expect(result.rejected.contains { $0.contains("too long to recall") })
    }

    @Test("A card repeating one they already have is rejected")
    func duplicatesRejected() async throws {
        let h = try await SharedHarness.make(local: [.success(Self.goodBatch)])
        defer { h.cleanUp() }

        let result = try await CardGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillName: "DSA", concept: concept, material: "notes",
                      avoidFronts: ["Why is a hash table's worst-case lookup O(n)?"],
                      context: RoutingContext())

        #expect(result.cards.count == 1)
        #expect(result.rejected.count == 1)
    }

    @Test("An empty side is rejected rather than stored")
    func emptySidesRejected() async throws {
        let batch = """
        {"cards":[{"front":"","back":"something"},{"front":"A question?","back":"   "},
                  {"front":"A real question?","back":"A real answer."}]}
        """
        let h = try await SharedHarness.make(local: [.success(batch)])
        defer { h.cleanUp() }

        let result = try await CardGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillName: "DSA", concept: concept, material: "notes",
                      context: RoutingContext())

        #expect(result.cards.count == 1)
        #expect(result.rejected.count == 2)
    }

    @Test("A batch with no cards at all fails rather than returning nothing quietly")
    func emptyBatchFails() async throws {
        let h = try await SharedHarness.make(local: [.success(#"{"cards":[]}"#),
                                               .success(#"{"cards":[]}"#)])
        defer { h.cleanUp() }

        await #expect(throws: (any Error).self) {
            _ = try await CardGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
                .generate(skillName: "DSA", concept: concept, material: "notes",
                          context: RoutingContext())
        }
    }

    /// The same local salvage the item generator relies on, reached through this capability.
    @Test("A batch with a trailing comma is recovered without a second call")
    func malformedIsSalvaged() async throws {
        let malformed = """
        {"cards":[{"front":"Why use a hash table?","back":"Average O(1) lookup.",},]}
        """
        let h = try await SharedHarness.make(local: [.success(malformed)])
        defer { h.cleanUp() }

        let result = try await CardGenerator(dispatcher: h.dispatcher, prompts: h.prompts)
            .generate(skillName: "DSA", concept: concept, material: "notes",
                      context: RoutingContext())
        #expect(result.cards.count == 1)
    }
}
