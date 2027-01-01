import Foundation
import ImageIO
import PDFKit
import PaperkeepCore
import UniformTypeIdentifiers
import UIKit

public enum DocumentImportError: Error, LocalizedError, Equatable, Sendable {
    case unreadableFile
    case passwordProtectedPDF
    case emptyPDF
    case unsupportedFormat
    case tooManyPages(Int)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "Paperkeep could not open this file. It may be damaged or incomplete."
        case .passwordProtectedPDF:
            return "This PDF is locked with a password. Please unlock it first before importing."
        case .emptyPDF:
            return "This PDF does not contain any pages."
        case .unsupportedFormat:
            return "Please choose a photo or a PDF file."
        case .tooManyPages(let maxPages):
            return "Paperkeep imports up to \(maxPages) pages at a time to keep your device fast."
        }
    }
}

public struct ImportedPagePayload: Sendable {
    public let data: Data
    public let fileExtension: String
    public let sourceKind: PageSourceKind
    public let sourcePDFPageIndex: Int?
    public let pixelWidth: Int?
    public let pixelHeight: Int?
    public let thumbnailData: Data?
    public let embeddedPDFText: String?

    public init(
        data: Data,
        fileExtension: String,
        sourceKind: PageSourceKind,
        sourcePDFPageIndex: Int? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        thumbnailData: Data? = nil,
        embeddedPDFText: String? = nil
    ) {
        self.data = data
        self.fileExtension = fileExtension
        self.sourceKind = sourceKind
        self.sourcePDFPageIndex = sourcePDFPageIndex
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.thumbnailData = thumbnailData
        self.embeddedPDFText = embeddedPDFText
    }
}

/// Safe, memory-bounded importer for Photos and existing PDFs.
/// - Preserves original PDF pages as vector 1-page PDFs (`.pdfImport`) so unedited text & vector graphics stay razor-sharp.
/// - Safely handles security-scoped URLs, corrupt files, and password-locked PDFs.
public enum DocumentImporter {
    public static let maxImportedPDFPages = 200

    public static func importFile(at url: URL) throws -> (suggestedTitle: String, pages: [ImportedPagePayload]) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        let title = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.lowercased()
        let contentType = UTType(filenameExtension: ext)

        if contentType?.conforms(to: .pdf) == true || ext == "pdf" {
            let pages = try importPDF(at: url)
            return (title.isEmpty ? "Imported PDF" : title, pages)
        }

        if contentType?.conforms(to: .image) == true || ["jpg", "jpeg", "png", "heic", "heif", "webp", "tif", "tiff"].contains(ext) {
            let data = try Data(contentsOf: url)
            let page = try importImageData(data, fileExtension: ext.isEmpty ? "jpg" : ext)
            return (title.isEmpty ? "Imported Photo" : title, [page])
        }

        throw DocumentImportError.unsupportedFormat
    }

    public static func importImageData(_ data: Data, fileExtension: String = "jpg") throws -> ImportedPagePayload {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0 else {
            throw DocumentImportError.unreadableFile
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let width = props?[kCGImagePropertyPixelWidth] as? Int
        let height = props?[kCGImagePropertyPixelHeight] as? Int
        return ImportedPagePayload(
            data: data,
            fileExtension: fileExtension,
            sourceKind: .photoImport,
            pixelWidth: width,
            pixelHeight: height
        )
    }

    public static func importPDF(at url: URL) throws -> [ImportedPagePayload] {
        guard let pdf = PDFDocument(url: url) else {
            throw DocumentImportError.unreadableFile
        }
        if pdf.isLocked {
            throw DocumentImportError.passwordProtectedPDF
        }
        let count = pdf.pageCount
        guard count > 0 else {
            throw DocumentImportError.emptyPDF
        }
        guard count <= maxImportedPDFPages else {
            throw DocumentImportError.tooManyPages(maxImportedPDFPages)
        }

        var payloads: [ImportedPagePayload] = []
        payloads.reserveCapacity(count)

        for idx in 0..<count {
            try autoreleasepool {
                guard let page = pdf.page(at: idx) else {
                    throw DocumentImportError.unreadableFile
                }
                let singleDoc = PDFDocument()
                singleDoc.insert(page, at: 0)
                guard let singleBytes = singleDoc.dataRepresentation(), !singleBytes.isEmpty else {
                    throw DocumentImportError.unreadableFile
                }
                let thumb = page.thumbnail(of: CGSize(width: 960, height: 1280), for: .cropBox)
                let thumbData = thumb.jpegData(compressionQuality: 0.78)
                let bounds = page.bounds(for: .cropBox)
                let rot = abs(page.rotation) % 360
                let swapped = (rot == 90 || rot == 270)
                let w = Int(swapped ? bounds.height : bounds.width)
                let h = Int(swapped ? bounds.width : bounds.height)
                let text = page.string?.trimmingCharacters(in: .whitespacesAndNewlines)

                payloads.append(ImportedPagePayload(
                    data: singleBytes,
                    fileExtension: "pdf",
                    sourceKind: .pdfImport,
                    sourcePDFPageIndex: 0,
                    pixelWidth: max(1, w),
                    pixelHeight: max(1, h),
                    thumbnailData: thumbData,
                    embeddedPDFText: (text?.isEmpty == false) ? text : nil
                ))
            }
        }
        return payloads
    }
}
