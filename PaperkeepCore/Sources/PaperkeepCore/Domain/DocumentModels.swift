import Foundation

/// Normalized point in Vision / PDF coordinate space (0...1, origin at bottom-left).
public struct NormalizedPoint: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// Normalized rectangle in Vision coordinate space (origin at bottom-left, 0...1).
public struct NormalizedRect: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var isValid: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite && width > 0 && height > 0
    }
}

/// Four-corner document boundary in normalized bottom-left coordinates.
public struct NormalizedQuad: Codable, Hashable, Sendable {
    public var topLeft: NormalizedPoint
    public var topRight: NormalizedPoint
    public var bottomRight: NormalizedPoint
    public var bottomLeft: NormalizedPoint

    public init(
        topLeft: NormalizedPoint,
        topRight: NormalizedPoint,
        bottomRight: NormalizedPoint,
        bottomLeft: NormalizedPoint
    ) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }

    public static let fullFrame = NormalizedQuad(
        topLeft: NormalizedPoint(x: 0, y: 1),
        topRight: NormalizedPoint(x: 1, y: 1),
        bottomRight: NormalizedPoint(x: 1, y: 0),
        bottomLeft: NormalizedPoint(x: 0, y: 0)
    )

    public var points: [NormalizedPoint] {
        [topLeft, topRight, bottomRight, bottomLeft]
    }
}

public enum DocumentKind: String, Codable, Hashable, Sendable, CaseIterable {
    case document
    case cardDualSided
    case receipt
    case businessCard
    case bookSpread
    case whiteboard

    public var plainEnglishLabel: String {
        switch self {
        case .document: return "Document"
        case .cardDualSided: return "Card"
        case .receipt: return "Receipt"
        case .businessCard: return "Business Card"
        case .bookSpread: return "Book Pages"
        case .whiteboard: return "Notes"
        }
    }
}

public enum EnhancementPreset: String, Codable, Hashable, Sendable, CaseIterable {
    case auto
    case crispDocument
    case colorOriginal
    case whiteboard
    case grayscale

    public var plainEnglishLabel: String {
        switch self {
        case .auto: return "Automatic"
        case .crispDocument: return "Crisp Paper"
        case .colorOriginal: return "Original Photo"
        case .whiteboard: return "Bright Notes"
        case .grayscale: return "Black & White"
        }
    }
}

public enum PaperSize: String, Codable, Hashable, Sendable, CaseIterable {
    case usLetter
    case a4
    case fitToPage

    /// Page size in PDF points (72 points per inch).
    public var pointsSize: (width: Double, height: Double)? {
        switch self {
        case .usLetter: return (612.0, 792.0)
        case .a4: return (595.28, 841.89)
        case .fitToPage: return nil
        }
    }
}

public struct SignatureStroke: Codable, Hashable, Sendable {
    public var points: [NormalizedPoint]

    public init(points: [NormalizedPoint]) {
        self.points = points
    }
}

/// Handwritten signature placed on a page in normalized page coordinates (survives resolution changes).
public struct SignaturePlacement: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var strokes: [SignatureStroke]
    /// Bounding box on the page in Vision bottom-left normalized coordinates (0...1).
    public var placementRect: NormalizedRect
    public var inkHex: String

    public init(
        id: UUID = UUID(),
        strokes: [SignatureStroke],
        placementRect: NormalizedRect,
        inkHex: String = "#142033"
    ) {
        self.id = id
        self.strokes = strokes
        self.placementRect = placementRect
        self.inkHex = inkHex
    }
}

/// Nondestructive edit specification for a single scanned or imported page.
public struct PageEdits: Codable, Hashable, Sendable {
    public var cropQuad: NormalizedQuad
    /// Clockwise quarter turns: 0, 90, 180, 270.
    public var rotationDegrees: Int
    public var enhancement: EnhancementPreset
    public var signatures: [SignaturePlacement]
    /// Increments whenever geometry (crop/rotation) or enhancement changes.
    public var processingRevision: Int

    public init(
        cropQuad: NormalizedQuad = .fullFrame,
        rotationDegrees: Int = 0,
        enhancement: EnhancementPreset = .auto,
        signatures: [SignaturePlacement] = [],
        processingRevision: Int = 1
    ) {
        self.cropQuad = cropQuad
        self.rotationDegrees = ((rotationDegrees % 360) + 360) % 360
        self.enhancement = enhancement
        self.signatures = signatures
        self.processingRevision = processingRevision
    }
}

public enum PageSourceKind: String, Codable, Hashable, Sendable {
    case cameraCapture
    case photoImport
    case pdfImport
}

public struct OCRWordBox: Codable, Hashable, Sendable {
    public var text: String
    public var box: NormalizedRect
    public var confidence: Double

    public init(text: String, box: NormalizedRect, confidence: Double) {
        self.text = text
        self.box = box
        self.confidence = confidence
    }
}

public struct OCRLineRecord: Codable, Hashable, Sendable {
    public var text: String
    public var box: NormalizedRect
    public var confidence: Double
    public var words: [OCRWordBox]

    public init(text: String, box: NormalizedRect, confidence: Double, words: [OCRWordBox] = []) {
        self.text = text
        self.box = box
        self.confidence = confidence
        self.words = words
    }
}

/// Persisted OCR output strictly bound to a specific `processingRevision`.
public struct OCRPageRecord: Codable, Hashable, Sendable {
    public var processingRevision: Int
    public var recognizedAt: Date
    public var lines: [OCRLineRecord]
    public var detectedLanguages: [String]

