import Foundation
import AIKit
import LearningCore

// The eval for `generate_session_items`.
//
// **Scored on variety, not on whether the questions look right.** The first real batch this
// app generated was seven accurate, well-formed MCQs on Arrays — and seven stems beginning
// "Which of the following is a correct…", which is exactly what the prompt's VARIETY section
// forbids. A grader that checked structure would have scored that batch full marks.
//
// It also measures the thing that decides whether a pool can be deepened at all: a **top-up**
// batch, given the first batch's stems as `avoid`, and how many genuinely new questions come
// back. One observation put that at 1 in 7. One observation is what `docs/17 § R3` exists to
// warn about, so this runs it repeatedly and reports the spread.

struct ItemsCase: Decodable {
    let id: String
    let skill: String
    let concept: String
    let summary: String
    let targetRating: Double
    let count: Int

    enum CodingKeys: String, CodingKey {
        case id, skill, concept, summary, count
        case targetRating = "target_rating"
    }
}

struct ItemsScore {
    /// Batches that produced at least one usable item, over batches attempted.
    var batchesUsable = 0
    var batchesAttempted = 0
    /// Why the others failed. Kept apart because "the model wrote bad JSON" and "the machine
    /// did not answer in time" are different facts with different fixes, and a single
    /// "unusable" count cannot tell them apart — which is exactly how a slow machine gets
    /// recorded as a bad model.
    var transportFailures = 0
    var parseFailures = 0
    var emptyBatches = 0
    /// Items that survived the draft-building checks, over items the model returned.
    var itemsKept = 0
    var itemsReturned = 0
    /// Structurally sound: four options, exactly one key, every distractor with a rationale.
    var structurallySound = 0
    /// Distinct stem openings per batch, as a fraction of the batch's size. 1.0 means every
    /// question opened differently; 0.14 is seven questions opening the same way.
    var openingVariety: [Double] = []
    /// Highest content-word overlap between any two stems in a batch. High means two
    /// questions that are textually different and test the same thing.
    var peakSimilarity: [Double] = []
    /// New items from a top-up batch that was handed the previous stems as `avoid`.
    var topUpYield: [Double] = []
    var repairs = 0

    var parseRate: Double {
        batchesAttempted == 0 ? 0 : Double(batchesUsable) / Double(batchesAttempted)
    }
    var keepRate: Double {
        itemsReturned == 0 ? 0 : Double(itemsKept) / Double(itemsReturned)
    }
    var structuralRate: Double {
        itemsKept == 0 ? 0 : Double(structurallySound) / Double(itemsKept)
    }
}

/// Content words in a stem, for overlap. Stop words carry no signal about what is being
/// asked, and leaving them in makes every question look similar to every other.
private let stopWords: Set<String> = [
    "which", "of", "the", "following", "is", "a", "an", "correct", "true", "about", "for",
    "to", "in", "on", "what", "why", "how", "when", "does", "do", "and", "or", "that",
    "this", "it", "with", "at", "be", "are", "will", "can", "would", "using", "use",
]

private func contentWords(_ stem: String) -> Set<String> {
    Set(stem.lowercased()
        .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        .map(String.init)
        .filter { $0.count > 2 && !stopWords.contains($0) })
}

/// The first few words, normalised. "Which of the following is a correct way to…" and
/// "Which of the following is a correct reason to…" share an opening and are the failure
/// this measures.
private func opening(_ stem: String, words: Int = 6) -> String {
    stem.lowercased()
        .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        .prefix(words).joined(separator: " ")
}

private func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
    guard !a.isEmpty, !b.isEmpty else { return 0 }
    return Double(a.intersection(b).count) / Double(a.union(b).count)
}

