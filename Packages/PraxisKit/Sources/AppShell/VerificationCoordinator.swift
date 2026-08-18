import Foundation
import LearningCore
import Persistence
import AIKit
import OSLog

/// Runs item verification as a background job (`docs/08 § 7`).
///
/// **It never blocks a session.** Verification is the quality mechanism, not part of the
/// loop: an item is practisable the moment it exists, badged as unverified, and its status
/// changes later without anyone waiting. That is why this is a queue rather than a step in
/// generation.
///
/// On a machine with no free-tier cloud model this does nothing at all, on purpose.
/// `verifyItem` floors at `freeCloud` and defers rather than degrading, so every job comes
/// back as a `RoutingFailure` and `AIJobQueue.drain` marks it deferred rather than failed —
/// the work is not lost, it is waiting for a model that can honestly do it.
@MainActor
public final class VerificationCoordinator {
    private let items: ItemRepository
    private let ai: AIStore
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "verify")

    private var drainTask: Task<Void, Never>?

    public init(items: ItemRepository, ai: AIStore) {
        self.items = items
        self.ai = ai
    }

    struct Payload: Codable { let itemID: Int64 }

    /// Registers the handler on the shared queue.
    ///
    /// Called once from the composition root. Until this ran, `AIJobQueue` had no handlers
    /// registered at all — every job it held would have been marked dead on the first drain
    /// for want of one, which is a queue that quietly destroys work rather than doing it.
    public func register() async {
        await ai.jobs.register(.verifyItem) { [items, ai] job in
            guard let data = job.payload.data(using: .utf8),
                  let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
                throw VerificationFailure.badPayload(job.payload)
            }
            guard let loaded = try await items.load(id: payload.itemID) else {
                // Deleted between enqueue and drain. Not a failure — nothing to verify.
                return "item gone"
            }
            // Already settled by a person or a previous run. The learner's verdict outranks
            // this one and must never be overwritten by it (`docs/08 § 7`).
            guard loaded.item.verification == .unverified
                    || loaded.item.verification == .selfConsistent else {
                return "already \(loaded.item.verification.rawValue)"
            }

            let verdict = try await ItemAnswerVerifier(dispatcher: ai.dispatcher,
                                                       prompts: ai.prompts)
                .verify(loaded, context: ai.context())

            // `unverified` is a real verdict here — agreement that wasn't confident enough
            // to promote. Writing it back would be a no-op, so it is skipped rather than
            // churning `verified_at` on an item nothing was decided about.
            if verdict.status != .unverified {
                try await items.setVerification(verdict.status, itemID: payload.itemID,
                                                notes: verdict.notes)
            }
            return verdict.status.rawValue
        }
    }

    /// Queues everything in a skill that has never been checked.
    ///
    /// The idempotency key is the item, so enqueueing the same item twice — which happens
    /// every time this is called after a session — returns the existing job instead of
    /// piling up duplicates (`FR-ITM-10`).
    @discardableResult
    public func enqueue(skillID: Int64, limit: Int = 20) async -> Int {
        let pending = (try? await items.needingVerification(skillID: skillID, limit: limit))
            ?? []
        var queued = 0
        for item in pending {
            // Coding items go down the `executed` path instead — running the reference
            // solution against its own tests is a stronger check than any opinion.
            guard item.kind.isMultipleChoice else { continue }
            guard let payload = try? String(
                decoding: JSONEncoder().encode(Payload(itemID: item.id)), as: UTF8.self)
            else { continue }
            do {
                _ = try await ai.jobs.enqueue(
                    capability: .verifyItem, payload: payload,
                    priority: AIJobQueue.Priority.maintenance,
                    idempotencyKey: "verify-\(item.id)")
                queued += 1
            } catch {
                logger.error("could not queue verification: \(String(describing: error))")
            }
        }
        return queued
    }

    /// Works the queue without blocking anything.
    ///
    /// **The handle is cleared when the drain finishes.** The guard this used to carry —
    /// start only if the task is nil or cancelled — never becomes true again once a drain
    /// completes normally, so every later call returned immediately and the queue stopped
    /// being worked. `onItemsGenerated` fires after every generated batch, so verification
    /// was only ever running for the first one in a session. Found while wiring the mistake
    /// classifier, which has the same shape; `MistakeClassificationTests`
    /// `laterWrongAnswersAreAlsoClassified` is the test that names the failure.
    public func drainInBackground() {
        guard drainTask == nil else { return }
        drainTask = Task { [weak self, ai, logger] in
            let outcome = await ai.jobs.drain()
            if outcome.succeeded > 0 || outcome.failed > 0 {
                logger.info("""
                    verification drain: \(outcome.succeeded) done, \(outcome.failed) deferred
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

    enum VerificationFailure: Error, Equatable {
        case badPayload(String)
    }
}
