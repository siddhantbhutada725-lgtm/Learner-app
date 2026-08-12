import Foundation

/// Where the app can navigate to.
///
/// Declared here, in the domain, so that feature targets can ask to go somewhere without
/// importing one another. `FeatureSession` can send you to a concept without knowing
/// `FeatureSkills` exists. This is the single structural constraint that keeps the app from
/// becoming a ball of mud — see `docs/03-architecture.md §3`.
public enum Destination: Hashable, Sendable {
    case today
    case skill(Int64)
    case concept(Int64)
    case session(Int64)
    /// S19. Creating a skill is a flow, not a sheet — it can take minutes and involves a
    /// generation the user reviews before anything is written.
    case newSkill
    /// S05. Placement for a skill that has concepts but no diagnostic yet.
    case diagnostic(skillID: Int64)
    /// S15. The 30-day plan for a skill's current roadmap.
    case plan(skillID: Int64)
    case review
    case mistakes
    case mistakePattern(Int64)
    case library
    case document(Int64)
    case insights
    case learnerModel
    case chat(conversation: Int64?)
    case settings(SettingsPane)
    case diagnostics
}

public enum SettingsPane: String, Hashable, Sendable, CaseIterable {
    case general, aiModels, learning, library, privacy, backup, diagnostics
}

/// Implemented by `AppShell`. Feature targets depend on this protocol, never on each other.
@MainActor
public protocol Router: Sendable {
    func show(_ destination: Destination)
}