func runItemsEval(root: URL, models: [String], ollamaURL: URL, templateID: String,
                  repeats: Int) async -> Never {
    // `print` block-buffers when stdout is a file, and this run takes half an hour. Without
    // this the output arrives only at exit, so a run that has stalled is indistinguishable
    // from one that is working — which cost an hour of staring at an empty file before it
    // turned out the job was stuck on a 4,096-token context window.
    setvbuf(stdout, nil, _IOLBF, 0)

    let casesURL = root.appending(path: "Evals/generate_session_items/cases.jsonl")
    guard let raw = try? String(contentsOf: casesURL, encoding: .utf8) else {
        FileHandle.standardError.write(Data("no cases at \(casesURL.path)\n".utf8))
        exit(2)
    }
    let decoder = JSONDecoder()
    let cases: [ItemsCase] = raw.split(separator: "\n")
        .compactMap { try? decoder.decode(ItemsCase.self, from: Data($0.utf8)) }
    guard !cases.isEmpty else {
        FileHandle.standardError.write(Data("no usable cases parsed\n".utf8))
        exit(2)
    }

    let registry = PromptRegistry(bundledDirectory: root.appending(path: "prompts/capabilities"))
    let validator = OutputValidator()
    let provider = OllamaProvider(baseURL: ollamaURL)
    guard await provider.health().isReachable else {
        FileHandle.standardError.write(Data("Ollama unreachable at \(ollamaURL)\n".utf8))
        exit(3)
    }

    print("\u{1B}[1mgenerate_session_items\u{1B}[0m — \(cases.count) concepts · "
        + "template \(templateID) · \(repeats) run(s) each\n")

    var scores: [String: ItemsScore] = [:]

    for model in models {
        var score = ItemsScore()

        for testCase in cases {
            for attempt in 1...repeats {
                // ── First batch ────────────────────────────────────────────────────────
                guard let first = await generateBatch(
                    testCase: testCase, avoid: [], model: model, provider: provider,
                    registry: registry, validator: validator, templateID: templateID,
                    score: &score)
                else {
                    print("  ! \(testCase.id) #\(attempt): batch unusable")
                    continue
                }

                let openings = Set(first.map { opening($0.stem) })
                let variety = Double(openings.count) / Double(max(first.count, 1))
                score.openingVariety.append(variety)

                let words = first.map { contentWords($0.stem) }
                var peak = 0.0
                for i in words.indices {
                    for j in (i + 1)..<words.count {
                        peak = max(peak, jaccard(words[i], words[j]))
                    }
                }
                score.peakSimilarity.append(peak)

                // ── Top-up, handed the first batch as `avoid` ──────────────────────────
                let stems = first.map(\.stem)
                if let second = await generateBatch(
                    testCase: testCase, avoid: stems, model: model, provider: provider,
                    registry: registry, validator: validator, templateID: templateID,
                    score: &score) {
                    let known = Set(stems.map { ConceptGraphNormalizer.key($0) })
                    let fresh = second.filter { !known.contains(ConceptGraphNormalizer.key($0.stem)) }
                    score.topUpYield.append(Double(fresh.count) / Double(max(second.count, 1)))
                }

                print(String(format: "  %@ #%d: %d items · openings %.0f%% distinct · "
                             + "peak overlap %.2f · top-up %@",
                             testCase.id, attempt, first.count, variety * 100, peak,
                             score.topUpYield.last.map {
                                 String(format: "%.0f%% new", $0 * 100)
                             } ?? "—"))
                if variety < 0.5 {
                    print("      openings: \(openings.sorted().prefix(3).joined(separator: " / "))")
                }
            }
        }
        scores[model] = score
        print("")
    }

    // MARK: - Summary

    print("\u{1B}[1mmodel                    parse  kept  structural  openings  overlap  top-up\u{1B}[0m")
    for model in models {
        guard let score = scores[model] else { continue }
        print("\(model.padding(toLength: 23, withPad: " ", startingAt: 0))  "
            + String(format: "%4.0f%%  %3.0f%%  %9.0f%%  %7.0f%%  %7.2f  %5.0f%%",
                     score.parseRate * 100, score.keepRate * 100,
                     score.structuralRate * 100,
                     mean(score.openingVariety) * 100, mean(score.peakSimilarity),
                     mean(score.topUpYield) * 100))
        if !score.openingVariety.isEmpty {
            print(String(format: "  openings ranged %.0f%%–%.0f%% across %d batches",
                         (score.openingVariety.min() ?? 0) * 100,
                         (score.openingVariety.max() ?? 0) * 100,
                         score.openingVariety.count))
        }
        if score.transportFailures + score.parseFailures + score.emptyBatches > 0 {
            print("  failures: \(score.transportFailures) transport · "
                + "\(score.parseFailures) unparseable · \(score.emptyBatches) empty "
                + "of \(score.batchesAttempted) batches")
        }
        if !score.topUpYield.isEmpty {
            print(String(format: "  top-up   ranged %.0f%%–%.0f%% new across %d batches",
                         (score.topUpYield.min() ?? 0) * 100,
                         (score.topUpYield.max() ?? 0) * 100, score.topUpYield.count))
        }
    }
    print("")

    // The bars. Structure has never been the problem; variety has.
    let best = models.compactMap { scores[$0] }
        .max { mean($0.openingVariety) < mean($1.openingVariety) }
    let variety = mean(best?.openingVariety ?? [])
    let topUp = mean(best?.topUpYield ?? [])

    if variety >= 0.8 {
        print("\u{1B}[32m✓ openings \(pct(variety)) distinct — the batch asks different questions\u{1B}[0m")
    } else {
        print("\u{1B}[33m⚠ openings only \(pct(variety)) distinct — the batch rephrases one question\u{1B}[0m")
        print("  The prompt's VARIETY section forbids this and is not being followed.")
    }
    if topUp >= 0.5 {
        print("\u{1B}[32m✓ top-up \(pct(topUp)) new — pool depth is bounded by how many batches you run\u{1B}[0m")
    } else {
        print("\u{1B}[33m⚠ top-up only \(pct(topUp)) new — `avoid` is not working at this tier\u{1B}[0m")
        print("  Pool depth per concept is bounded by the model's variety, not by effort.")
        print("  Widening a pool means more concepts, not more batches per concept.")
    }
    exit(0)
}

