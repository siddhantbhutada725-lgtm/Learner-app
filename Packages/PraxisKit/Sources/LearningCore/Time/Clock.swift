import Foundation

/// The only source of time in the app.
///
/// `LearningCore` contains no calls to `Date()`. Every scheduler, decay function, streak
/// calculation, and TTL takes time from an injected clock, which is what makes "what does
/// the review queue look like 90 days from now" a test rather than a guess.
public protocol Clock: Sendable {
    var now: Date { get }
    var calendar: Calendar { get }
}

public struct SystemClock: Clock {
    public let calendar: Calendar

    public init(calendar: Calendar = .autoupdatingCurrent) {
        self.calendar = calendar
    }

    public var now: Date { Date() }
}

/// A clock that only moves when told to. Every time-dependent test uses this.
public final class TestClock: Clock, @unchecked Sendable {
    // @unchecked: `_now` is guarded by `lock`. Tests are the only caller and the surface is
    // two properties, so a lock is cheaper than making the whole type an actor and forcing
    // every pure synchronous algorithm under test to become async.
    private let lock = NSLock()
    private var _now: Date

    public let calendar: Calendar

    public init(now: Date = Date(timeIntervalSince1970: 1_767_225_600), // 2026-01-01T00:00:00Z
                calendar: Calendar = Calendar(identifier: .gregorian)) {
        self._now = now
        var cal = calendar
        cal.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        self.calendar = cal
    }

    public var now: Date {
        lock.lock(); defer { lock.unlock() }
        return _now
    }

    public func advance(by interval: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        _now += interval
    }

    public func advance(days: Int) {
        advance(by: TimeInterval(days) * 86_400)
    }

    public func set(_ date: Date) {
        lock.lock(); defer { lock.unlock() }
        _now = date
    }
}
