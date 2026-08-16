import Foundation
import AIKit
import LearningCore
import Persistence

// Driven by Tools/run-evals — see docs/15 § 5.
//
// You cannot unit-test a language model. You can measure it against a fixed set of cases,
// track the score over time, and refuse to promote a change that regresses it. That is what
// makes routing decisions evidence-based rather than vibes-based, and under a zero-spend
// configuration a full sweep costs nothing but free-tier quota.

struct Case: Decodable {
    let id: String
    let expected: String
    let question: String
    let correctAnswer: String
    let theirAnswer: String
    let concept: String
    let latencySeconds: Int
    let medianSeconds: Int
    let confidence: Int

    enum CodingKeys: String, CodingKey {
        case id, expected, question, concept, confidence
        case correctAnswer = "correct_answer"
        case theirAnswer = "their_answer"
        case latencySeconds = "latency_seconds"
        case medianSeconds = "median_seconds"
    }

    var values: [String: String] {
        ["question": question, "correct_answer": correctAnswer, "their_answer": theirAnswer,
         "concept": concept, "latency_seconds": String(latencySeconds),
         "median_seconds": String(medianSeconds), "confidence": String(confidence)]
    }
}

struct Classification: Decodable {
    let category: String
    let summary: String
    let why: String?
}

struct ModelScore {
    var correct = 0
    var total = 0
    var schemaFailures = 0
    var latencies: [Int] = []
    var confusions: [(caseID: String, expected: String, got: String)] = []

    var accuracy: Double { total == 0 ? 0 : Double(correct) / Double(total) }
    var p50Latency: Int { latencies.isEmpty ? 0 : latencies.sorted()[latencies.count / 2] }
}

// MARK: - Arguments

let arguments = CommandLine.arguments
func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

let root = URL(filePath: option("--root") ?? FileManager.default.currentDirectoryPath)
let capability = option("--capability") ?? "classify_mistake"
let models = (option("--models") ?? "llama3.2:1b").split(separator: ",").map(String.init)
let ollamaURL = URL(string: option("--ollama") ?? "http://localhost:11434")!
/// Which prompt file to measure. Defaults to the capability's own, but naming another lets
/// a candidate revision be scored against the shipped one before it replaces it — which is
/// the point of prompts being versioned files rather than literals (ADR-018).
let templateID = option("--prompt") ?? capability

// Items are not scored like classifications either: the failure mode is seven questions
// that are individually correct and collectively one question.
if capability == "generate_session_items" {
    await runItemsEval(root: root, models: models, ollamaURL: ollamaURL,
                       templateID: templateID,
                       repeats: Int(option("--repeat") ?? "1") ?? 1)
}

// Graphs are not scored like classifications: the answer is a structure, not a label.
if capability == "generate_concept_graph" {
    await runGraphEval(root: root, models: models, ollamaURL: ollamaURL,
                       templateID: templateID,
                       repeats: Int(option("--repeat") ?? "1") ?? 1)
}

// MARK: - Load

let casesURL = root.appending(path: "Evals/\(capability)/cases.jsonl")
guard let raw = try? String(contentsOf: casesURL, encoding: .utf8) else {
    FileHandle.standardError.write(Data("no cases at \(casesURL.path)\n".utf8))
    exit(2)
}

let decoder = JSONDecoder()
let cases: [Case] = raw.split(separator: "\n")
    .compactMap { try? decoder.decode(Case.self, from: Data($0.utf8)) }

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

print("\u{1B}[1m\(capability)\u{1B}[0m — \(cases.count) cases\n")

// MARK: - Run

var scores: [String: ModelScore] = [:]

for model in models {
    var score = ModelScore()

    for testCase in cases {
        score.total += 1
        do {
            let prompt = try await registry.render(capability, values: testCase.values)
            let start = ContinuousClock.now
            let response = try await provider.complete(CompletionRequest(
                model: model,
                messages: [.init(role: .user, content: prompt.text)],
                maxOutputTokens: 200, temperature: 0, timeout: 90))
            score.latencies.append(Int((ContinuousClock.now - start).inMilliseconds))

            // Mechanical assertions are preferred over judged ones wherever possible:
            // free, deterministic, and they cannot themselves be wrong (docs/15 § 5).
            let classification = try validator.decode(Classification.self, from: response.text)
            let got = classification.category.trimmingCharacters(in: .whitespaces).lowercased()

            if got == testCase.expected {
                score.correct += 1
                print("  ✓ \(testCase.id)")
            } else {
                score.confusions.append((testCase.id, testCase.expected, got))
                print("  ✗ \(testCase.id): expected \(testCase.expected), got \(got)")
            }
        } catch {
            score.schemaFailures += 1
            print("  ! \(testCase.id): \(error)")
        }
    }
    scores[model] = score
    print("")
}

// MARK: - Report

print("\u{1B}[1mmodel                     accuracy   schema   p50\u{1B}[0m")
for model in models {
    guard let score = scores[model] else { continue }
    let name = model.padding(toLength: 24, withPad: " ", startingAt: 0)
    let accuracy = String(format: "%5.0f%%", score.accuracy * 100)
    let schema = "\(score.total - score.schemaFailures)/\(score.total)"
    print("\(name)  \(accuracy)    \(schema.padding(toLength: 7, withPad: " ", startingAt: 0))  \(score.p50Latency)ms")
}

// The gate: docs/09 § 7 sets 0.80 macro agreement before a model is trusted for this
// capability. Below it, classification moves up a tier rather than being believed.
let threshold = 0.80
let best = scores.values.map(\.accuracy).max() ?? 0

print("")
if let confusions = scores[models[0]]?.confusions, !confusions.isEmpty {
    print("confusions (\(models[0])):")
    for confusion in confusions {
        print("  \(confusion.expected) → \(confusion.got)   [\(confusion.caseID)]")
    }
    print("")
}

if best >= threshold {
    print("\u{1B}[32m✓ best \(String(format: "%.0f%%", best * 100)) ≥ \(Int(threshold * 100))% — T1 is trusted for \(capability)\u{1B}[0m")
    exit(0)
} else {
    print("\u{1B}[33m⚠ best \(String(format: "%.0f%%", best * 100)) < \(Int(threshold * 100))% — \(capability) should not run at T1 on these models\u{1B}[0m")
    print("  Options: a larger local model, spend free-tier quota on it, or accept the heuristic fallback.")
    // Not a build failure: a weak model is information, not a broken repo.
    exit(0)
}
