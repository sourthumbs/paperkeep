import CoreGraphics
import Foundation
import ImageIO
import Vision

/// 100% on-device Apple Vision OCR engine with normalized word & line bounding boxes.
/// Never sends any data off-device, never retains full bitmaps across pages.
public enum LocalOCREngine {

    public enum OCRError: Error, LocalizedError, Sendable {
        case unreadableImage(URL)
        case visionFailed(String)

        public var errorDescription: String? {
            switch self {
            case .unreadableImage: return "Could not open scanned image for text reading."
            case .visionFailed(let msg): return "Text recognition error: \(msg)"
            }
        }
    }

    /// Run accurate on-device Vision OCR on a single upright image file on disk.
    /// Downsamples giant inputs cleanly via ImageIO before Vision so 48MP photos stay memory-bounded.
    public static func recognizeText(
        imageURL: URL,
        processingRevision: Int,
        recognitionLanguages: [String] = [],
        maxLongEdgePixels: Int = 2800
    ) throws -> OCRPageRecord {
        guard let cgImage = loadBoundedUprightCGImage(url: imageURL, maxLongEdge: maxLongEdgePixels) else {
            throw OCRError.unreadableImage(imageURL)
        }
        return try recognizeText(
            cgImage: cgImage,
            processingRevision: processingRevision,
            recognitionLanguages: recognitionLanguages
        )
    }

    /// Run accurate on-device Vision OCR on an upright CGImage.
    public static func recognizeText(
        cgImage: CGImage,
        processingRevision: Int,
        recognitionLanguages: [String] = []
    ) throws -> OCRPageRecord {
        var lineRecords: [OCRLineRecord] = []
        var capturedError: Error?

        let request = VNRecognizeTextRequest { req, err in
            if let err {
                capturedError = err
                return
            }
            guard let observations = req.results as? [VNRecognizedTextObservation] else { return }
            for obs in observations {
                guard let top = obs.topCandidates(1).first else { continue }
                let str = top.string
                let lineBox = NormalizedRect(
                    x: obs.boundingBox.origin.x,
                    y: obs.boundingBox.origin.y,
                    width: obs.boundingBox.size.width,
                    height: obs.boundingBox.size.height
                )
                guard lineBox.isValid else { continue }

                // Extract word-level bounding boxes for accurate PDF selection & copying!
                var wordBoxes: [OCRWordBox] = []
                let nsStr = str as NSString
                nsStr.enumerateSubstrings(
                    in: NSRange(location: 0, length: nsStr.length),
                    options: [.byWords]
                ) { sub, subRange, _, _ in
                    guard let word = sub, !word.isEmpty,
                          let swiftRange = Range(subRange, in: str),
                          let rectObs = try? top.boundingBox(for: swiftRange) else {
                        return
                    }
                    let wb = NormalizedRect(
                        x: rectObs.boundingBox.origin.x,
                        y: rectObs.boundingBox.origin.y,
                        width: rectObs.boundingBox.size.width,
                        height: rectObs.boundingBox.size.height
                    )
                    if wb.isValid {
                        wordBoxes.append(OCRWordBox(text: word, box: wb, confidence: Double(top.confidence)))
                    }
                }
                lineRecords.append(
                    OCRLineRecord(
                        text: str,
                        box: lineBox,
                        confidence: Double(top.confidence),
                        words: wordBoxes
                    )
                )
            }
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if #available(iOS 16.0, macOS 13.0, *) {
            request.automaticallyDetectsLanguage = recognitionLanguages.isEmpty
        }
        if !recognitionLanguages.isEmpty {
            request.recognitionLanguages = recognitionLanguages
        }

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw OCRError.visionFailed(error.localizedDescription)
        }
        if let err = capturedError {
            throw OCRError.visionFailed(err.localizedDescription)
        }

        // Reading order: top-to-bottom (higher y first in bottom-left coords), then left-to-right.
        let sortedLines = lineRecords.sorted { a, b in
            if abs(a.box.y - b.box.y) > 0.015 {
                return a.box.y > b.box.y
            }
            return a.box.x < b.box.x
        }

        return OCRPageRecord(
            processingRevision: processingRevision,
            lines: sortedLines,
            detectedLanguages: recognitionLanguages
        )
    }

    /// Bounded ImageIO decoder applying EXIF orientation immediately without caching bitmaps in global ImageIO RAM!
    public static func loadBoundedUprightCGImage(url: URL, maxLongEdge: Int) -> CGImage? {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxLongEdge),
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Re-encode a bounded upright CGImage to an in-memory JPEG DataProvider so CGPDFContext
    /// streams compressed `/DCTDecode` bytes straight to disk instead of pinning huge RGBA buffers in RAM!
    public static func makePDFStreamableJPEGImage(url: URL, maxLongEdge: Int, quality: Double) -> CGImage? {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let orientation = (props?[kCGImagePropertyOrientation] as? Int) ?? 1
        let uti = CGImageSourceGetType(src) as String?

        // Fast zero-decode passthrough when already upright JPEG within maxLongEdge!
        if uti == "public.jpeg", orientation == 1, max(w, h) > 0, max(w, h) <= maxLongEdge,
           let provider = CGDataProvider(url: url as CFURL),
           let direct = CGImage(
               jpegDataProviderSource: provider,
               decode: nil,
               shouldInterpolate: true,
               intent: .defaultIntent
           ) {
            return direct
        }

        // Otherwise downsample cleanly once, compress to compact JPEG bytes, and wrap in CGDataProvider.
        guard let cg = loadBoundedUprightCGImage(url: url, maxLongEdge: maxLongEdge) else { return nil }
        let jpegData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(jpegData, "public.jpeg" as CFString, 1, nil) else {
            return cg
        }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest),
              let provider = CGDataProvider(data: jpegData as CFData),
              let compressed = CGImage(
                  jpegDataProviderSource: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return cg
        }
        return compressed
    }
}
