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

/// Curated high-contrast signature ink swatch + canonical opaque sRGB `#RRGGBB` helpers.
public struct SignatureInkSwatch: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let hex: String

    public init(name: String, hex: String) {
        self.id = hex
        self.name = name
        self.hex = hex
    }

    public static let curated: [SignatureInkSwatch] = [
        SignatureInkSwatch(name: "Black", hex: "#161616"),
        SignatureInkSwatch(name: "Royal Blue", hex: "#1646A0"),
        SignatureInkSwatch(name: "Forest Green", hex: "#145C38"),
        SignatureInkSwatch(name: "Crimson Red", hex: "#A21D32"),
        SignatureInkSwatch(name: "Deep Purple", hex: "#59288C"),
    ]

    /// Parse `#RRGGBB` into normalized sRGB `(r, g, b)` channels (0...1). Defaults to archival black-navy `#161616`.
    public static func parseSRGBHex(_ hex: String) -> (r: Double, g: Double, b: Double) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else {
            return (0.086, 0.086, 0.086)
        }
        let r = Double((val >> 16) & 0xFF) / 255.0
        let g = Double((val >> 8) & 0xFF) / 255.0
        let b = Double(val & 0xFF) / 255.0
        return (r, g, b)
    }

    /// Quantize normalized sRGB channels (0...1) into canonical uppercase `#RRGGBB`.
    public static func formatSRGBHex(r: Double, g: Double, b: Double) -> String {
        let ri = Int((min(1.0, max(0.0, r)) * 255.0).rounded())
        let gi = Int((min(1.0, max(0.0, g)) * 255.0).rounded())
        let bi = Int((min(1.0, max(0.0, b)) * 255.0).rounded())
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }

    /// True WCAG 2.1 linearized sRGB relative luminance against white paper; warns when contrast < 3.0:1.
    public static func isLowContrastOnWhite(_ hex: String) -> Bool {
        let c = parseSRGBHex(hex)
        func linearize(_ v: Double) -> Double {
            v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
        }
        let lum = 0.2126 * linearize(c.r) + 0.7152 * linearize(c.g) + 0.0722 * linearize(c.b)
        let ratio = (1.0 + 0.05) / (lum + 0.05)
        return ratio < 3.0
    }
}

/// Nondestructive per-page image adjustments (Exposure, Contrast, Shadows, Highlights, Sharpness, Warmth, Saturation).
public struct PageAdjustments: Codable, Hashable, Sendable {
    /// Exposure compensation in EV (`-2.0 ... +2.0`, neutral `0.0`).
    public var exposureEV: Double
    /// Contrast multiplier (`0.5 ... 1.8`, neutral `1.0`).
    public var contrast: Double
    /// Shadow lift (`0.0 ... 1.0`, neutral `0.0`).
    public var shadowLift: Double
    /// Highlight recovery (`0.0 ... 1.0`, neutral `0.0`).
    public var highlightRecovery: Double
    /// Luminance sharpening (`0.0 ... 1.0`, neutral `0.0`).
    public var sharpness: Double
    /// White-balance warmth shift (`-1.0` cool ... `+1.0` warm, neutral `0.0`).
    public var warmth: Double
    /// Color saturation (`0.0` grayscale ... `1.5` vivid, neutral `1.0`).
    public var saturation: Double

    public static let neutral = PageAdjustments()

    public init(
        exposureEV: Double = 0.0,
        contrast: Double = 1.0,
        shadowLift: Double = 0.0,
        highlightRecovery: Double = 0.0,
        sharpness: Double = 0.0,
        warmth: Double = 0.0,
        saturation: Double = 1.0
    ) {
        self.exposureEV = min(2.0, max(-2.0, exposureEV))
        self.contrast = min(1.8, max(0.5, contrast))
        self.shadowLift = min(1.0, max(0.0, shadowLift))
        self.highlightRecovery = min(1.0, max(0.0, highlightRecovery))
        self.sharpness = min(1.0, max(0.0, sharpness))
        self.warmth = min(1.0, max(-1.0, warmth))
        self.saturation = min(1.5, max(0.0, saturation))
    }

