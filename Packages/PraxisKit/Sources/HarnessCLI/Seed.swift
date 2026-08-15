import Foundation
import LearningCore
import Persistence
import AIKit

/// `print` to a pipe is block-buffered, and a seeding run that reports nothing for ten
/// minutes is indistinguishable from one that has hung — which is exactly how the first run
/// of this was misread.
private func say(_ message: String) {
    print(message)
    fflush(stdout)
}

/// `harness seed --db PATH` — puts a real, studiable DSA skill into a database.
///
/// **Why this exists.** The session loop has never been run by a person, and every screen in
/// the path to running one is unreviewed. Seeding through the same repositories and the same
/// generator the app uses means the dogfooding run tests the loop rather than testing whether
/// the skill-creation screens work — those are a separate question, and finding out about
/// both at once tells you nothing about either.
///
/// **The concept graph is written by hand, not generated, and that is deliberate.**
/// `docs/17 § R3` measured `generate_concept_graph` at 15% coverage: asked for DSA at
/// interview depth it returned *Variables, Control Flow, Loops, Conditionals* and padded the
/// rest with near-duplicates. Studying that for 25 minutes would measure the graph
/// generator's known weakness, not the session engine. Items *are* generated, because item
/// quality is exactly what the run is supposed to judge.
enum Seed {

    /// DSA as an interview actually tests it, with the prerequisite edges that make the
    /// planner's ordering meaningful.
    struct ConceptSpec {
        let name: String
        let summary: String
        let prerequisites: [String]
    }

    static let concepts: [ConceptSpec] = [
        .init(name: "Arrays and Strings",
              summary: "Contiguous indexed storage; in-place manipulation, prefix sums, and "
                     + "the cost of insertion and deletion in the middle.",
              prerequisites: []),
        .init(name: "Hash Tables",
              summary: "Key-value storage with average O(1) lookup via hashing. Collisions "
                     + "resolved by chaining or open addressing; worst case is linear.",
              prerequisites: ["Arrays and Strings"]),
        .init(name: "Two Pointers and Sliding Window",
              summary: "Maintaining a pair of indices, or a window with an invariant, to "
                     + "turn a nested loop into a single pass.",
              prerequisites: ["Arrays and Strings"]),
        .init(name: "Sorting",
              summary: "Comparison sorts and their bounds; when a sort is worth its O(n log "
                     + "n) to make the rest of the problem linear.",
              prerequisites: ["Arrays and Strings"]),
        .init(name: "Binary Search",
              summary: "Halving a sorted range to locate a value in O(log n) — and searching "
                     + "over an answer space rather than an array.",
              prerequisites: ["Sorting"]),
        .init(name: "Linked Lists",
              summary: "Node-and-pointer sequences; reversal, cycle detection, and why "
                     + "indexing costs what indexing costs.",
              prerequisites: []),
        .init(name: "Stacks and Queues",
              summary: "LIFO and FIFO access. Monotonic stacks, and using a queue to make an "
                     + "order of processing explicit.",
              prerequisites: ["Arrays and Strings", "Linked Lists"]),
        .init(name: "Trees and Binary Search Trees",
              summary: "Hierarchical structures, traversal orders, and the BST invariant "
                     + "that makes search logarithmic when the tree stays balanced.",
              prerequisites: ["Linked Lists"]),
        .init(name: "Heaps and Priority Queues",
              summary: "Partially ordered trees giving O(log n) insert and extract-min. "
                     + "Top-k, merging sorted streams, and scheduling.",
              prerequisites: ["Trees and Binary Search Trees"]),
        .init(name: "Graph Representations",
              summary: "Adjacency lists versus matrices, directed versus undirected, and how "
                     + "the representation decides the traversal's complexity.",
              prerequisites: ["Hash Tables", "Linked Lists"]),
        .init(name: "Breadth-First Search",
              summary: "Level-order traversal using a queue. Shortest paths in unweighted "
                     + "graphs, and why BFS finds them and DFS does not.",
              prerequisites: ["Graph Representations", "Stacks and Queues"]),
        .init(name: "Depth-First Search",
              summary: "Traversal that follows one branch to exhaustion. Cycle detection, "
                     + "topological order, and connected components.",
              prerequisites: ["Graph Representations"]),
        .init(name: "Recursion and Backtracking",
              summary: "Solving by self-reference; the base case, the recursion tree, and "
                     + "pruning a search that would otherwise be exponential.",
              prerequisites: ["Depth-First Search"]),
        .init(name: "Dynamic Programming",
              summary: "Overlapping subproblems and optimal substructure. Memoisation versus "
                     + "tabulation, and finding the state that makes the recurrence work.",
              prerequisites: ["Recursion and Backtracking"]),
        .init(name: "Shortest Paths",
              summary: "Dijkstra with a priority queue, and why negative edges break it. "
                     + "Weighted graphs where BFS no longer answers the question.",
              prerequisites: ["Breadth-First Search", "Heaps and Priority Queues"]),
    ]

