import Foundation
import LearningCore

/// The two structural refusals, in one place.
///
/// Both live here rather than at call sites for the same reason: a rule enforced at ten
/// call sites is a rule that the eleventh forgets. `ProviderDispatcher` runs this on every
/// outbound request, so there is no code path — including code written a year from now by
/// someone who has never read `docs/14-security.md` — that can send private data off the
/// machine or spend a cent.
///
/// Pure and synchronous, so both refusals are exhaustively testable without a network, a
/// database, or a model.
public struct DispatchGate: Sendable {

    public init() {}

    /// Throws if this dispatch must not happen. Returns normally if it may.
    ///
    /// Order matters: privacy is checked before cost, because a private-data violation is
    /// irreversible and a cost violation is merely expensive.
    public func authorize(model: ModelDescriptor, context: RoutingContext) throws {
        // 1. Private data, and anything at all in local-only mode, never leaves the device.
        if context.mustStayLocal && !model.isLocal {
            throw RoutingFailure.privateDataNoLocalModel
        }

        // 2. Zero spend. Not "prefer cheap" — structurally unreachable (ADR-021).
        if !model.isFree {
            throw RoutingFailure.paidModelBlocked(model: model.modelID)
        }

        // 3. A remote model with no network is not a candidate.
        if !model.isLocal && !context.isOnline {
            throw RoutingFailure.offline
        }
    }

    /// Non-throwing form, for filtering candidate lists.
    public func permits(model: ModelDescriptor, context: RoutingContext) -> Bool {
        do { try authorize(model: model, context: context); return true }
        catch { return false }
    }

    /// What actually left the machine, for the egress log.
    ///
    /// Local models record an empty set: nothing crossed a boundary, and the log should say
    /// so plainly rather than listing classes that never moved (`NFR-SEC-05`).
    public func egressClasses(model: ModelDescriptor, context: RoutingContext) -> Set<DataClass> {
        model.isLocal ? [] : context.dataClasses
    }
}
