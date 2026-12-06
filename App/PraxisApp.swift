import OSLog
import SwiftUI
import AppShell

@main
struct PraxisApp: App {

    /// Launch has a 400 ms budget to interactive (`NFR-PRF-01`), so nothing heavy happens
    /// in `init`. The database opens in a task after the first frame; the job queue,
    /// embedding model, and provider health checks come later still.
    @State private var phase: LaunchPhase = .starting

    /// Orderly termination sets the clean-shutdown flag, checkpoints the WAL, and compacts.
    /// Finding the flag clear at next launch is what triggers the integrity check.
    ///
    /// This needs an `NSApplicationDelegate`, not `scenePhase`: on macOS, quitting never
    /// transitions the scene to `.background`, so a `scenePhase` observer silently never
    /// runs and *every* launch then looks like a crash.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            content
                .frame(minWidth: 900, minHeight: 600)
                .task { await start() }
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}   // no documents; suppress ⌘N

            CommandMenu("Praxis") {
                Button("Today") { environment?.router.show(.today) }
                    .keyboardShortcut("1", modifiers: [.command])
                Button("Review") { environment?.router.show(.review) }
                    .keyboardShortcut("2", modifiers: [.command])
                Button("Library") { environment?.router.show(.library) }
                    .keyboardShortcut("3", modifiers: [.command])
                Button("Insights") { environment?.router.show(.insights) }
                    .keyboardShortcut("4", modifiers: [.command])
                Button("Mistakes") { environment?.router.show(.mistakes) }
                    .keyboardShortcut("5", modifiers: [.command])
                Button("Learner Model") { environment?.router.show(.learnerModel) }
                    .keyboardShortcut("6", modifiers: [.command])
            }

            CommandGroup(replacing: .undoRedo) {
                // Refreshing afterwards is not optional: undo mutates rows behind the
                // screen's back, and a view still showing the pre-undo state is a view
                // that is lying.
                Button("Undo") {
                    Task {
                        _ = try? await environment?.undo.undo()
                        await environment?.knowledge.refreshAll()
                    }
                }
                .keyboardShortcut("z", modifiers: .command)

                Button("Redo") {
                    Task {
                        _ = try? await environment?.undo.redo()
                        await environment?.knowledge.refreshAll()
                    }
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
            }
        }

        MenuBarExtra("Praxis", systemImage: "bolt.horizontal") {
            Button("Open Today") { environment?.router.show(.today) }
            Button("Open Review") { environment?.router.show(.review) }
            Divider()
            Button("Open Library") { environment?.router.show(.library) }
            Button("Open Insights") { environment?.router.show(.insights) }
        }
    }

    private var environment: AppEnvironment? {
        if case .ready(let environment) = phase { return environment }
        return nil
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
        let log = Logger(subsystem: "com.sidhant.praxis", category: "launch")
        do {
            let environment: AppEnvironment
            #if DEBUG
            if ProcessInfo.processInfo.environment["PRAXIS_UI_TESTING"] == "1" {
                environment = try await AppEnvironment.uiTesting()
            } else {
                environment = try AppEnvironment.live()
            }
            #else
            environment = try AppEnvironment.live()
            #endif
            appDelegate.onTerminate = { await environment.shutDown() }
            phase = .ready(environment)
            log.info("environment ready at \(environment.paths.root.path, privacy: .public)")
        } catch {
            // Logged at fault level so it survives log filtering: if this throws, the app is
            // a blank window and the reason is otherwise invisible outside Xcode.
            log.fault("launch failed: \(String(describing: error), privacy: .public)")
            phase = .failed(error)
        }
    }
}

/// Owns the one thing SwiftUI cannot express on macOS: async work that must finish before
/// the process exits.
///
/// `applicationShouldTerminate` returning `.terminateLater` is the supported way to do that.
/// Without it the clean-shutdown flag is never written, and every subsequent launch runs a
/// needless integrity check while reporting a crash that never happened.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (@Sendable () async -> Void)?

    private var sigtermSource: (any DispatchSourceSignal)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSIGTERMHandler()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let onTerminate else { return .terminateNow }
        Task {
            await onTerminate()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Single-window app: closing the last window means quitting, and quitting must run the
    /// shutdown path above rather than leaving a process with no UI.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// AppKit does **not** install a `SIGTERM` handler, so the default disposition kills the
    /// process outright without running `applicationShouldTerminate`. That is what a system
    /// shutdown or logout sends, and it would leave the clean-shutdown flag unset — making
    /// every restart after a reboot look like a crash.
    ///
    /// `docs/15-testing.md §6` lists this as a scenario. It is cheap to honour.
    private func installSIGTERMHandler() {
        signal(SIGTERM, SIG_IGN)     // required, or the default action still fires
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { exit(0) }
            Task { @MainActor in
                await self.onTerminate?()
                exit(0)
            }
        }
        source.resume()
        sigtermSource = source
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
