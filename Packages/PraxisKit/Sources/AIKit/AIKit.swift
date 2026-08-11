import Foundation

/// Capabilities, prompt registry, model router, provider adapters, durable job queue,
/// quota ledger, output validation, eval runner.
///
/// Landing in **M2**. Two gates in this module are load-bearing and must live in the
/// transport layer, not at call sites: the `$0.00` spend gate (ADR-021) and the
/// private-data egress gate (`docs/14-security.md §4`).
public enum AIKit {
    public static let plannedMilestone = "M2"
}
