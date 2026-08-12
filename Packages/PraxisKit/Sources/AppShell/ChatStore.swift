import Foundation
import LearningCore
import Persistence
import AIKit
import FeatureChat
import OSLog

/// Drives S14. Basic in M3: a single in-memory conversation with optional concept context.
///
/// Deliberately not persisted yet. `docs/04` has no conversation table until the knowledge
/// base lands in M7, and inventing one now would mean a schema written before the grounded
/// tutoring it exists to serve. Losing a chat on quit is the honest cost of that, and the
/// screen says nothing that implies otherwise.
@MainActor
@Observable
public final class ChatStore {
    private let ai: AIStore
    private let knowledge: KnowledgeRepository
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "chat")

    private var messages: [ChatScreenModel.Message] = []
    private var context: ChatScreenModel.Context?
    private var isAwaitingReply = false
    private var nextID: Int64 = 1

    public init(ai: AIStore, knowledge: KnowledgeRepository, clock: any Clock) {
        self.ai = ai
        self.knowledge = knowledge
        self.clock = clock
    }

    public func model(for conversationID: Int64?) -> ChatScreenModel {
        ChatScreenModel(messages: messages, context: context, isAwaitingReply: isAwaitingReply)
    }

    /// Anchors the conversation to a concept, so the model gets the same context the user
    /// is looking at.
    public func setContext(conceptID: Int64, skillName: String, mastery: Mastery) async {
        guard let concept = try? await knowledge.concept(id: conceptID) else { return }
        context = ChatScreenModel.Context(
            conceptID: conceptID, conceptName: concept.name, skillName: skillName,
            masteryScore: mastery.score, isPropagated: mastery.isPropagated)
    }

    public func clearContext() { context = nil }

    public func send(_ text: String) async {
        guard !isAwaitingReply else { return }
        append(.init(id: takeID(), role: .user, text: text, at: clock.now))
        isAwaitingReply = true
        defer { isAwaitingReply = false }

        do {
            let system = context.map {
                "The learner is studying \($0.skillName), currently on “\($0.conceptName)” "
                + "(\($0.detail)). Answer at that level."
            }
            let response = try await ai.dispatcher.dispatch(
                capability: .studyPartnerTurn,
                request: CompletionRequest(
                    model: "", system: system,
                    messages: messages.filter { $0.role != .failure }.map {
                        .init(role: $0.isFromUser ? .user : .assistant, content: $0.text)
                    },
                    maxOutputTokens: 1024, temperature: 0.7, timeout: 120,
                    // Prose, not a contract — thinking helps here and there is budget for it.
                    allowsReasoning: true),
                context: RoutingContext())

            append(.init(id: takeID(), role: .assistant, text: response.text, at: clock.now,
                         modelID: response.modelID, isDegraded: response.isDegraded))
        } catch {
            // Recorded in the transcript rather than raised as an alert that vanishes: the
            // conversation should read as a record of what actually happened.
            logger.error("chat turn failed: \(String(describing: error))")
            append(.init(id: takeID(), role: .failure, text: Self.describe(error),
                         at: clock.now))
        }
    }

    private func append(_ message: ChatScreenModel.Message) {
        messages.append(message)
    }

    private func takeID() -> Int64 {
        defer { nextID += 1 }
        return nextID
    }

    private static func describe(_ error: any Error) -> String {
        if let error = error as? RoutingFailure { return error.userMessage }
        if let error = error as? ProviderError, case .unreachable = error {
            return "No model is reachable. Start Ollama to chat offline."
        }
        return "That turn failed: \(error)."
    }
}
