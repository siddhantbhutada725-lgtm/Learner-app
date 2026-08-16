import Foundation
import LearningCore
import Persistence
import AIKit
import FeatureReview
import OSLog

/// Runs the review loop (S07) and owns card generation.
///
/// The ordering rule is the session's: **the rating is durable before the UI advances.** A
/// review is the only evidence FSRS parameter optimisation will ever have (`FR-SRS-08`), and
/// unlike an attempt it cannot be inferred from anything else — so `CardRepository.record`
/// writes it durably and the next card is only shown afterwards.
@MainActor
@Observable
public final class ReviewStore {
    private let cards: CardRepository
    private let knowledge: KnowledgeRepository
    private let ai: AIStore
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "review")

    private let scheduler = FSRS.Scheduler()
    private let queue = ReviewQueue()

    public private(set) var screen: ReviewScreenModel?
    /// Cards waiting for the user's approval (`FR-SRS-06`). Drives the badge on Today.
    public private(set) var pendingApprovalCount = 0
    public private(set) var dueCount = 0
    public private(set) var lastError: String?

    private struct Live {
        var day: ReviewQueue.Day
        var index: Int
        var cards: [Int64: CardRepository.Card]
        var names: [Int64: String]
        var startedAt: Date
        var shownAt: Date
        var reviewed: Int
        var againCount: Int
    }
    private var live: Live?

    public init(cards: CardRepository, knowledge: KnowledgeRepository, ai: AIStore,
                clock: any Clock) {
        self.cards = cards
        self.knowledge = knowledge
        self.ai = ai
        self.clock = clock
    }

    // MARK: - Counts

    /// Refreshes the badges Today shows. Cheap enough to call on every appearance.
    public func refreshCounts() async {
        let entries = (try? await cards.scheduleEntries()) ?? []
        dueCount = queue.today(entries, now: clock.now).cards.count
        pendingApprovalCount = ((try? await cards.pendingApproval()) ?? []).count
    }

    /// How many cards come due on each of the next fortnight's days (`FR-ANL-03`).
    public func forecast(days: Int = 14) async -> [Int] {
        let entries = (try? await cards.scheduleEntries()) ?? []
        return queue.forecast(entries, from: clock.now, days: days)
    }

    // MARK: - The loop

    public func start(skillID: Int64? = nil) async {
        screen = ReviewScreenModel(stage: .loading,
                                   progress: .init(done: 0, total: 0, elapsed: 0))

        let entries = (try? await cards.scheduleEntries(skillID: skillID)) ?? []
        let day = queue.today(entries, now: clock.now)

        guard !day.cards.isEmpty else {
            let next = entries.filter { !$0.isSuspended && !$0.isLeech }
                .map(\.due).filter { $0 > clock.now }.min()
            screen = ReviewScreenModel(
                stage: .allCaught(nextDue: next?.formatted(.relative(presentation: .named))),
                progress: .init(done: 0, total: 0, elapsed: 0),
                leechCount: day.leeches.count)
            return
        }

        let loaded = (try? await cards.cards(ids: day.cards.map(\.id))) ?? []
        var byID: [Int64: CardRepository.Card] = [:]
        for card in loaded { byID[card.id] = card }

        live = Live(day: day, index: 0, cards: byID,
                    names: await conceptNames(for: loaded),
                    startedAt: clock.now, shownAt: clock.now, reviewed: 0, againCount: 0)
        present()
    }

    /// Space. Reveals the back and arms the rating buttons.
    public func reveal() {
        guard let state = live, case .asking(let card)? = screen?.stage else { return }
        screen = ReviewScreenModel(stage: .rating(card), progress: progress(state),
                                   backlog: backlog(state), leechCount: state.day.leeches.count)
    }

    /// 1–4. Schedules the card, records the review durably, and moves on.
    public func rate(_ rating: FSRS.Rating) async {
        guard var state = live, state.index < state.day.cards.count,
              let card = state.cards[state.day.cards[state.index].id] else { return }

        let now = clock.now
        let duration = Int(now.timeIntervalSince(state.shownAt) * 1000)
        let result = scheduler.review(card.memory, rating: rating, at: now)

        do {
            try await cards.record(result, cardID: card.id, sessionID: nil,
                                   durationMS: duration)
        } catch {
            // The rating is the user's work. Losing it silently and moving on would be the
            // worst possible outcome, so the loop stops here and says so.
            logger.error("failed to record review: \(String(describing: error))")
            lastError = String(describing: error)
            return
        }

        // `FR-SRS-05`. A card past the lapse threshold leaves the drill for re-teaching
        // rather than earning another attempt at the prompt that made it a leech.
        if result.memory.lapses >= queue.settings.leechThreshold {
            try? await cards.markLeech(cardID: card.id)
        }

        state.cards[card.id] = CardRepository.Card(
            id: card.id, uuid: card.uuid, conceptID: card.conceptID, itemID: card.itemID,
            kind: card.kind, front: card.front, back: card.back, origin: card.origin,
            approvedAt: card.approvedAt, isSuspended: card.isSuspended, memory: result.memory)
        state.reviewed += 1
        if rating == .again { state.againCount += 1 }
        state.index += 1
        state.shownAt = clock.now
        live = state

        present()
        await refreshCounts()
    }

    public func exit() {
        live = nil
        screen = nil
    }

    // MARK: - Presentation

    private func present() {
        guard let state = live else { return }
        guard state.index < state.day.cards.count else {
            screen = ReviewScreenModel(
                stage: .done(.init(reviewed: state.reviewed, againCount: state.againCount,
                                   remaining: state.day.deferred.count)),
                progress: progress(state), leechCount: state.day.leeches.count)
            live = nil
            return
        }

        let entry = state.day.cards[state.index]
        guard let card = state.cards[entry.id] else {
            // A card that vanished between planning and presenting — deleted in another
            // window, most likely. Skip rather than stall.
            var next = state
            next.index += 1
            live = next
            present()
            return
        }

        screen = ReviewScreenModel(
            stage: .asking(.init(
                id: card.id,
                front: card.front,
                back: card.back,
                breadcrumb: card.conceptID.flatMap { state.names[$0] } ?? "Review",
                seenLabel: ReviewScreenModel.seenLabel(reps: card.memory.reps),
                lastSeenLabel: ReviewScreenModel.lastSeenLabel(
                    lastReview: card.memory.lastReview, now: clock.now),
                ratings: ReviewScreenModel.ratings(for: card.memory, scheduler: scheduler,
                                                   now: clock.now))),
            progress: progress(state),
            backlog: backlog(state),
            leechCount: state.day.leeches.count)
    }

    private func progress(_ state: Live) -> ReviewScreenModel.Progress {
        .init(done: state.reviewed, total: state.day.cards.count,
              elapsed: clock.now.timeIntervalSince(state.startedAt))
    }

    private func backlog(_ state: Live) -> ReviewScreenModel.BacklogNotice? {
        guard !state.day.deferred.isEmpty else { return nil }
        let total = state.day.cards.count + state.day.deferred.count
        let perDay = max(state.day.cards.count, 1)
        return .init(due: total, showing: state.day.cards.count,
                     spreadOverDays: max(Int(ceil(Double(state.day.deferred.count)
                                                  / Double(perDay))), 1))
    }

    private func conceptNames(for cards: [CardRepository.Card]) async -> [Int64: String] {
        var names: [Int64: String] = [:]
        for id in Set(cards.compactMap(\.conceptID)) {
            if let concept = try? await knowledge.concept(id: id) {
                names[id] = concept.name
            }
        }
        return names
    }

    // MARK: - Generation and approval

    /// Writes cards from the concepts a session just covered (`FR-SRS-06`).
    ///
    /// Called at the recap, because that is when the material is freshest and when the user
    /// is already in a reviewing frame of mind. Nothing generated here is approved — it lands
    /// in the queue and waits.
    public func generateCards(forConcepts conceptIDs: [Int64], skillName: String) async {
        guard !conceptIDs.isEmpty else { return }
        let generator = CardGenerator(dispatcher: ai.dispatcher, prompts: ai.prompts)

        for conceptID in conceptIDs {
            guard let concept = try? await knowledge.concept(id: conceptID),
                  let summary = concept.summary, !summary.isEmpty else { continue }
            do {
                let existing = ((try? await cards.pendingApproval(limit: 200)) ?? [])
                    .filter { $0.conceptID == conceptID }.map(\.front)
                let result = try await generator.generate(
                    skillName: skillName, concept: concept, material: summary,
                    avoidFronts: existing, context: ai.context())
                let stored = try await cards.insert(result.cards)
                logger.info("""
                    generated \(stored.count) card(s) for “\(concept.name)”, \
                    \(result.rejected.count) rejected
                    """)
            } catch {
                logger.error("""
                    card generation failed for “\(concept.name)”: \(String(describing: error))
                    """)
            }
        }
        await refreshCounts()
    }

    public func approve(cardIDs: [Int64]) async {
        do {
            try await cards.approve(cardIDs: cardIDs)
            await refreshCounts()
        } catch {
            lastError = String(describing: error)
        }
    }

    public func reject(cardID: Int64) async {
        try? await cards.delete(cardID: cardID)
        await refreshCounts()
    }

    public func pendingCards(limit: Int = 50) async -> [CardRepository.Card] {
        ((try? await cards.pendingApproval(limit: limit)) ?? [])
    }
}
