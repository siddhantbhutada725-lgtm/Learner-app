import Foundation
import LearningCore
import Persistence
import FeatureSkills
import OSLog

/// Loads the knowledge structure for the UI and keeps the derived screen models cached.
///
/// The feature targets are pure — they take a model and render it. This is where the async
/// loading and the caching live, so nothing is ever computed inside a view `body`.
@MainActor
@Observable
public final class KnowledgeStore {
    private let repository: KnowledgeRepository
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "knowledge")

    public private(set) var domains: [Domain] = []
    public private(set) var skills: [Skill] = []
    public private(set) var overviews: [Int64: SkillOverviewModel] = [:]
    public private(set) var isLoading = false
    public private(set) var lastError: String?

    public init(repository: KnowledgeRepository) {
        self.repository = repository
    }

    public func loadAll() async {
        isLoading = true
        defer { isLoading = false }
        do {
            async let domains = repository.domains()
            async let skills = repository.skills()
            self.domains = try await domains
            self.skills = try await skills
            lastError = nil
        } catch {
            logger.error("load failed: \(String(describing: error))")
            lastError = String(describing: error)
        }
    }

    /// Loads (or reloads) one skill's overview.
    public func loadOverview(skillID: Int64) async {
        guard let skill = skills.first(where: { $0.id == skillID }) else { return }
        do {
            let (graph, masteries) = try await repository.graph(forSkill: skillID)
            overviews[skillID] = SkillOverviewModel(skill: skill, graph: graph,
                                                    masteries: masteries)
            lastError = nil
        } catch {
            logger.error("overview \(skillID) failed: \(String(describing: error))")
            lastError = String(describing: error)
        }
    }

    public func overview(for skillID: Int64) -> SkillOverviewModel? { overviews[skillID] }

    /// Finds which loaded skill owns a concept, so the router can open it from anywhere.
    public func detail(for conceptID: Int64) -> ConceptDetailModel? {
        for overview in overviews.values where overview.graph[conceptID] != nil {
            return try? ConceptDetailModel(conceptID: conceptID, graph: overview.graph,
                                           masteries: overview.masteries)
        }
        return nil
    }

    public func skill(owning conceptID: Int64) -> Int64? {
        overviews.values.first { $0.graph[conceptID] != nil }?.skill.id
    }

    // MARK: - Mutations

    public func createSkill(domainID: Int64, name: String) async {
        do {
            try await repository.createSkill(domainID: domainID, name: name)
            await loadAll()
        } catch {
            lastError = String(describing: error)
        }
    }

    public func createConcept(skillID: Int64, name: String) async {
        do {
            try await repository.createConcept(skillID: skillID, name: name)
            await loadOverview(skillID: skillID)
        } catch {
            lastError = String(describing: error)
        }
    }

    public func addPrerequisite(from: Int64, to: Int64, skillID: Int64) async {
        do {
            try await repository.addEdge(from: from, to: to, skillID: skillID)
            await loadOverview(skillID: skillID)
        } catch KnowledgeRepository.Failure.wouldCreateCycle {
            // Reported rather than repaired: someone drawing this by hand wants to be told
            // it's circular, not to have a different edge silently removed.
            lastError = "That would make the prerequisites circular."
        } catch {
            lastError = String(describing: error)
        }
    }

    public func setUserState(_ state: ConceptUserState, conceptID: Int64,
                             name: String, skillID: Int64) async {
        do {
            try await repository.setUserState(state, conceptID: conceptID, name: name)
            await loadOverview(skillID: skillID)
        } catch {
            lastError = String(describing: error)
        }
    }

    public func deleteConcept(id: Int64, name: String, skillID: Int64) async {
        do {
            try await repository.deleteConcept(id: id, name: name)
            await loadOverview(skillID: skillID)
        } catch {
            lastError = String(describing: error)
        }
    }

    /// Called after an undo or redo — the whole knowledge view may have changed.
    public func refreshAll() async {
        await loadAll()
        for id in overviews.keys { await loadOverview(skillID: id) }
    }
}
