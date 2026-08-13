import Foundation
import AIKit
import LearningCore

// The eval for `generate_concept_graph`.
//
// Scored on **edges, not names**. The M3 dogfooding run (`docs/17 § R3`) produced eighteen
// plausible-looking concepts and five prerequisite edges, and everything downstream — the
// ordering, the propagation, the unlocking, the bottleneck analysis — runs on the edges. A
// grader that checked whether the concept names looked sensible would have scored that
// generation highly and taught us nothing.

struct GraphCase: Decodable {
    let id: String
    let skill: String
    let goal: String
    let targetCount: Int
    /// Pairs that are uncontroversially ordered: the first must be understood before the
    /// second. Deliberately obvious ones — the eval measures whether the model gets the
    /// *direction* of things nobody disputes, not whether it shares our taste in curricula.
    let orderedPairs: [[String]]

    enum CodingKeys: String, CodingKey {
        case id, skill, goal
        case targetCount = "target_count"
        case orderedPairs = "ordered_pairs"
    }
}

struct GraphScore {
    var conceptCount = 0
    var edgeCount = 0
    /// Concepts touched by at least one prerequisite edge.
    var connectedConcepts = 0
    var pairsCorrect = 0
    var pairsInverted = 0
    var pairsAbsent = 0
    var pairsUnmatched = 0
    var repairs = 0
    var failures = 0
    var latencies: [Int] = []
    var invertedExamples: [String] = []
    /// Per-run density, so the report can show the spread rather than hiding it in a mean.
    var densities: [Double] = []

    /// Prerequisite edges per concept. A connected DAG over N nodes needs at least N−1, so
    /// anything below ~0.9 describes a list with a few arrows drawn on it.
    var density: Double {
        conceptCount == 0 ? 0 : Double(edgeCount) / Double(conceptCount)
    }
    var connectivity: Double {
        conceptCount == 0 ? 0 : Double(connectedConcepts) / Double(conceptCount)
    }
    /// Of the reference pairs the model actually represented, how many point the right way.
    var directionAccuracy: Double {
        let judged = pairsCorrect + pairsInverted
        return judged == 0 ? 0 : Double(pairsCorrect) / Double(judged)
    }
    /// Reference pairs both of whose concepts appeared and which the graph connects at all.
    var pairCoverage: Double {
        let total = pairsCorrect + pairsInverted + pairsAbsent + pairsUnmatched
        return total == 0 ? 0 : Double(pairsCorrect + pairsInverted) / Double(total)
    }
    var p50Latency: Int { latencies.isEmpty ? 0 : latencies.sorted()[latencies.count / 2] }
}

/// Loose match from a reference term to a generated concept.
///
/// Reference terms are short and generic ("actor", "binary search"); generated names are
/// longer and specific ("actor isolation in practice"). Containment plus a similarity
/// fallback covers both without hand-maintaining synonym lists.
private func match(_ term: String, in concepts: [String]) -> String? {
    let key = ConceptGraphNormalizer.key(term)
    if let exact = concepts.first(where: { ConceptGraphNormalizer.key($0) == key }) {
        return exact
    }
    // Prefer the shortest containing name: "actor" should match "actors" over
    // "actor isolation and reference types".
    let containing = concepts
        .filter { ConceptGraphNormalizer.key($0).contains(key) }
        .sorted { $0.count < $1.count }
    if let first = containing.first { return first }

    return concepts.first {
        ConceptGraphNormalizer.similarity(ConceptGraphNormalizer.key($0), key) >= 0.85
    }
}

