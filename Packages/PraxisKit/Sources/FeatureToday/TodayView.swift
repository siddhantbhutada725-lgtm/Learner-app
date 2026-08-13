import SwiftUI
import LearningCore
import DesignSystem

/// S01 — the default screen. It answers exactly one question — *what do I do right now* —
/// and it must answer it in under two seconds with a single obvious action
/// (`docs/05-screens-and-wireframes.md` S01).
public struct TodayView: View {
    @Environment(\.router) private var router
    private let model: TodayScreenModel?
    private let onStart: (Int64, Int) -> Void
    private let onResume: (Int64) -> Void
    private let onSuggestion: (TodayScreenModel.Suggestion) -> Void

    @State private var showsWhy = false

    public init(model: TodayScreenModel? = nil,
                onStart: @escaping (Int64, Int) -> Void = { _, _ in },
                onResume: @escaping (Int64) -> Void = { _ in },
                onSuggestion: @escaping (TodayScreenModel.Suggestion) -> Void = { _ in }) {
        self.model = model
        self.onStart = onStart
        self.onResume = onResume
        self.onSuggestion = onSuggestion
    }

    public var body: some View {
        Group {
            if let model {
                loaded(model)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Token.Color_.background)
        .navigationTitle("Today")
    }

    private func loaded(_ model: TodayScreenModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Token.Space.xl) {
                HStack {
                    Text(model.dateLabel).font(.callout)
                        .foregroundStyle(Token.Color_.secondaryLabel)
                    Spacer()
                }

                if let banner = model.banner {
                    Label(banner, systemImage: "info.circle")
                        .font(.callout)
                        .padding(Token.Space.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Token.Color_.warningBackground,
                                    in: .rect(cornerRadius: Token.Radius.control))
                }

                switch model.state {
                case .firstRun:      firstRun
                case .resumable(let resume): resumeCard(resume)
                case .ready(let primary):    primaryCard(primary)
                case .allDone(let next):     allDone(next)
                }

                if !model.suggestions.isEmpty {
                    VStack(alignment: .leading, spacing: Token.Space.sm) {
                        Text("ALSO WORTH DOING").font(Token.Type_.sectionHeader)
                            .foregroundStyle(Token.Color_.secondaryLabel)
                        HStack(alignment: .top, spacing: Token.Space.md) {
                            ForEach(model.suggestions) { suggestion in
                                suggestionCard(suggestion)
                            }
                        }
                    }
                }

                weekSummary(model.week)
            }
            .padding(Token.Space.xl)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - The one action

    private func primaryCard(_ primary: TodayScreenModel.Primary) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.md) {
            HStack(alignment: .firstTextBaseline) {
                Label("Start today's session", systemImage: "play.fill")
                    .font(.title2.weight(.semibold))
                Spacer()
                Text("\(primary.minutes) min")
                    .font(.title3).monospacedDigit()
                    .foregroundStyle(Token.Color_.secondaryLabel)
            }

            Text("\(primary.headline) · \(primary.itemCount) items")
                .foregroundStyle(Token.Color_.secondaryLabel)

            Divider()

            // Always present, always expandable. The reason is part of the recommendation,
            // not a footnote to it.
            DisclosureGroup(isExpanded: $showsWhy) {
                Text(primary.why)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, Token.Space.xs)
            } label: {
                Label("Why this", systemImage: "info.circle").font(.callout)
            }

            Button("Start") { onStart(primary.skillID, primary.minutes) }
                .keyboardShortcut(.return, modifiers: [])
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .padding(Token.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Token.Color_.controlBackground,
                    in: .rect(cornerRadius: Token.Radius.card))
    }

    private func resumeCard(_ resume: TodayScreenModel.Resume) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.md) {
            Label("Pick up where you left off", systemImage: "arrow.uturn.forward")
                .font(.title2.weight(.semibold))
            Text("\(resume.skillName) · \(resume.itemsDone)/\(resume.itemsTotal) done · "
                 + "started \(resume.startedAgo)")
                .foregroundStyle(Token.Color_.secondaryLabel)
            // Never a threat, just a fact: the work is kept either way.
            Text("Closes itself \(resume.expiresIn) and keeps what you've done.")
                .font(.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)

            Button("Resume") { onResume(resume.sessionID) }
                .keyboardShortcut(.return, modifiers: [])
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .padding(Token.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Token.Color_.controlBackground,
                    in: .rect(cornerRadius: Token.Radius.card))
    }

    /// Celebratory, and it does **not** manufacture work.
    private func allDone(_ nextDue: String?) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            Label("Nothing due", systemImage: "checkmark.circle")
                .font(.title2.weight(.semibold))
            Text(nextDue.map { "Next up \($0)." }
                 ?? "You're clear. Adding a skill or extending a plan would give you more.")
                .foregroundStyle(Token.Color_.secondaryLabel)
        }
        .padding(Token.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Token.Color_.controlBackground,
                    in: .rect(cornerRadius: Token.Radius.card))
    }

    private var firstRun: some View {
        VStack(spacing: Token.Space.lg) {
            Image(systemName: "brain")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Token.Color_.secondaryLabel)
            Text("Add your first skill").font(Token.Type_.title)
            Text("Praxis will interview you to find your level, then build a plan around "
                 + "what's actually blocking you.")
                .font(.callout)
                .foregroundStyle(Token.Color_.secondaryLabel)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            Button("Add a skill") { router?.show(.newSkill) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
        .padding(Token.Space.xxl)
    }

    // MARK: - Secondary

    private func suggestionCard(_ suggestion: TodayScreenModel.Suggestion) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.xs) {
            Text(suggestion.title).font(.callout.weight(.medium))
            Text(suggestion.detail).font(.caption)
                .foregroundStyle(Token.Color_.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
            Button(suggestion.actionLabel) { onSuggestion(suggestion) }
                .buttonStyle(.link)
        }
        .padding(Token.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Token.Color_.controlBackground,
                    in: .rect(cornerRadius: Token.Radius.control))
    }

    private func weekSummary(_ week: TodayScreenModel.Week) -> some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            Text("THIS WEEK").font(Token.Type_.sectionHeader)
                .foregroundStyle(Token.Color_.secondaryLabel)
            HStack(spacing: Token.Space.xl) {
                Text(week.sessionsLabel).monospacedDigit()
                Text(week.focusLabel).monospacedDigit()
                Spacer()
            }
            .font(.callout)

            HStack(alignment: .bottom, spacing: Token.Space.xs) {
                ForEach(Array(week.dailyMinutes.enumerated()), id: \.offset) { _, minutes in
                    let peak = max(week.dailyMinutes.max() ?? 1, 1)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Token.Color_.mastery(Double(minutes) / Double(peak) * 100))
                        .frame(width: 24, height: max(CGFloat(minutes) / CGFloat(peak) * 32, 2))
                }
            }
            .frame(height: 34, alignment: .bottom)
        }
    }
}

// MARK: - Router injection

private struct RouterKey: EnvironmentKey {
    static let defaultValue: (any Router)? = nil
}

public extension EnvironmentValues {
    /// Features navigate through this and never import one another.
    var router: (any Router)? {
        get { self[RouterKey.self] }
        set { self[RouterKey.self] = newValue }
    }
}
