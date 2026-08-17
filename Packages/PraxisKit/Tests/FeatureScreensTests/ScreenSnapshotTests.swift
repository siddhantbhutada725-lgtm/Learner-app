import Testing
import SwiftUI
import Foundation
import LearningCore
@testable import FeatureToday

/// Renders screens to PNG so they can be **looked at**.
///
/// Every screen model in this app is tested and no screen has ever been seen — through M3,
/// M4 and M5. That is not laziness: `screencapture` is denied to the agent session, and a
/// screenshot of a running app needs a human at the keyboard anyway. The result is that
/// layout, truncation, contrast and dark-mode legibility have never been checked once.
///
/// `ImageRenderer` closes that gap without a window, without a running app and without
/// screen-recording permission: it rasterises a SwiftUI view offscreen through Core
/// Graphics. The views were already built to take plain model values with defaulted
/// callbacks, so they render standalone — that design is what makes this possible.
///
/// **Opt-in, and deliberately outside preflight.** The same reasoning as `M3FlowLiveTests`:
/// rasterisation depends on the host's fonts and appearance, and a milestone gate that can
/// fail because a system font was retuned is a gate that gets switched off. It renders, it
/// writes files, it asserts only the things that are genuinely invariant.
///
/// ```bash
/// PRAXIS_SNAPSHOT=1 swift test --package-path Packages/PraxisKit --filter ScreenSnapshot
/// ```
///
/// Files land in `.snapshots/` at the repository root, or `$PRAXIS_SNAPSHOT_DIR`.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PRAXIS_SNAPSHOT"] == "1"))
struct ScreenSnapshotTests {

    // MARK: - Fixtures

    private var week: TodayScreenModel.Week {
        .init(sessionsDone: 4, sessionsTarget: 5, focusedMinutes: 160,
              targetMinutes: 300, dailyMinutes: [45, 0, 30, 25, 60, 0, 0])
    }

    /// A Today screen with everything on it at once — the densest state, which is where
    /// layout breaks if it is going to.
    private var loadedToday: TodayScreenModel {
        TodayScreenModel(
            dateLabel: "Tuesday 18 August",
            state: .ready(.init(
                skillID: 1, skillName: "Data Structures & Algorithms", minutes: 25,
                headline: "Hash Tables, Binary Search and 1 more",
                why: "Hash Tables is the weakest prerequisite under everything you have "
                   + "left this week, and 6 cards on it come due tomorrow.",
                itemCount: 21)),
            suggestions: [
                .init(title: "12 reviews due", detail: "About 8 minutes",
                      actionLabel: "Review", kind: .review),
                .init(title: "Recursion is shaky", detail: "3 mistakes in 2 sessions",
                      actionLabel: "Drill", kind: .drill),
            ],
            week: week)
    }

    // MARK: - Tests

    @Test("Today renders, light and dark")
    func today() throws {
        try snapshot(TodayView(model: loadedToday), name: "S01-today-ready", size: .window)
    }

    @Test("Today's first run renders")
    func todayFirstRun() throws {
        try snapshot(TodayView(model: TodayScreenModel(dateLabel: "Tuesday 18 August",
                                                       state: .firstRun, week: week)),
                     name: "S01-today-first-run", size: .window)
    }

    @Test("Today with a degradation banner and a resumable session renders")
    func todayResumable() throws {
        let model = TodayScreenModel(
            dateLabel: "Tuesday 18 August",
            state: .resumable(.init(sessionID: 7, skillName: "Data Structures & Algorithms",
                                    itemsDone: 5, itemsTotal: 12, startedAgo: "2 hours ago",
                                    expiresIn: "in 22 hours")),
            week: week,
            banner: "No model is configured, so new questions can't be written. "
                  + "Sessions still run from what's already here.")
        try snapshot(TodayView(model: model), name: "S01-today-resumable", size: .window)
    }

    // MARK: - Rendering

    private enum Size {
        /// The default content area of the app's window, minus the sidebar.
        case window
        var cgSize: CGSize {
            switch self {
            case .window: CGSize(width: 900, height: 700)
            }
        }
    }

    /// Renders `view` in both appearances and writes two PNGs.
    ///
    /// Asserts only what cannot vary with the host: that a bitmap of the requested size was
    /// produced at all, and that it is not a single flat colour. A uniform image is the
    /// signature of a view that failed to lay out — it is the one failure that would
    /// otherwise write a plausible-looking file and be believed.
    private func snapshot(_ view: some View, name: String, size: Size) throws {
        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(
                content: view
                    .frame(width: size.cgSize.width, height: size.cgSize.height)
                    .environment(\.colorScheme, scheme))
            renderer.scale = 2

            let suffix = scheme == .light ? "light" : "dark"
            guard let image = renderer.cgImage else {
                Issue.record("ImageRenderer produced no image for \(name)-\(suffix)")
                return
            }

            #expect(image.width == Int(size.cgSize.width * 2))
            #expect(image.height == Int(size.cgSize.height * 2))
            #expect(!Self.isUniform(image),
                    "\(name)-\(suffix) rendered a flat image — the view did not lay out")

            try Self.write(image, to: Self.directory.appending(path: "\(name)-\(suffix).png"))
        }
    }

    /// True when every sampled pixel is identical — a view that rendered nothing.
    private static func isUniform(_ image: CGImage) -> Bool {
        guard let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return true }
        let count = CFDataGetLength(data)
        guard count > 4 else { return true }

        let stride = max(4, (count / 4096) & ~3)   // sample ~4k pixels, stay 4-byte aligned
        let first = (bytes[0], bytes[1], bytes[2])
        for offset in Swift.stride(from: 0, to: count - 3, by: stride) {
            if (bytes[offset], bytes[offset + 1], bytes[offset + 2]) != first { return false }
        }
        return true
    }

    private static var directory: URL {
        let path = ProcessInfo.processInfo.environment["PRAXIS_SNAPSHOT_DIR"]
        let url = path.map { URL(filePath: $0) } ?? repositoryRoot.appending(path: ".snapshots")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Walks up from this file to the repository root. `Bundle.main` under a test runner is
    /// the runner, not the app — the same trap `VerificationJobTests` documents.
    private static var repositoryRoot: URL {
        var url = URL(filePath: #filePath)
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: url.appending(path: "Package.swift").path())
                || FileManager.default.fileExists(atPath: url.appending(path: "CLAUDE.md").path()) {
                return url
            }
        }
        return URL(filePath: FileManager.default.currentDirectoryPath)
    }

    private static func write(_ image: CGImage, to url: URL) throws {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url)
    }
}
