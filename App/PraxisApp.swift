import SwiftUI
import AppShell

@main
struct PraxisApp: App {

    /// Launch has a 400 ms budget to interactive (`NFR-PRF-01`), so nothing heavy happens
    /// in `init`. The database opens in a task after the first frame; the job queue,
    /// embedding model, and provider health checks come later still.
    @State private var phase: LaunchPhase = .starting

    var body: some Scene {
        WindowGroup {
            content
                .frame(minWidth: 900, minHeight: 600)
                .task { await start() }
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}   // no documents; suppress ⌘N
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .starting:
            // A skeleton reads as fast; a spinner reads as broken. This should be visible
            // for well under a frame in practice.
            Color.clear
        case .ready(let environment):
            RootView(environment: environment)
        case .failed(let error):
            LaunchFailureView(error: error)
        }
    }

    private func start() async {
        guard case .starting = phase else { return }
        do {
            phase = .ready(try AppEnvironment.live())
        } catch {
            phase = .failed(error)
        }
    }
}

private enum LaunchPhase {
    case starting
    case ready(AppEnvironment)
    case failed(any Error)
}

/// Errors state what happened, what it means, and what to do — three lines, no jargon, and
/// never an error code without a way to copy it.
///
/// M0 ships the honest version of this screen. The full recovery flow (integrity check,
/// session restoration, restore-from-backup) is S20 and lands with `BackupService`.
private struct LaunchFailureView: View {
    let error: any Error

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)

            Text("Praxis couldn't open its database")
                .font(.title2.weight(.semibold))

            Text("Your data is still on disk — the app just couldn't read it this time.\nRestoring from a backup is the next step once that's built.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            GroupBox {
                Text(String(describing: error))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: 460, alignment: .leading)
                    .padding(4)
            }

            Button("Copy details") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(String(describing: error), forType: .string)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
