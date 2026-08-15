import Foundation
import LearningCore
import Persistence

/// `harness plan --db PATH` — prints the session the app would offer, without running it.
///
/// Written while warming the pool for the first dogfooding run, on the realisation that
/// guessing which concepts the planner picks is a good way to generate questions for the
/// wrong ones. Selection is a graph computation over prerequisites and mastery, and with no
/// placement yet the frontier is *only the roots* — which is not obvious from reading the
/// concept list.
///
/// Cheap, offline, and reads nothing but the database, so it can be run against a real store
/// between sessions to see what tomorrow looks like.
enum PlanPreview {

    static func run(databaseURL: URL, minutes: Int) async throws {
        let clock = SystemClock()
        let database = try AppDatabase(url: databaseURL)
        let events = SQLiteEventJournal(database: database)
        let undo = UndoCoordinator(database: database, clock: clock)
        let knowledge = KnowledgeRepository(database: database, undo: undo, events: events,
                                            clock: clock)
        let items = ItemRepository(database: database, undo: undo, clock: clock)

        for skill in try await knowledge.skills() where skill.status == .active {
            let (graph, masteries) = try await knowledge.graph(forSkill: skill.id)
            let measured = masteries.values.filter { $0.evidenceCount > 0 }
            let theta = measured.isEmpty
                ? 1200
                : measured.reduce(0) { $0 + $1.theta } / Double(measured.count)

            let plan = SessionPlanner().plan(.init(
                skillID: skill.id, availableMinutes: minutes, graph: graph,
                masteries: masteries, theta: theta, now: clock.now))

            print("""

            ── \(skill.name) — \(minutes) minutes ──────────────────────
            \(plan.rationale)

            """)

            let planned = plan.segments.flatMap(\.items)
            for segment in plan.segments {
                let name = segment.conceptID.flatMap { graph.concepts[$0]?.name }
                print("  \(segment.kind.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)) "
                    + "\(segment.estimatedMinutes)m  \(segment.items.count) item(s)"
                    + (name.map { "  — \($0)" } ?? ""))
            }

            print("\n  items by concept, and whether the pool can serve them:")
            let byConcept = Dictionary(grouping: planned, by: \.conceptID)
            var shortfall = 0
            for (conceptID, group) in byConcept.sorted(by: { $0.value.count > $1.value.count }) {
                let name = graph.concepts[conceptID]?.name ?? "concept \(conceptID)"
                let available = try await items.availableCount(conceptID: conceptID,
                                                                skillID: skill.id)
                let short = max(group.count - available, 0)
                shortfall += short
                print("    \(short > 0 ? "✗" : "✓") \(name): needs \(group.count), "
                    + "pool has \(available)\(short > 0 ? "  → \(short) would be generated" : "")")
            }
            print("""

              \(planned.count) item(s) planned, \(shortfall) short.
              \(shortfall > 0
                  ? "Pressing Start would generate before the first question appears."
                  : "Pressing Start goes straight to the first question.")
            """)
        }
    }
}