    /// How many sessions ahead to warm. Two is enough to start and to have the next one
    /// ready; a batch is roughly two minutes on a local 8B, so more is a long wait for
    /// questions that may never be reached.
    static let sessionsToWarm = 2

    static func run(databaseURL: URL, model: String, promptsDirectory: URL,
                    itemsPerConcept: Int) async throws {
        let clock = SystemClock()
        let database = try AppDatabase(url: databaseURL)
        let events = SQLiteEventJournal(database: database)
        let undo = UndoCoordinator(database: database, clock: clock)
        let knowledge = KnowledgeRepository(database: database, undo: undo, events: events,
                                            clock: clock)
        let itemRepository = ItemRepository(database: database, undo: undo, clock: clock)

        // MARK: The provider

        let catalogue = ModelCatalogue(database: database, clock: clock)
        if await catalogue.models().isEmpty {
            _ = try await catalogue.addProvider(.init(
                kind: .ollama, displayName: "Ollama",
                models: [.init(modelID: model, tier: .local, contextTokens: 32_768,
                               supportsJSONSchema: true)]))
            say("registered Ollama with \(model)")
        } else {
            say("provider already registered — leaving it alone")
        }

        // MARK: The skill

        let domains = try await knowledge.domains()
        guard let domain = domains.first(where: { $0.name.localizedCaseInsensitiveContains("comput") })
                        ?? domains.first else {
            throw SeedError.noDomains
        }

        let existing = try await knowledge.skills()
        if let already = existing.first(where: { $0.name == "Data Structures & Algorithms" }) {
            say("skill already exists (id \(already.id)) — skipping graph, topping up items")
            try await generateItems(skillID: already.id, knowledge: knowledge,
                                    itemRepository: itemRepository, database: database,
                                    catalogue: catalogue, clock: clock,
                                    promptsDirectory: promptsDirectory,
                                    itemsPerConcept: itemsPerConcept)
            return
        }

        let skillID = try await knowledge.createSkill(
            domainID: domain.id, name: "Data Structures & Algorithms",
            summary: "The structures and algorithms a technical interview actually asks about.",
            goal: "Interview depth: recognise the pattern, pick the structure, argue the "
                + "complexity.")
        say("created skill \(skillID) in domain “\(domain.name)”")

        var idsByName: [String: Int64] = [:]
        for spec in concepts {
            idsByName[spec.name] = try await knowledge.createConcept(
                skillID: skillID, name: spec.name, summary: spec.summary)
        }
        var edges = 0
        for spec in concepts {
            guard let to = idsByName[spec.name] else { continue }
            for prerequisite in spec.prerequisites {
                guard let from = idsByName[prerequisite] else { continue }
                try await knowledge.addEdge(from: from, to: to, skillID: skillID)
                edges += 1
            }
        }
        say("seeded \(concepts.count) concepts and \(edges) prerequisite edges")

        try await generateItems(skillID: skillID, knowledge: knowledge,
                                itemRepository: itemRepository, database: database,
                                catalogue: catalogue, clock: clock,
                                promptsDirectory: promptsDirectory,
                                itemsPerConcept: itemsPerConcept)
    }

