import Foundation

/// A language runtime code may be executed with.
///
/// **A closed allowlist, and shell is not on it and never will be** (`docs/14 § 7`). This is
/// not a configuration point: the whole sandbox is an argument about what generated code can
/// reach, and a shell is a general-purpose tool for reaching things.
public enum Runtime: String, CaseIterable, Sendable {
    case python3
    case node
    case swift

    /// Where the interpreter lives, or `nil` when it isn't installed.
    ///
    /// Resolved by probing known locations rather than by consulting `PATH`: `PATH` is
    /// attacker-influenceable in a way a fixed list is not, and "run whatever is first on
    /// the user's PATH" is precisely the behaviour this type exists to prevent.
    public var executableURL: URL? {
        for candidate in searchPaths {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory),
               !isDirectory.boolValue,
               FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(filePath: candidate)
            }
        }
        return nil
    }

    var searchPaths: [String] {
        switch self {
        case .python3:
            // Ordered so a *real* interpreter wins over Apple's shim.
            //
            // `/usr/bin/python3` is not Python: it is a stub that locates the real binary by
            // shelling out to `xcrun`, and xcrun insists on writing a cache into
            // `DARWIN_USER_TEMP_DIR` — which this sandbox denies, because the working
            // directory is the only writable location. So the shim runs only while that
            // cache happens to be warm and fails with exit 72 when it is not, which reaches
            // the learner as *their code* failing its tests. It passed every live test for
            // two milestones on a warm cache before it was caught.
            //
            // The binary the shim would have found is at a fixed path of its own, so it is
            // listed directly. The shim stays last: on a machine where it is the only option
            // it will work whenever its cache is warm, which beats refusing to run at all.
            ["/opt/homebrew/bin/python3",
             "/usr/local/bin/python3",
             "/Applications/Xcode.app/Contents/Developer/usr/bin/python3",
             "/usr/bin/python3"]
        case .node:
            ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
        case .swift:
            ["/usr/bin/swift", "/usr/local/bin/swift"]
        }
    }

    /// Whether this runtime can execute **inside the confinement**, not merely whether it
    /// is installed.
    ///
    /// Those are different facts and the difference has bitten twice. `swift` is present on
    /// any machine with Xcode and cannot run under this profile at all: the driver needs to
    /// write a module cache and spawn a frontend outside the per-run working directory, and
    /// the working directory is the only writable location. Measured directly — both
    /// `/usr/bin/swift` and the resolved toolchain binary fail with `permissionDenied`
    /// against a working-directory-only profile.
    ///
    /// Making it work would mean widening the sandbox for a language the item generator does
    /// not currently produce, which is a security trade `docs/14 § 7` should decide rather
    /// than something to slip in here.
    public var runsConfined: Bool {
        switch self {
        case .python3, .node: true
        case .swift: false
        }
    }

    /// Installed *and* usable. This is what callers should ask.
    public var isAvailable: Bool { executableURL != nil && runsConfined }

    public var fileExtension: String {
        switch self {
        case .python3: "py"
        case .node: "js"
        case .swift: "swift"
        }
    }

    public var displayName: String {
        switch self {
        case .python3: "Python 3"
        case .node: "Node"
        case .swift: "Swift"
        }
    }

    /// Maps a language name from a generated item onto a runtime, or `nil` if it isn't
    /// allowed. Unknown languages are refused rather than guessed at.
    public static func named(_ language: String?) -> Runtime? {
        switch language?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "python", "python3", "py": .python3
        case "javascript", "js", "node": .node
        case "swift": .swift
        default: nil
        }
    }
}
