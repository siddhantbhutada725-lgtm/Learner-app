import SwiftUI
import LearningCore
import DesignSystem
import FeatureToday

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
            Sidebar(router: router)
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 260)
        } detail: {
            NavigationStack(path: $router.path) {
                detail(for: router.selection)
            }
        }
        .environment(\.router, router)
        .environment(environment)
    }

    @ViewBuilder
    private func detail(for destination: Destination) -> some View {
        switch destination {
        case .today:
            TodayView()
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

    var body: some View {
        List(selection: $router.selection) {
            Section {
                Label("Today", systemImage: "circle.fill").tag(Destination.today)
                Label("Review", systemImage: "arrow.trianglehead.clockwise").tag(Destination.review)
                Label("Mistakes", systemImage: "exclamationmark.triangle").tag(Destination.mistakes)
            }

            Section("Skills") {
                Text("No skills yet")
                    .font(.callout)
                    .foregroundStyle(Token.Color_.secondaryLabel)
            }

            Section {
                Label("Library", systemImage: "books.vertical").tag(Destination.library)
                Label("Insights", systemImage: "chart.xyaxis.line").tag(Destination.insights)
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
    }
}