private func pct(_ value: Double) -> String { String(format: "%.0f%%", value * 100) }
private func mean(_ values: [Double]) -> Double {
    values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
}

private struct GeneratedStem {
    let stem: String
    let isSound: Bool
}

/// One batch, scored for structure on the way through.
private func generateBatch(testCase: ItemsCase, avoid: [String], model: String,
                           provider: OllamaProvider, registry: PromptRegistry,
                           validator: OutputValidator, templateID: String,
                           score: inout ItemsScore) async -> [GeneratedStem]? {
    score.batchesAttempted += 1
    guard let rendered = try? await registry.render(templateID, values: [
        "skill_name": testCase.skill,
        "concept_name": testCase.concept,
        "concept_summary": testCase.summary,
        "target_rating": "\(Int(testCase.targetRating))",
        "count": "\(testCase.count)",
        "avoid": avoid.isEmpty ? "(nothing yet)"
            : avoid.suffix(12).map { "- \($0)" }.joined(separator: "\n"),
        "recent_mistakes": "(nothing recorded yet)",
    ]) else { return nil }

    let started = Date()
    let response: CompletionResponse
    do {
        response = try await provider.complete(CompletionRequest(
            model: model, messages: [.init(role: .user, content: rendered.text)],
            maxOutputTokens: 4096, temperature: 0.5, timeout: 420))
    } catch {
        score.transportFailures += 1
        print(String(format: "      transport failure after %.0fs: %@",
                     Date().timeIntervalSince(started), String(describing: error)))
        return nil
    }

    let payload: OutputValidator.Outcome<ItemsPayload>
    do {
        payload = try await validator.validate(
            ItemsPayload.self, text: response.text,
            semanticCheck: { payload in
                guard !payload.items.isEmpty else {
                    throw OutputValidator.Failure.semantic("no items")
                }
            })
    } catch {
        if case OutputValidator.Failure.semantic = error { score.emptyBatches += 1 }
        else { score.parseFailures += 1 }
        print(String(format: "      unparseable after %.0fs (%d chars, %d tokens out): %@",
                     Date().timeIntervalSince(started), response.text.count,
                     response.usage.output, String(String(describing: error).prefix(90))))
        return nil
    }

    if payload.neededRepair { score.repairs += 1 }
    score.itemsReturned += payload.value.items.count

    var stems: [GeneratedStem] = []
    for item in payload.value.items {
        let stem = item.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stem.isEmpty else { continue }
        let options = item.options ?? []
        let sound = options.count == 4
            && item.correct.map { $0 >= 0 && $0 < options.count } == true
            && options.allSatisfy { !($0.rationale ?? "").isEmpty }
        score.itemsKept += 1
        if sound { score.structurallySound += 1 }
        stems.append(GeneratedStem(stem: stem, isSound: sound))
    }
    if !stems.isEmpty { score.batchesUsable += 1 }
    return stems.isEmpty ? nil : stems
}

struct ItemsPayload: Decodable {
    struct Option: Decodable {
        let body: String
        let rationale: String?
    }
    struct GeneratedItem: Decodable {
        let prompt: String
        let options: [Option]?
        let correct: Int?
    }
    let items: [GeneratedItem]
}
