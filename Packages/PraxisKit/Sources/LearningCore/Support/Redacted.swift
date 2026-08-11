import Foundation

/// Wraps a secret so that interpolating it into a log statement is harmless.
///
/// API keys live in the Keychain and must never reach `OSLog`, a file, the database, or a
/// backup. This type makes the common accident — string interpolation near a log line —
/// impossible rather than merely discouraged. See `docs/14-security.md §2`.
public struct Redacted<Wrapped: Sendable>: Sendable, CustomStringConvertible,
                                           CustomDebugStringConvertible {
    private let wrapped: Wrapped

    public init(_ wrapped: Wrapped) { self.wrapped = wrapped }

    /// The only way out. Named to be obvious in review and greppable in CI.
    public func reveal() -> Wrapped { wrapped }

    public var description: String { "••••••••" }
    public var debugDescription: String { "Redacted<\(Wrapped.self)>(••••••••)" }
}

public extension Redacted where Wrapped == String {
    /// Last four characters, for UI that needs to show *which* key is configured.
    var suffixHint: String {
        let s = wrapped
        guard s.count > 4 else { return "••••" }
        return "••••" + String(s.suffix(4))
    }
}
