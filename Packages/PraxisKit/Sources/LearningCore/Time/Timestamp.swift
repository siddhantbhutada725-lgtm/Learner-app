import Foundation

/// Unix epoch **milliseconds**, UTC. The storage representation for every time column.
///
/// Times are never stored as strings and never as local time — see
/// `docs/04-data-model.md §2`.
public struct Timestamp: Hashable, Comparable, Codable, Sendable {
    public var millis: Int64

    public init(millis: Int64) { self.millis = millis }

    public init(_ date: Date) {
        self.millis = Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    public var date: Date { Date(timeIntervalSince1970: Double(millis) / 1000) }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.millis < rhs.millis }

    public static func now(_ clock: some Clock) -> Timestamp { Timestamp(clock.now) }
}

/// A local calendar day as `yyyymmdd`, used as the key for daily rollups and plan days.
///
/// Deliberately calendar-local rather than UTC: "did I study today" is a question about the
/// user's day, not about UTC's.
public struct DateKey: Hashable, Comparable, Codable, Sendable {
    public var value: Int32

    public init(value: Int32) { self.value = value }

    public init(_ date: Date, calendar: Calendar) {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        self.value = Int32((c.year ?? 1970) * 10_000 + (c.month ?? 1) * 100 + (c.day ?? 1))
    }

    public init(_ clock: some Clock) {
        self.init(clock.now, calendar: clock.calendar)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.value < rhs.value }
}
