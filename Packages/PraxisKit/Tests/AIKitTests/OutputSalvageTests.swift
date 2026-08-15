import Testing
import Foundation
@testable import AIKit

/// Local repair of the JSON syntax slips a small local model actually makes.
///
/// Every malformed case here is **real output from `qwen3:8b`**, not invented. The pattern
/// that motivated the whole thing — a stray `,"` closing an options array — appeared in two
/// separate batches, and the model-side repair pass could not fix it: given its own bad
/// output and a complaint, it returned near-identical text (1,639 tokens, then 1,638) with
/// the same defect, at three minutes a round trip.
///
/// The risk with any tolerant parser is that it silently accepts something meaning
/// *something else*, so the negative cases matter as much as the positive ones.
@Suite("Output salvage")
struct OutputSalvageTests {

    private let validator = OutputValidator()

    @Test("A stray quote before a closing bracket is repaired")
    func strayQuoteBeforeCloser() throws {
        let malformed = """
        {"items":[{"kind":"mcq","prompt":"Q","options":[{"body":"a"},{"body":"b"},"],"correct":0}]}
        """
        let data = try validator.extractJSON(from: malformed)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let items = try #require(object?["items"] as? [[String: Any]])
        #expect(items.count == 1)
        #expect((items[0]["options"] as? [[String: Any]])?.count == 2)
        #expect(items[0]["correct"] as? Int == 0)
    }

    @Test("A trailing comma before a closer is repaired")
    func trailingComma() throws {
        for malformed in [#"{"a":[1,2,3,]}"#, #"{"a":1,}"#, #"{"a":[{"b":2},]}"#,
                          "{\"a\":[1,2,\n  ]}"] {
            let data = try validator.extractJSON(from: malformed)
            #expect((try? JSONSerialization.jsonObject(with: data)) != nil,
                    "failed to salvage \(malformed)")
        }
    }

    /// The case a regex would break. `"hello,"` legitimately ends in a comma inside the
    /// string, and the closer follows immediately — textually identical to the defect.
    @Test("A comma inside a string value is not touched")
    func commaInsideStringSurvives() throws {
        let valid = #"{"a":"hello,","b":["x,","y,"]}"#
        let data = try validator.extractJSON(from: valid)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["a"] as? String == "hello,")
        #expect((object?["b"] as? [String])?.first == "x,")
        #expect(OutputValidator.salvaged(valid) == nil, "salvage rewrote already-valid JSON")
    }

    @Test("Valid JSON is never rewritten")
    func validIsUntouched() {
        for valid in [#"{"a":1}"#, #"[1,2,3]"#, #"{"a":"}"}"#, #"{"a":"[,]"}"#,
                      #"{"a":"an escaped \" quote,"}"#] {
            #expect(OutputValidator.salvaged(valid) == nil, "salvage rewrote \(valid)")
        }
    }

    /// Genuinely truncated output must still fail. Salvage is for syntax slips, not for
    /// inventing the half of a batch that never arrived — a partial batch that parses is
    /// worse than one that fails, because nothing downstream would know.
    @Test("Truncated output is not salvaged into something wrong")
    func truncationStillFails() {
        let truncated = #"{"items":[{"kind":"mcq","prompt":"Q","options":[{"body":"a"#
        #expect(throws: OutputValidator.Failure.self) {
            _ = try validator.extractJSON(from: truncated)
        }
    }

    /// The full 5,855-character batch that failed in the first measured run, byte for byte.
    @Test("The real malformed batch parses after salvage")
    func realBatchIsRecovered() throws {
        let url = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .appending(path: "Fixtures/malformed-items-qwen3-8b.json")
        let text = try String(contentsOf: url, encoding: .utf8)

        // It must genuinely be broken, or this proves nothing.
        #expect((try? JSONSerialization.jsonObject(with: Data(text.utf8))) == nil,
                "the fixture is valid JSON — it is no longer testing salvage")

        let data = try validator.extractJSON(from: text)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let items = try #require(object?["items"] as? [[String: Any]])
        #expect(items.count >= 3)
        for item in items {
            #expect((item["options"] as? [[String: Any]])?.count == 4,
                    "an item lost or gained options in salvage")
        }
    }
}
