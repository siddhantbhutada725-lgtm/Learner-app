import SwiftUI
import LearningCore
import DesignSystem

/// The default screen. It answers exactly one question — *what do I do right now* — and it
/// must answer it in under two seconds with a single obvious action
/// (`docs/05-screens-and-wireframes.md` S01).
///
/// M0 ships the empty state only. The live session action lands in M4.
public struct TodayView: View {
    @Environment(\.router) private var router
    private let hasSkills: Bool

    public init(hasSkills: Bool = false) {
        self.hasSkills = hasSkills
    }

    public var body: some View {
        Group {
            if hasSkills {
                ContentUnavailableView(
                    "Nothing scheduled yet",
                    systemImage: "calendar",
                    description: Text("Sessions arrive in M4.")
                )
            } else {
                firstRun
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Token.Color_.background)
        .navigationTitle("Today")
    }

    /// Empty states always offer the next action, never just an illustration.
    private var firstRun: some View {
        VStack(spacing: Token.Space.lg) {
            Image(systemName: "brain")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Token.Color_.secondaryLabel)

            Text("Add your first skill")
                .font(Token.Type_.title)

            Text("Praxis will interview you to find your level, then build a plan around\nwhat's actually blocking you.")
                .font(.callout)
                .foregroundStyle(Token.Color_.secondaryLabel)
                .multilineTextAlignment(.center)

            Button("Add a skill") { router?.show(.settings(.general)) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(true)
                .help("Skill creation lands in M1")
        }
        .padding(Token.Space.xxl)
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
