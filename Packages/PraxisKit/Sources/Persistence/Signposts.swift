import Foundation
import OSLog

/// Always-on instrumentation, near-zero cost when Instruments isn't attached.
///
/// Signposts exist so a regression can be attributed to a *phase* rather than to a feeling.
/// Launch is budgeted at 400 ms (`NFR-PRF-01`); without per-phase intervals, "launch got
/// slower" is unactionable.
public enum Signposts {
    public static let subsystem = "com.sidhant.praxis"

    public static let launch   = OSSignposter(subsystem: subsystem, category: "launch")
    public static let database = OSSignposter(subsystem: subsystem, category: "database")
    public static let ai       = OSSignposter(subsystem: subsystem, category: "ai")
    public static let ingest   = OSSignposter(subsystem: subsystem, category: "ingest")

    /// Logs any database access slower than the p95 budget of 10 ms (`NFR-PRF-08`).
    ///
    /// The point is to find slow queries during development rather than have them show up
    /// as unexplained scroll stutter six months later.
    public static func timed<T>(
        _ name: StaticString,
        threshold: Duration = .milliseconds(10),
        _ body: () throws -> T
    ) rethrows -> T {
        let state = database.beginInterval(name)
        let start = ContinuousClock.now
        defer {
            let elapsed = ContinuousClock.now - start
            database.endInterval(name, state)
            if elapsed > threshold {
                Logger(subsystem: subsystem, category: "database")
                    .warning("slow: \(name, privacy: .public) took \(elapsed.inMilliseconds) ms")
            }
        }
        return try body()
    }
}

public extension Duration {
    /// Named `inMilliseconds` rather than `milliseconds`: the latter collides with the
    /// standard static factory `Duration.milliseconds(_:)` and produces a genuinely
    /// baffling diagnostic at the call site.
    var inMilliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}