    /// Fills the pool through the real capability, so a failure here is a failure the app
    /// would have had.
    private static func generateItems(skillID: Int64, knowledge: KnowledgeRepository,
                                      itemRepository: ItemRepository, database: AppDatabase,
                                      catalogue: ModelCatalogue, clock: any Clock,
                                      promptsDirectory: URL,
                                      itemsPerConcept: Int) async throws {
        let quota = QuotaLedger(database: database, clock: clock)
        let health = HealthCache(clock: clock)
        let dispatcher = ProviderDispatcher(
            router: ModelRouter(catalogue: catalogue, quota: quota, health: health),
            quota: quota, health: health,
            cache: ResponseCache(database: database, clock: clock),
            factory: LiveProviderFactory(), database: database, clock: clock)
        let generator = SessionItemGenerator(
            dispatcher: dispatcher,
            prompts: PromptRegistry(bundledDirectory: promptsDirectory))

        let (graph, masteries) = try await knowledge.graph(forSkill: skillID)

        // **Ask the planner rather than guessing.** A hand-picked warm-up list was wrong on
        // the first try: with no placement yet the frontier is only the graph's *roots*, so
        // a plan for this skill is Arrays and Strings plus Linked Lists — and the list named
        // Hash Tables, Two Pointers, and Sorting, none of which the first session touches.
        // Two minutes a batch is too expensive to spend on the wrong concept.
        let planner = SessionPlanner()
        var wanted: [Int64: Int] = [:]
        for _ in 0..<sessionsToWarm {
            let plan = planner.plan(.init(
                skillID: skillID, availableMinutes: 25, graph: graph, masteries: masteries,
                recentConcepts: Array(wanted.keys), now: clock.now))
            for item in plan.segments.flatMap(\.items) {
                wanted[item.conceptID, default: 0] += 1
            }
        }
        let targets = wanted.keys.sorted().compactMap { graph.concepts[$0] }
        say("planner wants \(targets.count) concept(s): "
            + targets.map(\.name).joined(separator: ", "))

        for (index, concept) in targets.enumerated() {
            let already = try await itemRepository.availableCount(conceptID: concept.id,
                                                                  skillID: skillID)
            let want = max(wanted[concept.id] ?? itemsPerConcept, itemsPerConcept)
            guard already < want else {
                say("[\(index + 1)/\(targets.count)] \(concept.name): \(already) already, skipping")
                continue
            }
            let started = Date()
            do {
                let avoid = try await itemRepository.existingPrompts(conceptID: concept.id)
                let result = try await generator.generate(
                    skillID: skillID, skillName: "Data Structures & Algorithms",
                    concept: concept, targetRating: 1150,
                    count: itemsPerConcept, nonce: avoid.count, avoidPrompts: avoid,
                    context: RoutingContext())
                let inserted = try await itemRepository.insert(result.drafts)
                let elapsed = Int(Date().timeIntervalSince(started))
                say("""
                    [\(index + 1)/\(targets.count)] \(concept.name): \
                    \(inserted.count) stored, \(result.rejected.count) rejected, \(elapsed)s
                    """)
                for reason in result.rejected { say("      rejected: \(reason)") }
            } catch {
                // One concept's batch failing must not take the rest down — that is the
                // behaviour the app has too.
                say("""
                    [\(index + 1)/\(targets.count)] \(concept.name): FAILED — \
                    \(String(describing: error))
                    """)
            }
        }

        let total = try await database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item") ?? 0
        }
        say("pool now holds \(total) item(s)")
    }

    enum SeedError: Error { case noDomains }
}
