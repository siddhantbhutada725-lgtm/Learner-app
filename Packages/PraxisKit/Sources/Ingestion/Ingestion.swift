import Foundation

/// File type detection, parsers (PDF, DOCX, CSV, code, archives), OCR, normalisation,
/// structure-aware chunking, and the resumable import pipeline.
///
/// Landing in **M7**. Every parser streams; nothing loads a whole file into memory
/// (`docs/12-file-handling.md §10`).
public enum Ingestion {
    public static let plannedMilestone = "M7"
}
