import Foundation
import LearningCore
import Persistence
import AIKit
import OSLog

/// Classifies wrong answers as a background job (`FR-MIS-01`).
///
/// **Never in the answer path.** `classify_mistake` measures at a p50 of 6.6 s on the local
/// tier, and the session advances the moment an attempt is durable — putting a six-second
/// model call between a wrong answer and its explanation would make the loop feel broken to
/// buy a label nobody is waiting for. So this is a queue, like verification, worked at
/// maintenance priority.
///
/// **It writes fewer rows than there are wrong answers, on purpose.** `MistakeClassifier`
/// throws `notClassifiable` when neither the model nor the signals can say, and this drops
/// the job rather than inventing a category. That is not a gap to close later: `mistake.category`
/// is what `PatternClusterer` groups on, so a guessed label does not fail quietly — it
/// manufactures a pattern that is not there, and `FR-MIS-08` then makes the learner correct
/// it by hand.
@MainActor
public final class MistakeCoordinator {
    private let sessions: SessionRepository
    private let items: ItemRepository
    private let mistakes: MistakeRepository
    private let knowledge: KnowledgeRepository
    private let ai: AIStore
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "mistakes")

    private var drainTask: Task<Void, Never>?

    public init(sessions: SessionRepository, items: ItemRepository,
                mistakes: MistakeRepository, knowledge: KnowledgeRepository, ai: AIStore) {
        self.sessions = sessions
        self.items = items
        self.mistakes = mistakes
        self.knowledge = knowledge
        self.ai = ai
    }

    struct Payload: Codable {
        let attemptID: Int64
        let itemID: Int64
        let conceptID: Int64?
        let skillID: Int64?
    }

    enum MistakeFailure: Error, Equatable {
        case badPayload(String)
    }

    /// Registers the handler on the shared queue. Called once from the composition root.
    public func register() async {
        await ai.jobs.register(.classifyMistake) { [sessions, items, mistakes, knowledge, ai] job in
            guard let data = job.payload.data(using: .utf8),
                  let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
                throw MistakeFailure.badPayload(job.payload)
            }
            guard let attempt = try await sessions.attempt(id: payload.attemptID),
                  let loaded = try await items.load(id: payload.itemID) else {
                // Deleted between enqueue and drain. Nothing to interpret.
                return "attempt gone"
            }
            // A correct answer is not a mistake. Reachable because a dispute can re-grade an
            // attempt after its job was queued.
            guard attempt.isCorrect != true else { return "no longer wrong" }

            let row = try await sessions.mistakeSignals(
                attemptID: payload.attemptID, conceptID: payload.conceptID,
                kind: loaded.item.kind)
            let signals = MistakeHeuristic.Signals(
                latencySeconds: Double(attempt.latencyMS) / 1000,
                medianSeconds: row.medianSeconds,
                confidence: row.confidence,
                wasAbandoned: row.wasAbandoned,
                hasPriorSuccess: row.hasPriorSuccess,
                isEstablished: row.isEstablished)

            var conceptName = "this concept"
            if let conceptID = payload.conceptID,
               let concept = try? await knowledge.concept(id: conceptID) {
                conceptName = concept.name
            }

            do {
                let verdict = try await MistakeClassifier(dispatcher: ai.dispatcher,
                                                          prompts: ai.prompts)
                    .classify(question: loaded.item.prompt,
                              correctAnswer: loaded.options.first(where: \.isCorrect)?.body
                                  ?? loaded.item.answer ?? "(not recorded)",
                              theirAnswer: Self.theirAnswer(attempt, loaded),
                              concept: conceptName,
                              signals: signals, context: ai.context())

                try await mistakes.record(Mistake(
                    id: 0, uuid: UUID(), attemptID: payload.attemptID,
                    conceptID: payload.conceptID, skillID: payload.skillID,
                    category: verdict.category, summary: verdict.summary,
                    why: verdict.why, fix: verdict.fix,
                    // A heuristic reading is recorded as such rather than attributed to a
                    // model that never saw the answer. S08 needs to be able to say so.
                    classifiedBy: verdict.source.modelID ?? "heuristic"))
                return verdict.category.rawValue + (verdict.isApproximate ? " (approx)" : "")
            } catch MistakeClassifier.Failure.notClassifiable {
                // The honest outcome, and the common one. Not a failure of the job — there
                // was nothing defensible to write.
                return "not classifiable"
            }
        }
    }

    /// Queues one wrong answer. Idempotent on the attempt, so a retry or a re-drain revises
    /// nothing and duplicates nothing (`FR-ITM-10`).
    public func enqueue(attemptID: Int64, itemID: Int64, conceptID: Int64?,
                        skillID: Int64?) async {
        guard let payload = try? String(
            decoding: JSONEncoder().encode(Payload(attemptID: attemptID, itemID: itemID,
                                                   conceptID: conceptID, skillID: skillID)),
            as: UTF8.self) else { return }
        do {
            _ = try await ai.jobs.enqueue(
                capability: .classifyMistake, payload: payload,
                priority: AIJobQueue.Priority.maintenance,
                idempotencyKey: "classify-\(attemptID)")
        } catch {
            logger.error("could not queue classification: \(String(describing: error))")
        }
    }

    /// Works the queue without blocking anything.
    ///
    /// **The handle is cleared when the drain finishes, and that is not incidental.** The
    /// obvious guard — start only if `drainTask` is nil or cancelled — never becomes true
    /// again once a drain completes normally, so every later call returns immediately and
    /// the queue stops being worked. Verification gets away with it because it enqueues once
    /// per session; wrong answers arrive throughout one, so here it would mean only the
    /// mistakes made before the first drain were ever classified. `laterWrongAnswersAreAlsoClassified`
    /// is the test, and it fails against the naive guard.
    public func drainInBackground() {
        guard drainTask == nil else { return }
        drainTask = Task { [weak self, ai, logger] in
            let outcome = await ai.jobs.drain()
            if outcome.succeeded > 0 || outcome.failed > 0 {
                logger.info("""
                    mistake drain: \(outcome.succeeded) done, \(outcome.failed) deferred
                    """)
            }
            self?.drainTask = nil
        }
    }

    /// Awaits the current drain. Tests only — the app never waits on it.
    func awaitDrain() async {
        await drainTask?.value
    }

    public func cancel() {
        drainTask?.cancel()
        drainTask = nil
    }

    /// What the learner actually put down, whichever kind of item it was.
    private static func theirAnswer(_ attempt: Attempt,
                                    _ loaded: ItemRepository.Loaded) -> String {
        if let text = attempt.responseText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }
        return "(left blank)"
    }
}
