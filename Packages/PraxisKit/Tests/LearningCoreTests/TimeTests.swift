import Testing
import Foundation
@testable import LearningCore

@Suite("Time")
struct TimeTests {

    @Test("TestClock only moves when told to")
    func testClockIsDeterministic() {
        let clock = TestClock()
        let start = clock.now

        #expect(clock.now == start)          // does not drift between reads

        clock.advance(days: 30)
        #expect(clock.now.timeIntervalSince(start) == 30 * 86_400)
    }

    @Test("Timestamp round-trips through Date within a millisecond")
    func timestampRoundTrip() {
        let date = Date(timeIntervalSince1970: 1_767_225_600.123)
        let ts = Timestamp(date)
        #expect(abs(ts.date.timeIntervalSince(date)) < 0.001)
    }

    @Test("Timestamp stores milliseconds, not seconds")
    func timestampIsMillis() {
        // Guards against the classic silent bug: seconds where millis were expected reads as
        // 1970 and every interval calculation is off by 1000x.
        let ts = Timestamp(Date(timeIntervalSince1970: 1_767_225_600))
        #expect(ts.millis == 1_767_225_600_000)
    }

    @Test("DateKey encodes the local calendar day as yyyymmdd")
    func dateKeyFormat() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let key = DateKey(Date(timeIntervalSince1970: 1_767_225_600), calendar: cal)
        #expect(key.value == 20_260_101)
    }

    @Test("DateKey follows the user's calendar, not UTC")
    func dateKeyIsLocal() {
        // 2026-01-01T00:30:00Z is still 31 December in New York. "Did I study today" is a
        // question about the user's day.
        let instant = Date(timeIntervalSince1970: 1_767_227_400)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        var ny = Calendar(identifier: .gregorian)
        ny.timeZone = TimeZone(identifier: "America/New_York")!

        #expect(DateKey(instant, calendar: utc).value == 20_260_101)
        #expect(DateKey(instant, calendar: ny).value  == 20_251_231)
    }
}

@Suite("Redacted")
struct RedactedTests {

    @Test("A secret never renders itself")
    func neverRenders() {
        let key = Redacted("fake-token-for-tests-abcd1234efgh")
        #expect("\(key)" == "••••••••")
        #expect(String(describing: key) == "••••••••")
        #expect(!"\(key)".contains("fake-token"))
        #expect(key.reveal() == "fake-token-for-tests-abcd1234efgh")
    }

    @Test("Suffix hint shows which key without showing the key")
    func suffixHint() {
        #expect(Redacted("fake-token-for-tests-abcd1234efgh").suffixHint == "••••efgh")
        #expect(Redacted("abc").suffixHint == "••••")
    }
}

@Suite("JSONValue")
struct JSONValueTests {

    @Test("Round-trips through Codable")
    func roundTrip() throws {
        let value: JSONValue = .object([
            "correct": .bool(true),
            "latency_ms": .int(1420),
            "score": .double(0.75),
            "tags": .array([.string("bfs"), .string("graphs")]),
            "note": .null,
        ])

        let data = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(decoded == value)
    }

    @Test("Integers decode as int, not double")
    func integersStayIntegers() throws {
        // Event payloads are read by tooling years from now; 1420 must not come back as
        // 1420.0 and start failing integer comparisons.
        let decoded = try JSONDecoder().decode(JSONValue.self, from: Data("1420".utf8))
        #expect(decoded == .int(1420))
        #expect(decoded.intValue == 1420)
    }
}
