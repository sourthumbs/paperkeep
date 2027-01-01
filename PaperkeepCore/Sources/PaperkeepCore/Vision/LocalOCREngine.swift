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

    /// Detect the exact document quadrilateral directly on the upright still image (P0.1).
    /// Eliminates video-preview vs still-photo FOV, aspect-ratio, EXIF, and shutter-lag drift.
    /// Uses dual-detector validation (`VNDetectDocumentSegmentationRequest` + strict rectangular
    /// `VNDetectRectanglesRequest` fallback) and `CoordinateMath.validateAndRegularizeQuad` with
    /// outward safety padding so skewed detections NEVER cut off part of a book or screen.
    /// Returns `nil` when uncertain so callers safely preserve the full frame.
    public static func detectDocumentQuad(imageURL: URL, maxLongEdge: Int = 1400) -> NormalizedQuad? {
        guard let uprightCG = loadBoundedUprightCGImage(url: imageURL, maxLongEdge: maxLongEdge) else {
            return nil
        }
        let imageAspect = Double(uprightCG.width) / Double(max(1, uprightCG.height))
        let handler = VNImageRequestHandler(cgImage: uprightCG, orientation: .up, options: [:])

        let segRequest = VNDetectDocumentSegmentationRequest()
        if (try? handler.perform([segRequest])) != nil,
           let obs = segRequest.results?.first,
           obs.confidence >= 0.78 {
            let raw = NormalizedQuad(
                topLeft: NormalizedPoint(x: obs.topLeft.x, y: obs.topLeft.y),
                topRight: NormalizedPoint(x: obs.topRight.x, y: obs.topRight.y),
                bottomRight: NormalizedPoint(x: obs.bottomRight.x, y: obs.bottomRight.y),
                bottomLeft: NormalizedPoint(x: obs.bottomLeft.x, y: obs.bottomLeft.y)
            )
            if let clean = CoordinateMath.validateAndRegularizeQuad(
                raw,
                imageAspect: imageAspect,
                minArea: 0.16,
                maxCornerAngleDeviationDegrees: 18.0,
                maxOppositeSideRatio: 1.25,
                outwardPadding: 0.002
            ) {
                return clean
            }
        }

        // Strict rectangular fallback (handles computer monitors & open book spreads much more cleanly!)
        let rectRequest = VNDetectRectanglesRequest()
        rectRequest.maximumObservations = 1
        rectRequest.minimumConfidence = 0.75
        rectRequest.minimumAspectRatio = 0.35
        rectRequest.maximumAspectRatio = 1.0
        rectRequest.quadratureTolerance = 16.0
        rectRequest.minimumSize = 0.25
        if (try? handler.perform([rectRequest])) != nil,
           let obs = rectRequest.results?.first {
            let raw = NormalizedQuad(
                topLeft: NormalizedPoint(x: obs.topLeft.x, y: obs.topLeft.y),
                topRight: NormalizedPoint(x: obs.topRight.x, y: obs.topRight.y),
                bottomRight: NormalizedPoint(x: obs.bottomRight.x, y: obs.bottomRight.y),
                bottomLeft: NormalizedPoint(x: obs.bottomLeft.x, y: obs.bottomLeft.y)
            )
            if let clean = CoordinateMath.validateAndRegularizeQuad(
                raw,
                imageAspect: imageAspect,
                minArea: 0.16,
                maxCornerAngleDeviationDegrees: 18.0,
                maxOppositeSideRatio: 1.25,
                outwardPadding: 0.002
            ) {
                return clean
            }
        }

        return nil
    }

    /// Re-encode a bounded upright CGImage to an in-memory JPEG DataProvider so CGPDFContext
    /// streams compressed `/DCTDecode` bytes straight to disk instead of pinning huge RGBA buffers in RAM!
    public static func makePDFStreamableJPEGImage(url: URL, maxLongEdge: Int, quality: Double) -> CGImage? {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let tiffDict = props?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let orientation = (props?[kCGImagePropertyOrientation] as? Int)
            ?? (tiffDict?[kCGImagePropertyTIFFOrientation] as? Int)
            ?? 1
        let colorModel = (props?[kCGImagePropertyColorModel] as? String) ?? ""
        let hasAlpha = (props?[kCGImagePropertyHasAlpha] as? Bool) ?? false
        let uti = CGImageSourceGetType(src) as String?

        // Strict passthrough eligibility (P1.1): upright (EXIF 1), RGB (no CMYK), opaque JPEG within maxLongEdge.
        if uti == "public.jpeg",
           orientation == 1,
           colorModel == (kCGImagePropertyColorModelRGB as String),
           !hasAlpha,
           max(w, h) > 0,
           max(w, h) <= maxLongEdge,
           let provider = CGDataProvider(url: url as CFURL),
           let direct = CGImage(
               jpegDataProviderSource: provider,
               decode: nil,
               shouldInterpolate: true,
               intent: .defaultIntent
           ) {
            return direct
        }

        // Otherwise normalize orientation, convert CMYK/HEIC to sRGB, and composite transparent PNGs on solid white!
        guard let decoded = loadBoundedUprightCGImage(url: url, maxLongEdge: maxLongEdge) else { return nil }
        let nw = decoded.width
        let nh = decoded.height
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let cg: CGImage
        if let ctx = CGContext(
            data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
            space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) {
            ctx.setFillColor(CGColor(colorSpace: srgb, components: [1, 1, 1, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: nw, height: nh))
            ctx.draw(decoded, in: CGRect(x: 0, y: 0, width: nw, height: nh))
            cg = ctx.makeImage() ?? decoded
        } else {
            cg = decoded
        }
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
