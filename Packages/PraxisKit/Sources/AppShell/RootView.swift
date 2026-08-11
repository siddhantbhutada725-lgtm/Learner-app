import SwiftUI
import LearningCore
import DesignSystem
import FeatureToday
import FeatureSkills
import FeatureSettings

/// The window. A standard three-column split view; session mode will take the window over
/// entirely in M4 (`docs/05-screens-and-wireframes.md §1`).
public struct RootView: View {
    @Bindable private var router: AppRouter
    private let environment: AppEnvironment

    public init(environment: AppEnvironment) {
        self.environment = environment
        self.router = environment.router
    }

    public var body: some View {
        NavigationSplitView {
            Sidebar(router: router, knowledge: environment.knowledge)
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 260)
        } detail: {
            NavigationStack(path: $router.path) {
                detail(for: router.selection)
                    .navigationDestination(for: Destination.self) { detail(for: $0) }
            }
        }
        .environment(\.router, router)
        .environment(environment)
        .task {
            // After first frame, never during launch — the budget is 400 ms to interactive.
            await environment.runLaunchChecks()
            await environment.knowledge.loadAll()
        }
        .sheet(isPresented: showRecovery) {
            if let report = environment.launchReport {
                RecoveryView(
                    report: report,
                    onContinue: { environment.acknowledgeLaunchReport() },
                    onRestore: { environment.router.show(.diagnostics) }
                )
            }
        }
    }

    /// The recovery sheet appears only when something actually needs attention. A clean
    /// launch must never interrupt.
    private var showRecovery: Binding<Bool> {
        Binding(
            get: { environment.launchReport.map { !$0.isHealthy } ?? false },
            set: { if !$0 { environment.acknowledgeLaunchReport() } }
        )
    }

    @ViewBuilder
    private func detail(for destination: Destination) -> some View {
        switch destination {
        case .today:
            TodayView(hasSkills: !environment.knowledge.skills.isEmpty)

        case .skill(let id):
            if let model = environment.knowledge.overview(for: id) {
                SkillOverviewView(model: model) { environment.router.show(.concept($0)) }
            } else {
                ProgressView()
                    .task { await environment.knowledge.loadOverview(skillID: id) }
            }

        case .settings:
            if let screen = environment.ai.screen {
                AIModelsView(screen: screen) { environment.ai.setLocalOnlyMode($0) }
            } else {
                ProgressView().task { await environment.ai.refresh() }
            }

        case .concept(let id):
            if let model = environment.knowledge.detail(for: id) {
                ConceptDetailView(model: model) { environment.router.show(.concept($0)) }
            } else {
                ContentUnavailableView("Concept not found", systemImage: "questionmark.circle")
            }

        default:
            ContentUnavailableView(
                "Not built yet",
                systemImage: "hammer",
                description: Text("This screen arrives in a later milestone.")
            )
        }
    }
}

private struct Sidebar: View {
    @Bindable var router: AppRouter
    let knowledge: KnowledgeStore

    var body: some View {
        List(selection: $router.selection) {
            Section {
                Label("Today", systemImage: "circle.fill").tag(Destination.today)
                Label("Review", systemImage: "arrow.trianglehead.clockwise").tag(Destination.review)
                Label("Mistakes", systemImage: "exclamationmark.triangle").tag(Destination.mistakes)
            }

            Section("Skills") {
                if knowledge.skills.isEmpty {
                    Text("No skills yet")
                        .font(.callout)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                } else {
                    ForEach(knowledge.skills) { skill in
                        Label(skill.name, systemImage: "point.3.connected.trianglepath.dotted")
                            .tag(Destination.skill(skill.id))
                    }
                }
            }

            Section {
                Label("Library", systemImage: "books.vertical").tag(Destination.library)
                Label("Insights", systemImage: "chart.xyaxis.line").tag(Destination.insights)
                Label("Settings", systemImage: "gearshape")
                    .tag(Destination.settings(.aiModels))
            }
        }
        .safeAreaInset(edge: .bottom) {
            // The quota meter is pinned permanently: under a zero-spend configuration the
            // thing that runs out is free-tier requests, and a limit you can't see is a
            // limit that surprises you mid-session. Live in M2.
            HStack(spacing: Token.Space.xs) {
                Image(systemName: "bolt.horizontal")
                Text("local ∞")
                Spacer()
            }
            .font(.caption)
            .foregroundStyle(Token.Color_.secondaryLabel)
            .padding(.horizontal, Token.Space.md)
            .padding(.vertical, Token.Space.sm)
        }
        .onChange(of: router.selection) { _, selection in
            // Load a skill's graph when it is actually selected, not for every skill on
            // launch — the sidebar only needs names.
            if case .skill(let id) = selection {
                Task { await knowledge.loadOverview(skillID: id) }
            }
        }
    }
}