    public var isNeutral: Bool {
        abs(exposureEV) < 0.005 &&
        abs(contrast - 1.0) < 0.005 &&
        shadowLift < 0.005 &&
        highlightRecovery < 0.005 &&
        sharpness < 0.005 &&
        abs(warmth) < 0.005 &&
        abs(saturation - 1.0) < 0.005
    }
}

/// Nondestructive edit specification for a single scanned or imported page.
public struct PageEdits: Codable, Hashable, Sendable {
    public var cropQuad: NormalizedQuad
    /// Clockwise quarter turns: 0, 90, 180, 270.
    public var rotationDegrees: Int
    public var enhancement: EnhancementPreset
    public var adjustments: PageAdjustments
    public var signatures: [SignaturePlacement]
    /// Increments whenever geometry (crop/rotation) or appearance (preset/adjustments) changes.
    public var processingRevision: Int

    public init(
        cropQuad: NormalizedQuad = .fullFrame,
        rotationDegrees: Int = 0,
        enhancement: EnhancementPreset = .auto,
        adjustments: PageAdjustments = .neutral,
        signatures: [SignaturePlacement] = [],
        processingRevision: Int = 1
    ) {
        self.cropQuad = cropQuad
        self.rotationDegrees = ((rotationDegrees % 360) + 360) % 360
        self.enhancement = enhancement
        self.adjustments = adjustments
        self.signatures = signatures
        self.processingRevision = processingRevision
    }

    private enum CodingKeys: String, CodingKey {
        case cropQuad, rotationDegrees, enhancement, adjustments, signatures, processingRevision
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.cropQuad = try c.decodeIfPresent(NormalizedQuad.self, forKey: .cropQuad) ?? .fullFrame
        let rawRot = try c.decodeIfPresent(Int.self, forKey: .rotationDegrees) ?? 0
        self.rotationDegrees = ((rawRot % 360) + 360) % 360
        self.enhancement = try c.decodeIfPresent(EnhancementPreset.self, forKey: .enhancement) ?? .auto
        self.adjustments = try c.decodeIfPresent(PageAdjustments.self, forKey: .adjustments) ?? .neutral
        self.signatures = try c.decodeIfPresent([SignaturePlacement].self, forKey: .signatures) ?? []
        self.processingRevision = try c.decodeIfPresent(Int.self, forKey: .processingRevision) ?? 1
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
    /// Unique transaction identity of the exact Move-to-Trash operation (M9.1 P1.1), cleared on restore!
    public var trashTransactionID: UUID?
    /// Monotonic Trash lifecycle revision incremented on every trash or restore transition (M9.2 P0.6),
    /// binding batch-trash journal replay so an explicitly restored scan can NEVER be re-trashed!
    public var trashLifecycleRevision: Int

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
        trashedAt: Date? = nil,
        trashTransactionID: UUID? = nil,
        trashLifecycleRevision: Int = 0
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
        self.trashTransactionID = trashTransactionID
        self.trashLifecycleRevision = trashLifecycleRevision
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, title, kind, createdAt, updatedAt, pages, deletedPageIDs, receiptInfo, contactInfo, trashedAt, trashTransactionID, trashLifecycleRevision
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        self.id = try c.decode(UUID.self, forKey: .id)
        self.title = try c.decode(String.self, forKey: .title)
        self.kind = try c.decodeIfPresent(DocumentKind.self, forKey: .kind) ?? .document
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
        self.updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        self.pages = try c.decodeIfPresent([ScannedPage].self, forKey: .pages) ?? []
        self.deletedPageIDs = try c.decodeIfPresent(Set<UUID>.self, forKey: .deletedPageIDs) ?? []
        self.receiptInfo = try c.decodeIfPresent(ExtractedReceiptInfo.self, forKey: .receiptInfo)
        self.contactInfo = try c.decodeIfPresent(ExtractedContactInfo.self, forKey: .contactInfo)
        self.trashedAt = try c.decodeIfPresent(Date.self, forKey: .trashedAt)
        self.trashTransactionID = try c.decodeIfPresent(UUID.self, forKey: .trashTransactionID)
        self.trashLifecycleRevision = try c.decodeIfPresent(Int.self, forKey: .trashLifecycleRevision) ?? 0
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
