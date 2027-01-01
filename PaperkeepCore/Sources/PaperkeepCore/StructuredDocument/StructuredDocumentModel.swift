import Foundation

public enum BlockAlignment: String, Codable, Hashable, Sendable {
    case left
    case center
    case right
}

public enum ListItemKind: Codable, Hashable, Sendable {
    case bullet
    case ordered(marker: String)
}

/// Format-independent semantic block reconstructed from OCR observations.
/// Strictly decoupled from Apple Vision and OOXML so layout rules are deterministically unit-tested.
public enum DocumentBlock: Codable, Hashable, Sendable, Identifiable {
    case heading(id: UUID = UUID(), level: Int, text: String, alignment: BlockAlignment = .left, confidence: Double = 1.0)
    case paragraph(id: UUID = UUID(), text: String, alignment: BlockAlignment = .left, confidence: Double = 1.0)
    case listItem(id: UUID = UUID(), kind: ListItemKind, text: String, confidence: Double = 1.0)
    case table(id: UUID = UUID(), rows: [[String]], hasHeaderRow: Bool, confidence: Double = 1.0)

    public var id: UUID {
        switch self {
        case .heading(let id, _, _, _, _): return id
        case .paragraph(let id, _, _, _): return id
        case .listItem(let id, _, _, _): return id
        case .table(let id, _, _, _): return id
        }
    }

    public var plainText: String {
        switch self {
        case .heading(_, _, let text, _, _): return text
        case .paragraph(_, let text, _, _): return text
        case .listItem(_, let kind, let text, _):
            switch kind {
            case .bullet: return "• \(text)"
            case .ordered(let m): return "\(m) \(text)"
            }
        case .table(_, let rows, _, _):
            return rows.map { $0.joined(separator: "\t") }.joined(separator: "\n")
        }
    }
}

/// Honest uncertainty flag for a low-confidence recognized word (Paperkeep never silently hallucinates words!).
public struct RecognitionWarning: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let pageNumber: Int
    public let wordText: String
    public let lineExcerpt: String
    public let confidence: Double
    public let box: NormalizedRect

    public init(
        id: UUID = UUID(),
        pageNumber: Int,
        wordText: String,
        lineExcerpt: String,
        confidence: Double,
        box: NormalizedRect
    ) {
        self.id = id
        self.pageNumber = pageNumber
        self.wordText = wordText
        self.lineExcerpt = lineExcerpt
        self.confidence = confidence
        self.box = box
    }
}

public struct StructuredPage: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let pageNumber: Int
    public var blocks: [DocumentBlock]

    public init(id: UUID = UUID(), pageNumber: Int, blocks: [DocumentBlock]) {
        self.id = id
        self.pageNumber = pageNumber
        self.blocks = blocks
    }
}

/// Complete structured semantic document ready for review/editing and export to Microsoft Word / Apple Pages (`.docx`).
public struct StructuredDocument: Codable, Hashable, Sendable {
    public var title: String
    public var createdAt: Date
    public var pages: [StructuredPage]
    public var warnings: [RecognitionWarning]

    public init(
        title: String,
        createdAt: Date = Date(),
        pages: [StructuredPage],
        warnings: [RecognitionWarning] = []
    ) {
        self.title = title
        self.createdAt = createdAt
        self.pages = pages
        self.warnings = warnings
    }

    public var totalBlockCount: Int {
        pages.reduce(0) { $0 + $1.blocks.count }
    }

    public var plainTextSummary: String {
        pages.map { page in
            page.blocks.map(\.plainText).joined(separator: "\n\n")
        }.joined(separator: "\n\n---\n\n")
    }
}
