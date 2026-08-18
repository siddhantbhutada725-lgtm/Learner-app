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
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "mistakes")

    private var drainTask: Task<Void, Never>?

    public init(sessions: SessionRepository, items: ItemRepository,
                mistakes: MistakeRepository, knowledge: KnowledgeRepository, ai: AIStore,
                clock: any Clock) {
        self.sessions = sessions
        self.items = items
        self.mistakes = mistakes
        self.knowledge = knowledge
        self.ai = ai
        self.clock = clock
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

    /// Groups mistakes into patterns (`FR-MIS-04`), and records the trend of each.
    ///
    /// Runs after a classification drain rather than on a schedule: a pattern is only ever
    /// created by a new mistake arriving, so there is nothing to recompute in between.
    ///
    /// **Only mistakes a model actually read are clustered.** A heuristic summary describes
    /// how something was answered, not what was misunderstood, and two of them for unrelated
    /// mistakes score 0.785–1.000 against each other — clustering them would collapse
    /// everything the model never read into one confident, fabricated pattern. On this
    /// machine that is most mistakes, so this exclusion is the difference between an empty
    /// patterns list and a wrong one.
    @discardableResult
    public func clusterPatterns(skillID: Int64? = nil) async -> Int {
        // **Every clusterable mistake, not just the unassigned ones.** `unclustered` excludes
        // anything already in a pattern, and clustering only those means a pattern can never
        // grow: the third instance of a mistake arrives alone, never reaches
        // `minimumMembers`, and stays unassigned forever while the pattern it belongs to
        // sits frozen at its original two. Re-clustering the whole set is cheap — these are
        // hundreds of short strings — and it is the only way membership stays true.
        let candidates = ((try? await mistakes.mistakes(skillID: skillID, limit: 500)) ?? [])
            .filter { LexicalVectoriser.isClusterable(classifiedBy: $0.classifiedBy) }
        guard candidates.count > 1 else { return 0 }

        let vectoriser = LexicalVectoriser()
        // **Fitted to these summaries, not to the vectoriser's defaults.** The prompt makes
        // the model write one sentence shape — "treated X as if it were Y" — and without
        // discounting what every summary shares, that shape dominates the comparison: five
        // unrelated mistakes clustered into one pattern the first time this ran against the
        // real model. IDF over the corpus removes whatever the boilerplate happens to be,
        // which matters because the prompt will change and the next template would otherwise
        // bring the bug back.
        let weights = vectoriser.weights(over: candidates.map(\.summary))
        let clusterer = PatternClusterer(threshold: LexicalVectoriser.clusteringThreshold)
        let clusters = clusterer.cluster(candidates.map { mistake in
            .init(id: mistake.id, category: mistake.category,
                  embedding: vectoriser.vector(for: mistake.summary, weights: weights),
                  summary: mistake.summary)
        })

        let now = clock.now
        let byID = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var written = 0

        for cluster in clusters {
            let members = cluster.members.compactMap { byID[$0.id] }
            guard let earliest = members.map(\.createdAt.date).min(),
                  let latest = members.map(\.createdAt.date).max() else { continue }

            // `FR-MIS-06` lives in the detector, not here: it refuses a direction below its
            // sample threshold and reports the size it used either way.
            let reading = TrendDetector().detect(occurrences: members.map(\.createdAt.date),
                                                 now: now)
            do {
                _ = try await mistakes.upsertPattern(
                    MistakePattern(
                        id: 0,
                        // Keyed on the **earliest** member, not the whole membership.
                        // Membership changes every time the pattern grows, so hashing all of
                        // it would mint a new pattern on each new instance and orphan the
                        // old one. The earliest member is already the cluster's anchor —
                        // `PatternClusterer` takes the label from it — and it is stable as
                        // the cluster grows.
                        uuid: Self.patternUUID(anchoredOn: members.map(\.id).min() ?? 0),
                        skillID: skillID ?? members.first?.skillID,
                        label: cluster.label, category: cluster.category,
                        firstSeenAt: Timestamp(earliest), lastSeenAt: Timestamp(latest),
                        trend: reading.trend, trendSampleSize: reading.sampleSize),
                    memberIDs: members.map(\.id))
                written += 1
            } catch {
                logger.error("could not write pattern: \(String(describing: error))")
            }
        }
        return written
    }

    /// A UUID derived from the cluster's earliest member, so clustering is idempotent
    /// *and* a growing pattern stays the same pattern.
    ///
    /// `upsertPattern` keys on the uuid. Minting a fresh one each run would create a new
    /// pattern on every drain and orphan the old ones with stale counts — S08's occurrence
    /// numbers would climb without anyone making a new mistake.
    ///
    /// If the earliest member is later dismissed or recategorised out, the anchor moves and
    /// this becomes a different pattern. That is defensible — the thing the pattern was
    /// named after is gone — and it is the reason the anchor is not the whole membership,
    /// which would change on every single new instance.
    static func patternUUID(anchoredOn memberID: Int64) -> UUID {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in String(memberID).utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for offset in 0..<8 {
            bytes[offset] = UInt8((hash >> (8 * UInt64(offset))) & 0xff)
            bytes[offset + 8] = UInt8((hash >> (8 * UInt64(7 - offset))) & 0xff)
        }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5],
                           bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11],
                           bytes[12], bytes[13], bytes[14], bytes[15]))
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
            // Grouping runs after the drain, in the same background task: a pattern can
            // only appear because a new mistake did.
            if outcome.succeeded > 0 { _ = await self?.clusterPatterns() }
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
