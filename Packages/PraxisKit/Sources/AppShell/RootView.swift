import SwiftUI
import LearningCore
import DesignSystem
import FeatureToday
import FeatureSkills
import FeatureSettings
import FeatureDiagnostic
import FeaturePlan
import FeatureChat
import FeatureSession
import FeatureReview
import FeatureMistakes
import FeatureLearnerModel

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
        Group {
            // A session is a full-window takeover (docs/05 § S02): the sidebar and the
            // navigation chrome go away entirely rather than competing with it.
            if let session = environment.session.screen {
                sessionTakeover(session)
            } else {
                main
            }
        }
    }

    private func sessionTakeover(_ model: SessionScreenModel) -> some View {
        SessionView(
            model: model,
            onAnswer: { option, text in
                Task { await environment.session.answer(option: option, text: text) }
            },
            onRunCode: { source in Task { await environment.session.runCode(source) } },
            onSubmitCode: { source in Task { await environment.session.submitCode(source) } },
            onAdvance: { Task { await environment.session.advance() } },
            onHint: { Task { await environment.session.takeHint() } },
            onAdapt: { _ in },
            onDispute: { Task { await environment.session.dispute() } },
            onVerify: { isSound in
                Task { await environment.session.confirmItem(isSound: isSound) }
            },
            onApproveCard: { cardID, keep in
                Task {
                    await environment.session.approveCard(cardID, keep: keep)
                    await environment.review.refreshCounts()
                }
            },
            onExit: { Task { await leaveSession() } })
    }

    /// Leaving pauses the session, then refreshes what Today and the sidebar now show.
    private func leaveSession() async {
        await environment.session.exit()
        await environment.knowledge.loadAll()
        await environment.session.loadToday(skills: environment.knowledge.skills)
    }

    private var main: some View {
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
            TodayView(
                model: environment.session.today,
                onStart: { skillID, minutes in
                    let name = environment.knowledge.skills
                        .first { $0.id == skillID }?.name ?? ""
                    Task { await environment.session.start(skillID: skillID,
                                                           minutes: minutes,
                                                           skillName: name) }
                },
                onResume: { sessionID in
                    Task { await environment.session.resume(sessionID: sessionID,
                                                            skillName: "") }
                },
                onSuggestion: { _ in })
            .task { await environment.session.loadToday(
                skills: environment.knowledge.skills) }

        case .review:
            ReviewView(
                model: environment.review.screen
                    ?? ReviewScreenModel(stage: .loading,
                                         progress: .init(done: 0, total: 0, elapsed: 0)),
                onReveal: { environment.review.reveal() },
                onRate: { rating in Task { await environment.review.rate(rating) } },
                onExit: { environment.router.show(.today) })
            .task { await environment.review.start() }

        case .skill(let id):
            if let model = environment.knowledge.overview(for: id) {
                SkillOverviewView(model: model) { environment.router.show(.concept($0)) }
            } else {
                ProgressView()
                    .task { await environment.knowledge.loadOverview(skillID: id) }
            }

        case .settings:
            if let screen = environment.ai.screen {
                // The toggle's setter is `@Sendable` (SwiftUI's `Binding` requires it),
                // so the hop back onto the main actor is explicit rather than assumed.
                AIModelsView(screen: screen) { value in
                    Task { @MainActor in environment.ai.setLocalOnlyMode(value) }
                }
            } else {
                ProgressView().task { await environment.ai.refresh() }
            }

        case .concept(let id):
            if let model = environment.knowledge.detail(for: id) {
                ConceptDetailView(model: model) { environment.router.show(.concept($0)) }
            } else {
                ContentUnavailableView("Concept not found", systemImage: "questionmark.circle")
            }

        case .newSkill:
            NewSkillView(
                model: environment.planning.newSkill,
                onGenerate: { description, goal, domainID in
                    Task { await environment.planning.generateGraph(
                        description: description, goal: goal, domainID: domainID) }
                },
                onAccept: { included in
                    Task {
                        guard let skillID = await environment.planning
                            .acceptGraph(includedNames: included) else { return }
                        await environment.knowledge.loadAll()
                        environment.router.show(.diagnostic(skillID: skillID))
                    }
                },
                onCancel: { environment.router.show(.today) },
                onAuthorManually: {
                    Task {
                        guard let skillID = await environment.planning
                            .acceptGraph(includedNames: []) else { return }
                        await environment.knowledge.loadAll()
                        environment.router.show(.skill(skillID))
                    }
                })
            .task { environment.planning.prepareNewSkill(domains: environment.knowledge.domains) }

        case .diagnostic(let skillID):
            let name = environment.knowledge.skills.first { $0.id == skillID }?.name ?? ""
            if let model = environment.planning.diagnostic {
                DiagnosticView(
                    model: model,
                    onAnswer: { option, confidence in
                        Task { await environment.planning.answer(
                            option: option, confidence: confidence, skillName: name) }
                    },
                    onSkip: {
                        Task {
                            await environment.planning.abandonDiagnostic()
                            environment.router.show(.skill(skillID))
                        }
                    },
                    onAccept: {
                        Task {
                            await environment.planning.generateRoadmap(skillID: skillID,
                                                                       skillName: name)
                            await environment.knowledge.loadOverview(skillID: skillID)
                            environment.router.show(.plan(skillID: skillID))
                        }
                    },
                    onOverride: { environment.router.show(.concept($0)) })
            } else {
                ProgressView().task {
                    await environment.planning.startDiagnostic(skillID: skillID,
                                                               skillName: name)
                }
            }

        case .plan(let skillID):
            let name = environment.knowledge.skills.first { $0.id == skillID }?.name ?? ""
            if let model = environment.planning.plan {
                PlanView(
                    model: model,
                    onToggle: { item in
                        Task { await environment.planning.toggle(item: item, skillID: skillID,
                                                                 skillName: name) }
                    },
                    onOpenConcept: { environment.router.show(.concept($0)) },
                    onRegenerate: {
                        Task { await environment.planning.generateRoadmap(skillID: skillID,
                                                                          skillName: name) }
                    })
            } else {
                ProgressView().task {
                    await environment.planning.loadPlan(skillID: skillID, skillName: name)
                }
            }

        case .chat(let conversationID):
            ChatView(model: environment.chat.model(for: conversationID),
                     onSend: { text in Task { await environment.chat.send(text) } },
                     onClearContext: { environment.chat.clearContext() })

        case .mistakes:
            MistakesView(
                model: environment.mistakes.screen,
                onOpenPattern: { router.show(.mistakePattern($0)) },
                onRecategorise: { mistakeID, category in
                    Task { await environment.mistakes.recategorise(mistakeID: mistakeID,
                                                                   as: category) }
                },
                onDismiss: { mistakeID in
                    Task { await environment.mistakes.dismiss(mistakeID: mistakeID) }
                })
                .task { await environment.mistakes.load() }

        case .mistakePattern(let patternID):
            PatternDetailView(
                model: environment.mistakes.patternDetail,
                onRecategorise: { mistakeID, category in
                    Task {
                        await environment.mistakes.recategorise(mistakeID: mistakeID,
                                                                as: category)
                        await environment.mistakes.loadPattern(id: patternID)
                    }
                },
                onDismiss: { mistakeID in
                    Task {
                        await environment.mistakes.dismiss(mistakeID: mistakeID)
                        await environment.mistakes.loadPattern(id: patternID)
                    }
                })
                .task(id: patternID) { await environment.mistakes.loadPattern(id: patternID) }

        case .learnerModel:
            LearnerModelView(
                model: environment.learnerModel.screen,
                onPin: { traitID, pinned in
                    Task { await environment.learnerModel.setPinned(traitID: traitID, pinned) }
                },
                onForget: { traitID in
                    Task { await environment.learnerModel.forget(traitID: traitID) }
                })
                .task { await environment.learnerModel.load() }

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
                Button("New skill…", systemImage: "plus") { router.show(.newSkill) }
                    .buttonStyle(.plain)
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }

            Section {
                Label("Chat", systemImage: "bubble.left.and.text.bubble.right")
                    .tag(Destination.chat(conversation: nil))
            }

            Section {
                Label("Library", systemImage: "books.vertical").tag(Destination.library)
                Label("Insights", systemImage: "chart.xyaxis.line").tag(Destination.insights)
                Label("What I've learned about you", systemImage: "person.text.rectangle")
                    .tag(Destination.learnerModel)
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