    public init(
        processingRevision: Int,
        recognizedAt: Date = Date(),
        lines: [OCRLineRecord],
        detectedLanguages: [String] = []
    ) {
        self.processingRevision = processingRevision
        self.recognizedAt = recognizedAt
        self.lines = lines
        self.detectedLanguages = detectedLanguages
    }

    public var fullText: String {
        lines.map(\.text).joined(separator: "\n")
    }
}

public struct ExtractedReceiptInfo: Codable, Hashable, Sendable {
    public var merchant: String?
    public var totalAmount: String?
    public var dateText: String?

    public init(merchant: String? = nil, totalAmount: String? = nil, dateText: String? = nil) {
        self.merchant = merchant
        self.totalAmount = totalAmount
        self.dateText = dateText
    }
}

public struct ExtractedContactInfo: Codable, Hashable, Sendable {
    public var fullName: String?
    public var email: String?
    public var phone: String?
    public var organization: String?

    public init(fullName: String? = nil, email: String? = nil, phone: String? = nil, organization: String? = nil) {
        self.fullName = fullName
        self.email = email
        self.phone = phone
        self.organization = organization
    }

    public var hasActionableField: Bool {
        (email != nil && !(email?.isEmpty ?? true)) || (phone != nil && !(phone?.isEmpty ?? true))
    }
}

/// File-backed metadata for one page. Never embeds decoded image bitmaps!
public struct ScannedPage: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var createdAt: Date
    public var sourceKind: PageSourceKind
    public var originalFilename: String
    public var processedFilename: String?
    public var thumbnailFilename: String?
    /// If imported directly from an existing PDF, preserve vector/text page index when unedited.
    public var sourcePDFPageIndex: Int?
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var edits: PageEdits
    /// Revision of `ocr.json` on disk; nil or `< edits.processingRevision` means stale/missing!
    public var ocrRevision: Int?
    public var isCardBackSide: Bool

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        sourceKind: PageSourceKind = .cameraCapture,
        originalFilename: String = "original.jpg",
        processedFilename: String? = nil,
        thumbnailFilename: String? = nil,
        sourcePDFPageIndex: Int? = nil,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0,
        edits: PageEdits = PageEdits(),
        ocrRevision: Int? = nil,
        isCardBackSide: Bool = false
    ) {
        self.id = id
        self.createdAt = createdAt
        self.sourceKind = sourceKind
        self.originalFilename = originalFilename
        self.processedFilename = processedFilename
        self.thumbnailFilename = thumbnailFilename
        self.sourcePDFPageIndex = sourcePDFPageIndex
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.edits = edits
        self.ocrRevision = ocrRevision
        self.isCardBackSide = isCardBackSide
    }

    /// True ONLY when stored OCR matches the current geometry/crop revision (prevents cropped-text leaks!).
    public var hasFreshOCR: Bool {
        ocrRevision == edits.processingRevision
    }
}

/// Authoritative document manifest persisted atomically to `manifest.json`.
public struct ScanDocument: Codable, Hashable, Sendable, Identifiable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var id: UUID
    public var title: String
    public var kind: DocumentKind
    public var createdAt: Date
    public var updatedAt: Date
    public var pages: [ScannedPage]
    /// Durable deletion tombstones so crash recovery NEVER resurrects an intentionally deleted page (P0.4).
    public var deletedPageIDs: Set<UUID>
    public var receiptInfo: ExtractedReceiptInfo?
    public var contactInfo: ExtractedContactInfo?
    /// Non-nil when soft-deleted into the 30-day recoverable Trash Archive.
    public var trashedAt: Date?

    public init(
        id: UUID = UUID(),
        title: String = "Untitled Scan",
        kind: DocumentKind = .document,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        pages: [ScannedPage] = [],
        deletedPageIDs: Set<UUID> = [],
        receiptInfo: ExtractedReceiptInfo? = nil,
        contactInfo: ExtractedContactInfo? = nil,
        trashedAt: Date? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.title = title
        self.kind = kind
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.pages = pages
        self.deletedPageIDs = deletedPageIDs
        self.receiptInfo = receiptInfo
        self.contactInfo = contactInfo
        self.trashedAt = trashedAt
    }

    public var isTrashed: Bool {
        trashedAt != nil
    }
}

public struct PDFExportOptions: Hashable, Sendable {
    public var paperSize: PaperSize
    public var includeSearchableText: Bool
    /// Place front+back of a 2-page card document cleanly on ONE printable sheet without upscaling.
    public var combineDualSidedCardOnOneSheet: Bool
    public var maxLongEdgePixels: Int
    public var jpegQuality: Double
    public var userPassword: String?

    public init(
        paperSize: PaperSize = .usLetter,
        includeSearchableText: Bool = true,
        combineDualSidedCardOnOneSheet: Bool = true,
        maxLongEdgePixels: Int = 2800,
        jpegQuality: Double = 0.82,
        userPassword: String? = nil
    ) {
        self.paperSize = paperSize
        self.includeSearchableText = includeSearchableText
        self.combineDualSidedCardOnOneSheet = combineDualSidedCardOnOneSheet
        self.maxLongEdgePixels = max(800, min(4200, maxLongEdgePixels))
        self.jpegQuality = max(0.35, min(0.98, jpegQuality))
        self.userPassword = (userPassword?.isEmpty == true) ? nil : userPassword
    }
}
