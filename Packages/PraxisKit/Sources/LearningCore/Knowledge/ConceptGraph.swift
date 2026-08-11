import Foundation

/// The prerequisite DAG for one skill.
///
/// Built once and queried many times, so adjacency is materialised up front rather than
/// recomputed per call. Every method here is pure and synchronous — this is the piece the
/// session planner, the bottleneck analyser, and the roadmap generator all lean on, and it
/// has to be cheap enough to call inside a tight loop.
public struct ConceptGraph: Sendable {
    public let concepts: [Int64: Concept]
    public let edges: [ConceptEdge]

    /// prerequisite → things it unlocks
    private let outgoing: [Int64: [ConceptEdge]]
    /// thing → its prerequisites
    private let incoming: [Int64: [ConceptEdge]]

    public init(concepts: [Concept], edges: [ConceptEdge]) {
        self.concepts = Dictionary(uniqueKeysWithValues: concepts.map { ($0.id, $0) })

        // Drop edges pointing at concepts that aren't in this graph. The journal and the
        // graph can legitimately disagree after a deletion, and a dangling edge should
        // degrade a query rather than crash one.
        let valid = Set(self.concepts.keys)
        self.edges = edges.filter { valid.contains($0.fromID) && valid.contains($0.toID) }

        self.outgoing = Dictionary(grouping: self.edges, by: \.fromID)
        self.incoming = Dictionary(grouping: self.edges, by: \.toID)
    }

    public var count: Int { concepts.count }
    public var isEmpty: Bool { concepts.isEmpty }
    public subscript(id: Int64) -> Concept? { concepts[id] }

    // MARK: - Ordering

    public enum GraphError: Error, Equatable {
        case cycleDetected([Int64])
    }

    /// Kahn's algorithm over prerequisite edges only.
    ///
    /// Ties are broken by concept id so the order is stable across runs — an unstable
    /// ordering would make roadmaps shuffle for no reason between launches.
    public func topologicalOrder() throws -> [Int64] {
        var indegree: [Int64: Int] = [:]
        for id in concepts.keys { indegree[id] = 0 }
        for edge in edges where edge.kind.constrainsOrder {
            indegree[edge.toID, default: 0] += 1
        }

        var ready = indegree.filter { $0.value == 0 }.keys.sorted()
        var order: [Int64] = []
        order.reserveCapacity(concepts.count)

        while !ready.isEmpty {
            let id = ready.removeFirst()
            order.append(id)

            var unlocked: [Int64] = []
            for edge in outgoing[id] ?? [] where edge.kind.constrainsOrder {
                indegree[edge.toID]! -= 1
                if indegree[edge.toID] == 0 { unlocked.append(edge.toID) }
            }
            // Keep `ready` sorted so the result is deterministic.
            ready.append(contentsOf: unlocked)
            ready.sort()
        }

        guard order.count == concepts.count else {
            throw GraphError.cycleDetected(indegree.filter { $0.value > 0 }.keys.sorted())
        }
        return order
    }

    /// Topological depth: 0 for concepts with no prerequisites, otherwise one more than the
    /// deepest prerequisite. Drives the grouped display in the skill overview (S03).
    public func depths() -> [Int64: Int] {
        guard let order = try? topologicalOrder() else { return [:] }
        var depth: [Int64: Int] = [:]
        for id in order {
            let prereqDepths = (incoming[id] ?? [])
                .filter { $0.kind.constrainsOrder }
                .compactMap { depth[$0.fromID] }
            depth[id] = (prereqDepths.max() ?? -1) + 1
        }
        return depth
    }

    // MARK: - Cycles

    /// Edges that must be removed to make the graph acyclic, lowest weight first.
    ///
    /// A generated graph regularly contains a cycle or two; the fix is to break the weakest
    /// link and *report it*, not to reject the whole graph (`FR-KNW-05`).
    public func cyclicEdges() -> [ConceptEdge] {
        var remaining = edges.filter { $0.kind.constrainsOrder }
        var removed: [ConceptEdge] = []

        // Repeatedly find a cycle and drop its weakest edge until none remain. Graphs here
        // are small (tens to low hundreds of nodes), so clarity beats asymptotics.
        while let cycle = findCycle(in: remaining) {
            guard let weakest = cycle.min(by: { ($0.weight, $0.fromID) < ($1.weight, $1.fromID) })
            else { break }
            removed.append(weakest)
            remaining.removeAll { $0 == weakest }
        }
        return removed
    }

    public var hasCycle: Bool { findCycle(in: edges.filter { $0.kind.constrainsOrder }) != nil }

