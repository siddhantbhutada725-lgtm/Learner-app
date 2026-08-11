import Foundation
import CryptoKit
import LearningCore
import OSLog

/// Versioned prompt templates loaded from files (ADR-018).
///
/// Not string literals in Swift: a prompt in a file can be diffed, overridden without a
/// rebuild, hashed, and recorded against every call — so a quality regression six months
/// from now is attributable to a specific change rather than a mystery.
///
/// Bundled defaults live in `prompts/`; user overrides in Application Support shadow them,
/// which is appropriate for a personal tool.
public actor PromptRegistry {
    public struct Template: Sendable, Equatable {
        public let id: String
        public let version: String
        public let body: String
        public let hash: String
        public let isOverridden: Bool
    }

    public enum Failure: Error, Equatable {
        case notFound(String)
        case unresolvedPlaceholders([String])
    }

    private let bundledDirectory: URL
    private let overrideDirectory: URL?
    private var cache: [String: Template] = [:]
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "prompts")

    public init(bundledDirectory: URL, overrideDirectory: URL? = nil) {
        self.bundledDirectory = bundledDirectory
        self.overrideDirectory = overrideDirectory
    }

    public func template(_ id: String) throws -> Template {
        if let cached = cache[id] { return cached }

        // Override first: editing a prompt is a supported activity here.
        for (directory, isOverride) in [(overrideDirectory, true), (bundledDirectory, false)] {
            guard let directory else { continue }
            let url = directory.appending(path: "\(id).md")
            guard let body = try? String(contentsOf: url, encoding: .utf8) else { continue }

            let template = Template(
                id: id,
                version: Self.version(in: body) ?? "v1",
                body: body,
                hash: Self.hash(body),
                isOverridden: isOverride
            )
            cache[id] = template
            return template
        }
        throw Failure.notFound(id)
    }

    /// Fills `{{placeholders}}` and refuses to ship a prompt with any left over.
    ///
    /// A stray `{{concept_name}}` reaching a model produces a confidently wrong answer about
    /// a concept literally called "concept_name" — the failure looks like a model problem
    /// and is a template problem, which is the worst kind to debug.
    public func render(_ id: String, values: [String: String]) throws -> RenderedPrompt {
        let template = try template(id)
        var body = template.body

        for (key, value) in values {
            body = body.replacingOccurrences(of: "{{\(key)}}", with: value)
        }

        let leftovers = Self.placeholders(in: body)
        guard leftovers.isEmpty else { throw Failure.unresolvedPlaceholders(leftovers.sorted()) }

        return RenderedPrompt(templateID: id, version: template.version,
                              hash: template.hash, text: body)
    }

    public func invalidate() { cache.removeAll() }

    public func loadedVersions() -> [String: String] {
        cache.mapValues(\.version)
    }

    // MARK: - Parsing

    /// `<!-- version: v3 -->` on any line.
    private static func version(in body: String) -> String? {
        guard let range = body.range(of: #"<!--\s*version:\s*([^\s>-]+)\s*-->"#,
                                     options: .regularExpression) else { return nil }
        return String(body[range])
            .replacingOccurrences(of: #"<!--\s*version:\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*-->"#, with: "", options: .regularExpression)
    }

    static func placeholders(in body: String) -> Set<String> {
        var found: Set<String> = []
        var search = body.startIndex..<body.endIndex
        while let range = body.range(of: #"\{\{[a-zA-Z0-9_.]+\}\}"#, options: .regularExpression,
                                     range: search) {
            found.insert(String(body[range]).trimmingCharacters(
                in: CharacterSet(charactersIn: "{}")))
            search = range.upperBound..<body.endIndex
        }
        return found
    }

    static func hash(_ body: String) -> String {
        SHA256.hash(data: Data(body.utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
    }
}

public struct RenderedPrompt: Sendable, Equatable {
    public let templateID: String
    public let version: String
    public let hash: String
    public let text: String

    public init(templateID: String, version: String, hash: String, text: String) {
        self.templateID = templateID; self.version = version
        self.hash = hash; self.text = text
    }
}
