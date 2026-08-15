import Foundation
import LearningCore
import OSLog

/// Turns model text into a validated value, or a specific reason it couldn't.
///
/// The pipeline is deliberately **parse → validate → one repair → escalate**, never
/// retry-until-it-works (`docs/09 § 6`). A loop that keeps asking burns free-tier quota on
/// a systematic failure and hides it; one repair attempt distinguishes a slip from a
/// contract the model cannot meet, and then the tier changes.
public struct OutputValidator: Sendable {

    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "contracts")

    public enum Failure: Error, Equatable {
        case notJSON(String)
        case schemaMismatch([String])
        case semantic(String)
    }

    public struct Outcome<Value: Sendable>: Sendable {
        public let value: Value
        /// True when the first attempt failed and a repair pass succeeded — tracked so a
        /// prompt that always needs repairing shows up as the prompt problem it is.
        public let neededRepair: Bool
    }

    public init() {}

    /// Extracts JSON from model output.
    ///
    /// Models wrap JSON in prose and fences no matter how firmly the prompt says otherwise,
    /// especially small local ones. Recovering it is cheaper and more honest than failing
    /// and re-asking.
    public func extractJSON(from text: String) throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if let data = trimmed.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) != nil {
            return data
        }

        // ```json … ``` or ``` … ```
        if let fenced = Self.fencedBlock(in: trimmed),
           let data = fenced.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) != nil {
            return data
        }

        // Fall back to the outermost balanced object or array.
        if let span = Self.outermostJSONSpan(in: trimmed),
           let data = String(trimmed[span]).data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) != nil {
            return data
        }

        // Last resort: repair the two syntax slips small models actually make, locally.
        //
        // Worth doing rather than asking the model again, because asking does not work:
        // `qwen3:8b` produced a batch closing every options array with a stray `,"`, and the
        // repair pass came back with near-identical output (1,639 tokens, then 1,638) and
        // failed the same way. Three minutes of local inference to regenerate the same bug.
        // These two repairs are unambiguous — a trailing comma and an unterminated string at
        // the very end are invalid JSON with exactly one sensible reading — and they cost
        // microseconds.
        for candidate in [trimmed, Self.outermostJSONSpan(in: trimmed).map { String(trimmed[$0]) }]
            .compactMap({ $0 }) {
            if let salvaged = Self.salvaged(candidate),
               let data = salvaged.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data)) != nil {
                logger.notice("recovered malformed JSON locally")
                return data
            }
        }

        throw Failure.notJSON(String(trimmed.prefix(200)))
    }

    /// Repairs a trailing comma before a closer, and an unterminated string at the end.
    ///
    /// Deliberately narrow. It does **not** try to be a tolerant JSON parser — that way lies
    /// silently accepting output that means something other than what the model wrote. Both
    /// repairs here are string-aware, so a comma inside a value like `"hello,"` is untouched,
    /// which a regex over the raw text would mangle.
    ///
    /// Returns `nil` when the text already parses, or when no repair made it parse.
    ///
    /// The shape is **attempt, then verify** rather than "detect, then fix". Detection was
    /// tried first and got the defect wrong: `,"]` looks like an unterminated string, but the
    /// quote does close — against the *next* one — so `["a"},"],"correct":0]` parses the
    /// `],` as a string value and only falls over further along. Trying a narrow repair and
    /// keeping it only if the whole document then parses is both simpler and safer, and it
    /// makes "never rewrites valid JSON" structural rather than something to remember.
    static func salvaged(_ text: String) -> String? {
        guard !Self.parses(text) else { return nil }

        var candidate = Self.withoutTrailingCommas(text)
        if Self.parses(candidate) { return candidate }

        // The observed defect: a `,` and a lone `"` where a closing bracket belonged, as if
        // the model began another element and abandoned it. Six of these in one batch.
        candidate = candidate.replacing(/,\s*"\s*(?=[\]}])/, with: "")
        if Self.parses(candidate) { return candidate }

        // Both, in the other order — the `,"` removal can expose a trailing comma.
        candidate = Self.withoutTrailingCommas(candidate)
        return Self.parses(candidate) ? candidate : nil
    }

    private static func parses(_ text: String) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil
    }

    /// Drops `,` immediately before `]` or `}`, respecting string context so a comma inside
    /// a value like `"hello,"` is left alone.
    private static func withoutTrailingCommas(_ text: String) -> String {
        var result: [Character] = []
        result.reserveCapacity(text.count)
        var inString = false
        var escaped = false

        for character in text {
            if escaped { escaped = false; result.append(character); continue }
            if inString {
                if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
                result.append(character)
                continue
            }
            if character == "\"" { inString = true; result.append(character); continue }

            if character == "]" || character == "}" {
                var trailing = result.count
                while trailing > 0, result[trailing - 1].isWhitespace { trailing -= 1 }
                if trailing > 0, result[trailing - 1] == "," {
                    result.removeSubrange((trailing - 1)..<result.count)
                }
            }
            result.append(character)
        }
        return String(result)
    }

    public func decode<Value: Decodable & Sendable>(
        _ type: Value.Type, from text: String
    ) throws -> Value {
        let data = try extractJSON(from: text)
        do {
            return try JSONDecoder().decode(Value.self, from: data)
        } catch let error as DecodingError {
            throw Failure.schemaMismatch([Self.describe(error)])
        }
    }

    /// Full pipeline. `repair` is given the validator's own error text so the model is told
    /// precisely what was wrong rather than asked to try again.
    public func validate<Value: Decodable & Sendable>(
        _ type: Value.Type,
        text: String,
        semanticCheck: (@Sendable (Value) throws -> Void)? = nil,
        repair: (@Sendable (String) async throws -> String)? = nil
    ) async throws -> Outcome<Value> {
        do {
            let value = try decode(type, from: text)
            try semanticCheck?(value)
            return Outcome(value: value, neededRepair: false)
        } catch {
            guard let repair else { throw error }

            let complaint = Self.complaint(for: error)
            let repaired = try await repair(complaint)
            let value = try decode(type, from: repaired)
            // The repair must satisfy the semantic checks too — otherwise "repaired" just
            // means "parsed", and a well-formed wrong answer is the failure that matters.
            try semanticCheck?(value)
            return Outcome(value: value, neededRepair: true)
        }
    }

    // MARK: - Helpers

    private static func complaint(for error: any Error) -> String {
        switch error {
        case Failure.notJSON(let sample):
            // Naming the two things that are actually wrong when this fires, rather than only
            // "no prose or fences". Measured: told just that, `qwen3:8b` returned the same
            // malformed batch a second time, because prose was never the problem — a stray
            // `,"` before a `]` was.
            """
            Your reply was not valid JSON. Return only the JSON object — no prose, no code \
            fences — and check that every array and object closes properly, with no trailing \
            comma and no stray quotation mark before a `]` or `}`. It began: \(sample)
            """
        case Failure.schemaMismatch(let problems):
            "Your JSON did not match the required shape: \(problems.joined(separator: "; ")). Return corrected JSON only."
        case Failure.semantic(let problem):
            "Your JSON parsed but was not usable: \(problem). Return corrected JSON only."
        default:
            "Your reply could not be used: \(error). Return corrected JSON only."
        }
    }

    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, _): "missing key '\(key.stringValue)'"
        case .typeMismatch(let type, let context):
            "wrong type at \(Self.path(context)): expected \(type)"
        case .valueNotFound(let type, let context):
            "null at \(Self.path(context)): expected \(type)"
        case .dataCorrupted(let context):
            "corrupted at \(Self.path(context)): \(context.debugDescription)"
        @unknown default: "unrecognised decoding failure"
        }
    }

    private static func path(_ context: DecodingError.Context) -> String {
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? "root" : path
    }

    private static func fencedBlock(in text: String) -> String? {
        guard let start = text.range(of: #"```(json)?\s*"#, options: .regularExpression)
        else { return nil }
        let rest = text[start.upperBound...]
        guard let end = rest.range(of: "```") else { return nil }
        return String(rest[..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Outermost balanced `{...}` or `[...]`, ignoring braces inside strings.
    private static func outermostJSONSpan(in text: String) -> Range<String.Index>? {
        guard let openIndex = text.firstIndex(where: { $0 == "{" || $0 == "[" }) else { return nil }
        let open = text[openIndex]
        let close: Character = open == "{" ? "}" : "]"

        var depth = 0
        var inString = false
        var escaped = false

        for index in text.indices[openIndex...] {
            let character = text[index]
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if character == "\"" { inString.toggle(); continue }
            guard !inString else { continue }

            if character == open { depth += 1 }
            else if character == close {
                depth -= 1
                if depth == 0 { return openIndex..<text.index(after: index) }
            }
        }
        return nil
    }
}
