#!/usr/bin/env swift
import Foundation

// Enforces the dependency rule from docs/07-module-api.md §8.
//
// Architecture that isn't checked by tooling erodes. This runs in the build, so a
// Feature_A → Feature_B edge fails immediately rather than being discovered at month nine.

let packagePath = "Packages/PraxisKit"

/// Exact allowed dependencies per target. A target may depend on fewer, never on more.
let allowed: [String: Set<String>] = [
    "LearningCore": [],
    "Persistence":  ["LearningCore", "GRDB"],
    "AIKit":        ["LearningCore", "Persistence"],
    "Retrieval":    ["LearningCore", "Persistence"],
    "Ingestion":    ["LearningCore", "Persistence", "Retrieval"],
    "Analytics":    ["LearningCore", "Persistence"],
    // Deliberately no Persistence: the sandbox has no business reaching the database.
    "Execution":    ["LearningCore"],
    "DesignSystem": [],
    "TestSupport":  ["LearningCore", "Persistence"],
    // AIKit added for `harness seed`, which fills an item pool through the same generator
    // the app uses — a fake would prove nothing about whether generation works. Same
    // reasoning as `EvalRunner`, which has always needed it. Both are developer tools
    // outside the shipped app.
    "HarnessCLI":   ["LearningCore", "Persistence", "AIKit"],
    "EvalRunner":   ["LearningCore", "Persistence", "AIKit"],
    "AppShellTests": ["AppShell", "AIKit", "TestSupport"],
    "AppShell":     ["LearningCore", "Persistence", "AIKit", "Retrieval",
                     "Ingestion", "Analytics", "DesignSystem", "Execution"],  // + any Feature*

]

/// Every feature target may depend on exactly this, and never on another feature.
let featureAllowed: Set<String> = ["LearningCore", "DesignSystem"]

/// LearningCore is the domain: pure, deterministic, no I/O. Guarding its imports is what
/// keeps it testable and keeps pedagogy out of the infrastructure (ADR-015).
let learningCoreAllowedImports: Set<String> = ["Foundation"]

/// Symbols that make LearningCore non-deterministic. Time comes from an injected Clock.
let bannedInLearningCore = [
    (pattern: #"\bDate\(\)"#,          message: "use the injected Clock, not Date()"),
    (pattern: #"\.random\("#,          message: "use a seeded RNG, not .random()"),
    (pattern: #"\bUUID\(\)"#,          message: "IDs are assigned by Persistence, not the domain"),
]

var failures: [String] = []

// MARK: - Manifest

func dumpPackage() -> [String: Any] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = ["swift", "package", "--package-path", packagePath, "dump-package"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    try! p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0,
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        print("✗ could not read the package manifest")
        exit(1)
    }
    return json
}

let manifest = dumpPackage()
let targets = manifest["targets"] as? [[String: Any]] ?? []

for target in targets {
    guard let name = target["name"] as? String else { continue }
    guard (target["type"] as? String) != "test" else { continue }

    // Dependency names, whether declared byName or as a product.
    var deps: Set<String> = []
    for dep in target["dependencies"] as? [[String: Any]] ?? [] {
        if let byName = dep["byName"] as? [Any], let n = byName.first as? String {
            deps.insert(n)
        }
        if let product = dep["product"] as? [Any], let n = product.first as? String {
            deps.insert(n)
        }
    }

    let permitted: Set<String>
    if name.hasPrefix("Feature") {
        permitted = featureAllowed
    } else if name == "AppShell" {
        permitted = (allowed["AppShell"] ?? []).union(
            targets.compactMap { $0["name"] as? String }.filter { $0.hasPrefix("Feature") }
        )
    } else if let a = allowed[name] {
        permitted = a
    } else {
        failures.append("\(name): target is not listed in check-deps.swift — add it with its allowed dependencies")
        continue
    }

    for dep in deps.subtracting(permitted).sorted() {
        if name.hasPrefix("Feature") && dep.hasPrefix("Feature") {
            failures.append("\(name) → \(dep): feature targets must never import each other. Navigate through LearningCore's Router instead.")
        } else {
            failures.append("\(name) → \(dep): not permitted by the dependency rule (docs/07-module-api.md §8)")
        }
    }
}

// MARK: - LearningCore purity

let coreDir = "\(packagePath)/Sources/LearningCore"
if let files = FileManager.default.enumerator(atPath: coreDir) {
    for case let file as String in files where file.hasSuffix(".swift") {
        let path = "\(coreDir)/\(file)"
        guard let source = try? String(contentsOfFile: path, encoding: .utf8) else { continue }

        for (index, line) in source.components(separatedBy: .newlines).enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//") else { continue }

            if trimmed.hasPrefix("import ") {
                let module = String(trimmed.dropFirst(7))
                    .components(separatedBy: CharacterSet(charactersIn: " \t"))[0]
                if !learningCoreAllowedImports.contains(module) {
                    failures.append("\(file):\(index + 1): LearningCore imports \(module) — it may import only Foundation (ADR-015)")
                }
            }

            for rule in bannedInLearningCore
            where line.range(of: rule.pattern, options: .regularExpression) != nil {
                // TestClock is the one deliberate exception: it exists to remove Date() from
                // everything else, and its own default has to come from somewhere.
                guard !path.hasSuffix("Clock.swift") else { continue }
                failures.append("\(file):\(index + 1): \(rule.message)")
            }
        }
    }
}

// MARK: - Report

if failures.isEmpty {
    print("✓ dependency rule holds across \(targets.count) targets")
    exit(0)
} else {
    print("✗ \(failures.count) dependency violation(s):\n")
    for failure in failures { print("  \(failure)") }
    exit(1)
}
