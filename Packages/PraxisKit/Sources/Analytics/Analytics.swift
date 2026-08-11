import Foundation

/// Event-to-rollup projections, metric definitions, small-sample guards, chart preparation.
///
/// Landing in **M8**. Everything here is a *projection* — rebuildable from the `event`
/// journal and never authoritative (ADR-009).
public enum Analytics {
    public static let plannedMilestone = "M8"
}