func runGraphEval(root: URL, models: [String], ollamaURL: URL,
                  templateID: String, repeats: Int) async -> Never {
    let casesURL = root.appending(path: "Evals/generate_concept_graph/cases.jsonl")
    guard let raw = try? String(contentsOf: casesURL, encoding: .utf8) else {
        FileHandle.standardError.write(Data("no cases at \(casesURL.path)\n".utf8))
        exit(2)
    }
    let decoder = JSONDecoder()
    let cases: [GraphCase] = raw.split(separator: "\n")
        .compactMap { try? decoder.decode(GraphCase.self, from: Data($0.utf8)) }
    guard !cases.isEmpty else {
        FileHandle.standardError.write(Data("no usable cases parsed\n".utf8))
        exit(2)
    }

    let registry = PromptRegistry(bundledDirectory: root.appending(path: "prompts/capabilities"))
    let provider = OllamaProvider(baseURL: ollamaURL)
    let validator = OutputValidator()
    let normalizer = ConceptGraphNormalizer()

    guard await provider.health().isReachable else {
        FileHandle.standardError.write(Data("Ollama unreachable at \(ollamaURL)\n".utf8))
        exit(3)
    }

    print("\u{1B}[1mgenerate_concept_graph\u{1B}[0m — \(cases.count) skills · template \(templateID)\n")

    var scores: [String: GraphScore] = [:]

    for model in models {
        var score = GraphScore()

        for testCase in cases {
          // Repeated deliberately. This model's output on this task varies enormously run
          // to run — density has landed anywhere from 0.28 to 2.83 on identical input — so a
          // single sample measures the dice, not the model. Three separate conclusions were
          // drawn from n=1 before this flag existed; all three were wrong.
          for attempt in 1...max(repeats, 1) {
            do {
                let prompt = try await registry.render(templateID, values: [
                    "skill_name": testCase.skill,
                    "goal": testCase.goal,
                    "depth": "practical working depth",
                    "target_count": "\(testCase.targetCount)",
                    "existing_concepts": "(nothing yet)",
                ])

                let start = ContinuousClock.now
                let response = try await provider.complete(CompletionRequest(
                    model: model, messages: [.init(role: .user, content: prompt.text)],
                    maxOutputTokens: 8192, temperature: 0.2, timeout: 300))
                score.latencies.append(Int((ContinuousClock.now - start).inMilliseconds))

                let payload = try validator.decode(GraphPayload.self, from: response.text)
                let draft = normalizer.normalize(
                    concepts: payload.concepts.map {
                        .init(name: $0.name, summary: $0.summary,
                              difficulty: DifficultyBand(rawValue: $0.difficulty?.lowercased() ?? "")
                                  ?? .medium,
                              estimatedMinutes: $0.estMinutes ?? 30)
                    },
                    edges: (payload.edges ?? []).map {
                        .init(from: $0.from, to: $0.to,
                              kind: EdgeKind(rawValue: $0.kind?.lowercased() ?? "") ?? .prerequisite,
                              weight: $0.weight ?? 1.0)
                    })

                // Build a real graph so reachability, not just direct edges, decides
                // direction — "A before B" is satisfied by any path from A to B.
                let names = draft.concepts.map(\.name)
                let ids = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, Int64($0)) })
                let graph = ConceptGraph(
                    concepts: names.compactMap { name in
                        ids[name].map { Concept(id: $0, uuid: ConceptGraphDraft.scratchUUID,
                                                skillID: 0, name: name) }
                    },
                    edges: draft.edges.compactMap { edge in
                        guard let from = ids[edge.from], let to = ids[edge.to] else { return nil }
                        return ConceptEdge(fromID: from, toID: to, kind: edge.kind,
                                           weight: edge.weight)
                    })

                let prerequisiteEdges = draft.edges.filter { $0.kind.constrainsOrder }
                var touched: Set<String> = []
                for edge in prerequisiteEdges { touched.insert(edge.from); touched.insert(edge.to) }

                score.conceptCount += names.count
                score.edgeCount += prerequisiteEdges.count
                score.connectedConcepts += touched.count
                score.repairs += draft.repairs.count
                score.densities.append(names.isEmpty ? 0
                                       : Double(prerequisiteEdges.count) / Double(names.count))

                var correct = 0, inverted = 0, absent = 0, unmatched = 0
                var unmatchedTerms: [String] = []
                for pair in testCase.orderedPairs where pair.count == 2 {
                    guard let earlier = match(pair[0], in: names),
                          let later = match(pair[1], in: names),
                          earlier != later,
                          let earlierID = ids[earlier], let laterID = ids[later] else {
                        unmatched += 1
                        // Reported, because an unmatched pair is ambiguous: either the model
                        // didn't produce the concept, or the reference term is worded in a
                        // way this eval can't recognise. Silently counting it as a miss would
                        // make the eval set's own vocabulary look like model failure.
                        unmatchedTerms.append(
                            pair.filter { match($0, in: names) == nil }.joined(separator: "/"))
                        continue
                    }
                    let forward = graph.downstream(of: earlierID).contains { $0.id == laterID }
                    let backward = graph.downstream(of: laterID).contains { $0.id == earlierID }

                    if forward, !backward { correct += 1 }
                    else if backward, !forward {
                        inverted += 1
                        score.invertedExamples.append(
                            "\(testCase.id): “\(later)” → “\(earlier)” (should be the other way)")
                    } else { absent += 1 }
                }
                score.pairsCorrect += correct
                score.pairsInverted += inverted
                score.pairsAbsent += absent
                score.pairsUnmatched += unmatched

                let density = names.isEmpty ? 0 : Double(prerequisiteEdges.count) / Double(names.count)
                print(String(format: "  %@ %@: %d concepts, %d edges (%.2f/concept) · "
                             + "pairs %d✓ %d↔ %d— %d?",
                             density >= 0.9 ? "✓" : "✗",
                             repeats > 1 ? "\(testCase.id) #\(attempt)" : testCase.id,
                             names.count,
                             prerequisiteEdges.count, density, correct, inverted, absent, unmatched))
                if !unmatchedTerms.isEmpty {
                    print("      never produced: \(unmatchedTerms.joined(separator: ", "))")
                }
                print("      concepts: \(names.joined(separator: ", "))")

            } catch {
                score.failures += 1
                print("  ! \(testCase.id) #\(attempt): \(error)")
            }
          }
        }
        scores[model] = score
        print("")
    }

    // MARK: - Report

    print("\u{1B}[1mmodel                    density (min–max)  connected  direction  coverage   p50\u{1B}[0m")
    for model in models {
        guard let score = scores[model] else { continue }
        let spread = score.densities.isEmpty ? "" :
            String(format: " (%.2f–%.2f)", score.densities.min()!, score.densities.max()!)
        print("\(model.padding(toLength: 23, withPad: " ", startingAt: 0))  "
              + String(format: "%6.2f%@  %8.0f%%  %8.0f%%  %7.0f%%  %5dms",
                       score.density, spread.padding(toLength: 14, withPad: " ", startingAt: 0),
                       score.connectivity * 100,
                       score.directionAccuracy * 100, score.pairCoverage * 100,
                       score.p50Latency))
        if score.failures > 0 {
            print("  \(score.failures) of \(score.densities.count + score.failures) runs "
                  + "produced unusable output")
        }
    }
    print("")

    for model in models {
        guard let score = scores[model], !score.invertedExamples.isEmpty else { continue }
        print("inverted edges (\(model)):")
        for example in score.invertedExamples.prefix(8) { print("  \(example)") }
        print("")
    }

    // Three numbers, and **coverage leads** — which is not where this eval started.
    //
    // coverage 0.60 — the fraction of uncontroversial reference pairs the graph actually
    // represents. This turned out to be the stable, damning signal: across every run and
    // both prompt versions it sat at 15–25%, because the model omits the core of the topic
    // (DSA with no dynamic programming, BFS, DFS, or shortest paths; Swift concurrency with
    // no structured concurrency, cancellation, Sendable, or data races). A graph missing
    // half its subject cannot be rescued by any amount of edge density.
    //
    // density 0.90 — a connected DAG over N concepts needs at least N−1 prerequisite edges.
    // Reported as a range because it swings from 0.28 to 2.83 on identical input, which
    // makes any single-sample reading of it worthless.
    //
    // direction 0.90 — an inverted edge is worse than a missing one: it is acyclic, so cycle
    // repair cannot catch it, and it schedules a capstone before its prerequisite.
    let bestCoverage = scores.values.map(\.pairCoverage).max() ?? 0
    let bestDensity = scores.values.map(\.density).max() ?? 0
    let bestDirection = scores.values.map(\.directionAccuracy).max() ?? 0

    let summary = String(format: "coverage %.0f%% · density %.2f · direction %.0f%%",
                         bestCoverage * 100, bestDensity, bestDirection * 100)

    if bestCoverage >= 0.60 && bestDensity >= 0.90 && bestDirection >= 0.90 {
        print("\u{1B}[32m✓ \(summary) — usable graphs at this tier\u{1B}[0m")
    } else {
        print("\u{1B}[33m⚠ \(summary) — below the bar for a graph worth planning against\u{1B}[0m")
        if bestCoverage < 0.60 {
            print("  Coverage is the binding one: the model is leaving out concepts a")
            print("  practitioner would call essential, which no prompt has yet fixed.")
        }
        print("  generate_concept_graph runs once per skill and everything downstream depends")
        print("  on it. This is the capability to spend free-tier T2 quota on.")
    }
    exit(0)
}

struct GraphPayload: Decodable {
    struct Concept: Decodable {
        let name: String
        let summary: String?
        let difficulty: String?
        let estMinutes: Int?
        enum CodingKeys: String, CodingKey {
            case name, summary, difficulty
            case estMinutes = "est_minutes"
        }
    }
    struct Edge: Decodable {
        let from: String
        let to: String
        let kind: String?
        let weight: Double?
    }
    let concepts: [Concept]
    let edges: [Edge]?
}
