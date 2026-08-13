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
            ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
        case .node:
            ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
        case .swift:
            ["/usr/bin/swift", "/usr/local/bin/swift"]
        }
    }

    public var isAvailable: Bool { executableURL != nil }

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
