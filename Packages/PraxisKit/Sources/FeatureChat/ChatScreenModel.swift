import Foundation
import LearningCore

/// S14 — chat with concept context (`docs/05 § S14`).
///
/// Basic in M3: a conversation, the concept it is anchored to, and honest labelling of which
/// tier answered. Grounded citations arrive with the knowledge base in M7, so this model
/// deliberately has no citation surface yet rather than a stub that implies one.
public struct ChatScreenModel: Sendable {

    public struct Message: Sendable, Equatable, Identifiable {
        public let id: Int64
        public let role: Role
        public let text: String
        public let at: Date
        /// The model that produced it. `nil` for the user's own turns.
        public let modelID: String?
        /// True when this was answered below the capability's preferred tier.
        public let isDegraded: Bool

        public enum Role: String, Sendable, Equatable {
            case user, assistant
            /// Not a turn — a failure the user needs to see in place, so the conversation
            /// reads as a record of what actually happened.
            case failure
        }

        public init(id: Int64, role: Role, text: String, at: Date,
                    modelID: String? = nil, isDegraded: Bool = false) {
            self.id = id; self.role = role; self.text = text; self.at = at
            self.modelID = modelID; self.isDegraded = isDegraded
        }

        public var isFromUser: Bool { role == .user }
    }

    /// What the conversation is anchored to. Shown as a removable chip: an anchored chat and
    /// a general one behave differently and the user should be able to see which they have.
    public struct Context: Sendable, Equatable {
        public let conceptID: Int64
        public let conceptName: String
        public let skillName: String
        public let masteryScore: Double
        public let isPropagated: Bool

        public init(conceptID: Int64, conceptName: String, skillName: String,
                    masteryScore: Double, isPropagated: Bool) {
            self.conceptID = conceptID
            self.conceptName = conceptName
            self.skillName = skillName
            self.masteryScore = masteryScore
            self.isPropagated = isPropagated
        }

        public var label: String { "\(skillName) › \(conceptName)" }
        /// The estimate behind the chip, hedged when it was never measured.
        public var detail: String {
            isPropagated
                ? "inferred, not tested"
                : "mastery \(Int(masteryScore.rounded()))/100"
        }
    }

    public let messages: [Message]
    public let context: Context?
    public let isAwaitingReply: Bool
    /// Non-nil when the chat cannot run at all — offline with no local model, say.
    public let unavailableReason: String?

    public init(messages: [Message], context: Context? = nil,
                isAwaitingReply: Bool = false, unavailableReason: String? = nil) {
        self.messages = messages
        self.context = context
        self.isAwaitingReply = isAwaitingReply
        self.unavailableReason = unavailableReason
    }

    public var canSend: Bool { !isAwaitingReply && unavailableReason == nil }
    public var isEmpty: Bool { messages.isEmpty }

    /// The opening line when a chat is anchored to a concept.
    public var placeholder: String {
        guard let context else { return "Ask anything" }
        return "Ask about \(context.conceptName)"
    }

    /// Shown in the empty state. Concrete prompts beat a blank box, and these are the three
    /// things a learner actually wants from a concept they are stuck on.
    ///
    /// Each names the concept, because tapping one sends it verbatim — a prompt that relies
    /// on the anchor being attached breaks the moment the user clears the context chip.
    public var suggestions: [String] {
        guard let context else { return [] }
        return [
            "Explain \(context.conceptName) from first principles",
            "What's the most common misconception about \(context.conceptName)?",
            "Give me a small \(context.conceptName) example I can work through",
        ]
    }
}