    /// Returns the edges forming one cycle, or nil. Iterative DFS with an explicit stack —
    /// recursion would risk the stack on a pathological generated graph.
    private func findCycle(in edgeSet: [ConceptEdge]) -> [ConceptEdge]? {
        let adjacency = Dictionary(grouping: edgeSet, by: \.fromID)

        var state: [Int64: Int] = [:]        // 0 unvisited, 1 in progress, 2 done
        var pathEdges: [ConceptEdge] = []

        for start in concepts.keys.sorted() where state[start] ?? 0 == 0 {
            var stack: [(node: Int64, next: Int)] = [(start, 0)]
            state[start] = 1

            while let frame = stack.last {
                let candidates = adjacency[frame.node] ?? []
                if frame.next < candidates.count {
                    stack[stack.count - 1].next += 1
                    let edge = candidates[frame.next]

                    switch state[edge.toID] ?? 0 {
                    case 0:
                        state[edge.toID] = 1
                        pathEdges.append(edge)
                        stack.append((edge.toID, 0))
                    case 1:
                        // Back edge: the cycle is the path suffix starting at edge.toID.
                        var cycle = pathEdges
                        if let entry = cycle.firstIndex(where: { $0.toID == edge.toID }) {
                            cycle = Array(cycle[entry...])
                        }
                        return cycle + [edge]
                    default:
                        break
                    }
                } else {
                    state[frame.node] = 2
                    stack.removeLast()
                    if !pathEdges.isEmpty { pathEdges.removeLast() }
                }
            }
        }
        return nil
    }

    // MARK: - Traversal

    /// Concepts that must be understood first.
    public func prerequisites(of id: Int64, transitive: Bool = false) -> [Int64] {
        guard transitive else {
            return (incoming[id] ?? []).filter { $0.kind.constrainsOrder }
                .map(\.fromID).sorted()
        }
        var seen: Set<Int64> = []
        var queue = (incoming[id] ?? []).filter { $0.kind.constrainsOrder }.map(\.fromID)
        while let next = queue.popLast() {
            guard seen.insert(next).inserted else { continue }
            queue += (incoming[next] ?? []).filter { $0.kind.constrainsOrder }.map(\.fromID)
        }
        return seen.sorted()
    }

    /// Everything this concept unlocks, with hop distance. BFS, so distance is the shortest
    /// path — which is what the bottleneck weighting wants.
    public func downstream(of id: Int64, maxDepth: Int = .max) -> [(id: Int64, distance: Int)] {
        var distance: [Int64: Int] = [id: 0]
        var queue: [Int64] = [id]
        var index = 0

        while index < queue.count {
            let current = queue[index]; index += 1
            let step = distance[current]! + 1
            guard step <= maxDepth else { continue }

            for edge in (outgoing[current] ?? []) where edge.kind.constrainsOrder {
                if distance[edge.toID] == nil {
                    distance[edge.toID] = step
                    queue.append(edge.toID)
                }
            }
        }

        distance.removeValue(forKey: id)
        return distance.map { (id: $0.key, distance: $0.value) }
            .sorted { ($0.distance, $0.id) < ($1.distance, $1.id) }
    }

    /// True when every prerequisite is mastered to `threshold`.
    ///
    /// Advisory only. The user can always study anything — the app just tells them it
    /// expects them to bounce (S03).
    public func isUnlocked(_ id: Int64, masteries: [Int64: Mastery], threshold: Double = 40) -> Bool {
        prerequisites(of: id).allSatisfy { prerequisite in
            // A concept marked "known" satisfies whatever it gates, by definition.
            if concepts[prerequisite]?.userState == .known { return true }
            return (masteries[prerequisite]?.score ?? 0) >= threshold
        }
    }

    /// Prerequisites that are not yet met — what the lock badge shows on hover.
    public func blockers(for id: Int64, masteries: [Int64: Mastery],
                         threshold: Double = 40) -> [Int64] {
        prerequisites(of: id).filter { prerequisite in
            if concepts[prerequisite]?.userState == .known { return false }
            return (masteries[prerequisite]?.score ?? 0) < threshold
        }
    }

    /// Concepts with no unmet prerequisites and less than full mastery — the legitimate
    /// candidates for study right now.
    public func frontier(masteries: [Int64: Mastery], threshold: Double = 40) -> [Int64] {
        concepts.values
            .filter(\.isSchedulable)
            .filter { (masteries[$0.id]?.score ?? 0) < 100 }
            .filter { isUnlocked($0.id, masteries: masteries, threshold: threshold) }
            .map(\.id)
            .sorted()
    }
}
