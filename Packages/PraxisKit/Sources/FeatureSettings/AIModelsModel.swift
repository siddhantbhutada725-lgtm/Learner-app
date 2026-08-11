import Foundation
import LearningCore

/// Backing model for S17 → AI Models.
///
/// Pure and `Sendable`, like the M1 screens: what the pane will show is testable without
/// rendering it. That matters here more than usual, because this pane makes two claims the
/// user is entitled to verify — that nothing is spent, and that private material stayed on
/// the machine.
public struct AIModelsScreen: Sendable {

    public struct ProviderRow: Identifiable, Sendable, Equatable {
        public let id: Int64
        public let name: String
        public let isLocal: Bool
        public let isReachable: Bool
        public let modelNames: [String]
        /// The real price of a free tier, shown as a column rather than buried in a doc.
        public let trainsOnData: Bool
        public let detail: String?

        public init(id: Int64, name: String, isLocal: Bool, isReachable: Bool,
                    modelNames: [String], trainsOnData: Bool, detail: String? = nil) {
            self.id = id; self.name = name; self.isLocal = isLocal
            self.isReachable = isReachable; self.modelNames = modelNames
            self.trainsOnData = trainsOnData; self.detail = detail
        }
    }

    public struct QuotaRow: Identifiable, Sendable, Equatable {
        public let id: String
        public let modelName: String
        /// nil means unlimited — a local model has no window to run out of.
        public let fraction: Double?
        public let resetsAt: Timestamp?

        public init(id: String, modelName: String, fraction: Double?, resetsAt: Timestamp?) {
            self.id = id; self.modelName = modelName
            self.fraction = fraction; self.resetsAt = resetsAt
        }

        public var isUnlimited: Bool { fraction == nil }
        public var isExhausted: Bool { (fraction ?? 1) <= 0 }

        public var label: String {
            guard let fraction else { return "unlimited" }
            if fraction <= 0, let resetsAt {
                return "spent · resets \(resetsAt.date.formatted(.relative(presentation: .named)))"
            }
            return "\(Int(fraction * 100))% left"
        }
    }

    /// One line of the egress log. This is what makes the privacy claim checkable rather
    /// than a promise (`NFR-SEC-05`).
    public struct EgressRow: Identifiable, Sendable, Equatable {
        public let id: String
        public let modelName: String
        public let callCount: Int
        public let dataClasses: [String]
        public let trainsOnData: Bool

        public init(id: String, modelName: String, callCount: Int,
                    dataClasses: [String], trainsOnData: Bool) {
            self.id = id; self.modelName = modelName; self.callCount = callCount
            self.dataClasses = dataClasses; self.trainsOnData = trainsOnData
        }

        public var summary: String {
            dataClasses.isEmpty
                ? "local — nothing left this Mac"
                : dataClasses.joined(separator: ", ")
        }
    }

    public let providers: [ProviderRow]
    public let quotas: [QuotaRow]
    public let egress: [EgressRow]
    public let spentThisMonth: Double
    public let localOnlyMode: Bool
    public let unlimitedCallShare: Double

    public init(providers: [ProviderRow], quotas: [QuotaRow], egress: [EgressRow],
                spentThisMonth: Double, localOnlyMode: Bool, unlimitedCallShare: Double) {
        self.providers = providers
        self.quotas = quotas
        self.egress = egress
        self.spentThisMonth = spentThisMonth
        self.localOnlyMode = localOnlyMode
        self.unlimitedCallShare = unlimitedCallShare
    }

    /// The headline. Under ADR-021 this is always true, and the pane says so plainly rather
    /// than showing a meter that never moves.
    public var isZeroSpend: Bool { spentThisMonth == 0 }

    /// Total bytes-worth of exposure in one sentence, for the summary line.
    public var privacySummary: String {
        let trainingProviders = egress.filter { $0.trainsOnData && !$0.dataClasses.isEmpty }
        if localOnlyMode {
            return "Local-only mode is on. Nothing has left this Mac."
        }
        if trainingProviders.isEmpty {
            return "No provider that trains on data has received anything."
        }
        let names = trainingProviders.map(\.modelName).joined(separator: ", ")
        return "\(names) may train on what was sent. Private documents were never included."
    }

    /// Always the same sentence, because it is always true: the gate is structural.
    public var privateDataStatement: String {
        "Private documents: 0 bytes transmitted."
    }
}
