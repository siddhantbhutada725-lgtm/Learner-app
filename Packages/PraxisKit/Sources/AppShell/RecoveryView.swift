import SwiftUI
import LearningCore
import Persistence
import DesignSystem

/// S20 — shown automatically at launch after an unclean shutdown, and otherwise reachable
/// from Settings › Diagnostics.
///
/// The tone matters here. This screen appears at the worst moment, so it states what
/// happened, what it means, and what to do — and it leads with the good news when there is
/// any, because usually there is: the database survived.
public struct RecoveryView: View {
    let report: LaunchReport
    let onContinue: () -> Void
    let onRestore: () -> Void

    public init(
        report: LaunchReport,
        onContinue: @escaping () -> Void,
        onRestore: @escaping () -> Void
    ) {
        self.report = report
        self.onContinue = onContinue
        self.onRestore = onRestore
    }

    private var isHealthy: Bool { report.integrity?.isOK ?? true }

    public var body: some View {
        VStack(alignment: .leading, spacing: Token.Space.xl) {
            header

            VStack(spacing: 0) {
                CheckRow(
                    label: "Database integrity",
                    state: isHealthy ? .ok : .failed,
                    detail: integrityDetail
                )
                Divider()
                CheckRow(
                    label: "Last shutdown",
                    state: report.wasCleanShutdown ? .ok : .warning,
                    detail: report.wasCleanShutdown ? "clean" : "interrupted"
                )
                Divider()
                CheckRow(
                    label: "Latest verified backup",
                    state: report.lastBackup == nil ? .warning : .ok,
                    detail: backupDetail
                )
            }
            .background(Token.Color_.controlBackground)
            .clipShape(RoundedRectangle(cornerRadius: Token.Radius.card))

            HStack {
                if !isHealthy, report.lastBackup != nil {
                    Button("Restore from backup…", action: onRestore)
                }
                Spacer()
                Button(isHealthy ? "Continue" : "Continue anyway", action: onContinue)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(Token.Space.xxl)
        .frame(width: 520)
    }

    @ViewBuilder
    private var header: some View {
        VStack(alignment: .leading, spacing: Token.Space.sm) {
            Image(systemName: isHealthy ? "checkmark.shield" : "exclamationmark.triangle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(isHealthy ? Color.green : Color.orange)

            Text(isHealthy
                 ? "Praxis didn't shut down cleanly — everything checks out"
                 : "Praxis found a problem with its database")
                .font(Token.Type_.title)

            Text(isHealthy
                 ? "The last run ended in a crash, a force quit, or a power loss. Your data is intact and nothing was lost."
                 : "Your files are still on disk. Restoring the most recent verified backup is the safest next step.")
                .font(.callout)
                .foregroundStyle(Token.Color_.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var integrityDetail: String {
        guard let integrity = report.integrity else { return "not checked — clean shutdown" }
        if integrity.isOK {
            return "ok · checked in \(Int(report.checkDuration.inMilliseconds)) ms"
        }
        return integrity.problems.prefix(2).joined(separator: "; ")
    }

    private var backupDetail: String {
        guard let backup = report.lastBackup else { return "none yet" }
        return "\(backup.byteSize / 1024) KB · \(backup.createdAt.date.formatted(.relative(presentation: .named)))"
    }
}

private struct CheckRow: View {
    enum State { case ok, warning, failed }

    let label: String
    let state: State
    let detail: String

    var body: some View {
        HStack(spacing: Token.Space.md) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: 16)
            Text(label)
            Spacer()
            Text(detail)
                .font(.callout)
                .foregroundStyle(Token.Color_.secondaryLabel)
        }
        .padding(.horizontal, Token.Space.lg)
        .padding(.vertical, Token.Space.md)
        // Colour is never the sole carrier of information (NFR-USA-06) — the symbol differs
        // too, so this reads correctly in monochrome and to a colourblind viewer.
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label): \(accessibleState), \(detail)")
    }

    private var symbol: String {
        switch state {
        case .ok:      "checkmark.circle.fill"
        case .warning: "exclamationmark.circle"
        case .failed:  "xmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch state {
        case .ok:      .green
        case .warning: .orange
        case .failed:  .red
        }
    }

    private var accessibleState: String {
        switch state {
        case .ok:      "passed"
        case .warning: "warning"
        case .failed:  "failed"
        }
    }
}
