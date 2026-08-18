import Foundation
import LearningCore
import Persistence
import FeatureLearnerModel
import OSLog

/// Builds S11 and applies what the learner does to it (`FR-LMD-*`).
///
/// **This is the first thing in the app that has ever called `LearnerModelPolicy`.** The
/// policy shipped with the M6 domain — decay, the injection threshold and budget, the 10%
/// exploration rate — and nothing consumed it, which is the same state `RemediationPolicy`
/// was in before S09.
///
/// The distinction it draws is what the screen is organised around: **which beliefs are
/// strong enough to act on, and which are merely held.** Everything on this screen is shown
/// at its *decayed* confidence rather than its stored one, because `FR-LMD-04` means those
/// differ as soon as time passes without reinforcement — and a trust contract whose numbers
/// disagree with the app's actual behaviour is not one.
@MainActor
@Observable
public final class LearnerModelStore {
    private let mistakes: MistakeRepository
    private let sessions: SessionRepository
    private let clock: any Clock
    private let policy = LearnerModelPolicy()
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "learner-model")

    public private(set) var screen: LearnerModelScreenModel?

    public init(mistakes: MistakeRepository, sessions: SessionRepository,
                clock: any Clock) {
        self.mistakes = mistakes
        self.sessions = sessions
        self.clock = clock
    }

    public func load() async {
        let now = clock.now
        let traits = (try? await mistakes.traits()) ?? []

        // What the policy would actually put in a prompt, within budget — not simply
        // everything above the threshold. The budget is part of the answer to "which of
        // these is acting on me", so re-deriving it with a filter here would be a second,
        // wrong copy of the rule.
        let injected = Set(policy.forInjection(traits, now: now).map(\.id))

        var inUse: [LearnerModelScreenModel.Trait] = []
        var below: [LearnerModelScreenModel.Trait] = []
        var fading: [LearnerModelScreenModel.Trait] = []

        for trait in traits {
            let decayed = policy.decayed(trait, now: now)
            // Only called faded when decay has moved it enough to matter. Rounding noise on
            // a trait reinforced this morning is not news.
            let hasFaded = trait.confidence - decayed >= 0.05
            let latest = (try? await mistakes.evidence(traitID: trait.id, limit: 1))?.first

            let row = LearnerModelScreenModel.Trait(
                id: trait.id, name: trait.displayName,
                value: trait.value.compactDescription,
                confidence: decayed,
                confidenceBeforeDecay: hasFaded ? trait.confidence : nil,
                evidenceCount: trait.evidenceCount, source: trait.source,
                isPinned: trait.isPinned,
                scopeLabel: trait.scope == "global" ? nil : trait.scope,
                latestEvidence: latest?.note,
                updatedLabel: MistakeStore.relative(trait.updatedAt.date, now: now))

            if injected.contains(trait.id) { inUse.append(row) }
            else if hasFaded { fading.append(row) }
            else { below.append(row) }
        }

        screen = LearnerModelScreenModel(
            inUse: inUse.sorted { $0.confidence > $1.confidence },
            belowThreshold: below.sorted { $0.confidence > $1.confidence },
            fading: fading.sorted { $0.confidence > $1.confidence },
            injectionThreshold: policy.injectionThreshold,
            // Nothing puts traits into a prompt yet — `forInjection` has no other caller.
            // The contract is "nothing about you reaches a prompt without appearing here";
            // saying so keeps it from being read backwards as "everything here reaches one".
            injectionUnavailable: traits.isEmpty
                ? nil
                : "None of this is reaching the model yet — personalising prompts from these "
                + "beliefs isn't wired up. They are recorded and shown, and that is all.")
    }

    /// Observes behaviour and writes what it can defend (`FR-LMD-01`, `FR-LMD-03`).
    ///
    /// Called after a session ends. Cheap: three aggregate queries and a pure function that
    /// usually returns nothing.
    ///
    /// **A trait the learner has edited is never overwritten.** `source.isFromUser` outranks
    /// observation permanently — the same rule `FR-MIS-08` applies to mistake categories.
    /// Someone who corrected a belief about themselves should not have to correct it again
    /// after the next session.
    @discardableResult
    public func observe() async -> Int {
        guard let observations = try? await sessions.traitObservations() else { return 0 }
        let candidates = TraitExtractor().candidates(from: observations)
        guard !candidates.isEmpty else { return 0 }

        let now = clock.now
        let existing = ((try? await mistakes.traits()) ?? [])
            .reduce(into: [String: LearnerTrait]()) { $0[$1.key] = $1 }
        var written = 0

        for candidate in candidates {
            if let current = existing[candidate.key], current.source.isFromUser { continue }

            // Confidence moves through the shipped policy rather than being assigned here.
            // A new belief starts at the policy's default and has to earn its way up;
            // reinforcement has diminishing returns and is capped below 1, because a trait
            // that reaches certainty stops being checkable.
            let agrees = existing[candidate.key]?.value == candidate.value
            let confidence: Double
            if let current = existing[candidate.key] {
                confidence = policy.reinforced(current, agrees: agrees, now: now)
            } else {
                confidence = LearnerTrait(key: candidate.key, value: candidate.value,
                                          firstSeenAt: Timestamp(now),
                                          updatedAt: Timestamp(now)).confidence
            }

            let trait = LearnerTrait(
                id: existing[candidate.key]?.id ?? 0,
                key: candidate.key, value: candidate.value, confidence: confidence,
                evidenceCount: (existing[candidate.key]?.evidenceCount ?? 0) + 1,
                source: .observed,
                isPinned: existing[candidate.key]?.isPinned ?? false,
                firstSeenAt: existing[candidate.key]?.firstSeenAt ?? Timestamp(now),
                updatedAt: Timestamp(now))

            do {
                _ = try await mistakes.upsertTrait(
                    trait, evidence: .init(note: candidate.evidence,
                                           delta: confidence - (existing[candidate.key]?.confidence ?? 0)))
                written += 1
            } catch {
                logger.error("could not write trait: \(String(describing: error))")
            }
        }
        return written
    }

    /// Pinning exempts a trait from decay (`FR-LMD-04`): the learner asserted it, and
    /// forgetting what someone told you because they did not repeat it is not decay, it is
    /// a bug.
    public func setPinned(traitID: Int64, _ pinned: Bool) async {
        guard let trait = (try? await mistakes.traits())?.first(where: { $0.id == traitID })
        else { return }
        var updated = trait
        updated.isPinned = pinned
        // Pinning is itself evidence — the learner acted on the belief, and `FR-LMD-02`
        // does not make an exception for changes the app makes on their behalf.
        try? await mistakes.upsertTrait(
            updated, evidence: .init(note: pinned ? "you pinned this" : "you unpinned this",
                                     delta: 0))
        await load()
    }

    public func forget(traitID: Int64) async {
        try? await mistakes.forgetTrait(traitID: traitID)
        await load()
    }

    /// The full evidence trail for one belief, for the disclosure on S11.
    public func evidence(traitID: Int64) async -> [String] {
        ((try? await mistakes.evidence(traitID: traitID)) ?? []).map(\.note)
    }
}
