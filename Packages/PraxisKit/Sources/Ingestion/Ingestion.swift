import Foundation

/// File type detection, parsers (PDF, DOCX, CSV, code, archives), OCR, normalisation,
/// structure-aware chunking, and the resumable import pipeline.
///
/// Landing in **M7**. Every parser streams; nothing loads a whole file into memory
/// (`docs/12-file-handling.md §10`).
public enum Ingestion {
    public static let plannedMilestone = "M7"
}

public struct DocumentBlock: Sendable, Equatable {
    public enum Kind: String, Sendable { case heading, paragraph, code, table, list }
    public let kind: Kind
    public let text: String
    public let headingPath: String?
    public let page: Int?
    public init(kind: Kind, text: String, headingPath: String? = nil, page: Int? = nil) {
        self.kind = kind
        self.text = text
        self.headingPath = headingPath
        self.page = page
    }
}

public struct ChunkConfig: Sendable, Equatable {
    public var targetTokens: Int
    public var maxTokens: Int
    public var minTokens: Int
    public var overlapRatio: Double
    public init(targetTokens: Int = 640, maxTokens: Int = 1024,
                minTokens: Int = 96, overlapRatio: Double = 0.15) {
        self.targetTokens = targetTokens
        self.maxTokens = maxTokens
        self.minTokens = minTokens
        self.overlapRatio = overlapRatio
    }
}

public struct Chunk: Sendable, Equatable, Identifiable {
    public let id: String
    public let text: String
    public let headingPath: String?
    public let kind: DocumentBlock.Kind
    public let pageFrom: Int?
    public let pageTo: Int?
    public init(id: String, text: String, headingPath: String?,
                kind: DocumentBlock.Kind, pageFrom: Int?, pageTo: Int?) {
        self.id = id
        self.text = text
        self.headingPath = headingPath
        self.kind = kind
        self.pageFrom = pageFrom
        self.pageTo = pageTo
    }
}

public struct StructureAwareChunker: Sendable {
    public init() {}
    public func chunk(_ blocks: [DocumentBlock],
                      config: ChunkConfig = ChunkConfig()) -> [Chunk] {
        var chunks: [Chunk] = []
        var path: [String] = []
        var index = 0
        for block in blocks {
            if block.kind == .heading {
                path.append(block.text)
                if path.count > 4 { path.removeFirst(path.count - 4) }
                continue
            }
            let heading = block.headingPath ?? path.joined(separator: " › ")
            let tokens = max(1, block.text.split(whereSeparator: \.isWhitespace).count)
            if tokens >= config.minTokens || block.kind == .code || block.kind == .table {
                index += 1
                chunks.append(Chunk(
                    id: "chunk-\(index)",
                    text: block.text,
                    headingPath: heading.isEmpty ? nil : heading,
                    kind: block.kind,
                    pageFrom: block.page,
                    pageTo: block.page
                ))
            } else if let last = chunks.indices.last,
                      chunks[last].kind == block.kind {
                let combined = chunks[last].text + "\n" + block.text
                chunks[last] = Chunk(
                    id: chunks[last].id,
                    text: combined,
                    headingPath: chunks[last].headingPath,
                    kind: chunks[last].kind,
                    pageFrom: chunks[last].pageFrom,
                    pageTo: block.page
                )
            } else {
                index += 1
                chunks.append(Chunk(
                    id: "chunk-\(index)",
                    text: block.text,
                    headingPath: heading.isEmpty ? nil : heading,
                    kind: block.kind,
                    pageFrom: block.page,
                    pageTo: block.page
                ))
            }
        }
        return chunks
    }
}
