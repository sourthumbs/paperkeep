import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// Nondestructive, conservative CoreImage document processor (works identically on iOS & macOS!).
/// - Applies exact EXIF orientation normalization first.
/// - Physically crops & perspective-corrects (`CIPerspectiveCorrection`) so excluded pixels are
///   permanently absent from derived export assets (P0.3 privacy invariant!).
/// - Preserves colored ink, faint pencil, highlighter marks, and thermal receipts via conservative
///   enhancement presets rather than destructive hard binarization.
public enum ImageProcessingEngine {

    public enum ProcessingError: Error, LocalizedError, Sendable {
        case unreadableSource(URL)
        case renderFailed
        case encodeFailed

        public var errorDescription: String? {
            switch self {
            case .unreadableSource: return "Could not read the scanned photograph."
            case .renderFailed: return "Could not process the scanned page."
            case .encodeFailed: return "Could not save the processed page."
            }
        }
    }

    /// Long-lived shared CoreImage context with bounded caching (avoid recreating per page!).
    private static let ciContext: CIContext = {
        CIContext(options: [
            .cacheIntermediates: false,
            .priorityRequestLow: false,
        ])
    }()

    public struct ProcessedPageOutput: Sendable {
        public var jpegData: Data
        public var thumbnailData: Data
        public var pixelWidth: Int
        public var pixelHeight: Int
    }

    /// Render a canonical upright, physically cropped, rotated, enhanced JPEG + small thumbnail from an original asset.
    public static func processPage(
        originalURL: URL,
        edits: PageEdits,
        maxLongEdge: Int = 2800,
        thumbnailMaxEdge: Int = 420,
        jpegQuality: Double = 0.86
    ) throws -> ProcessedPageOutput {
        try autoreleasepool {
            guard let baseCG = LocalOCREngine.loadBoundedUprightCGImage(url: originalURL, maxLongEdge: maxLongEdge) else {
                throw ProcessingError.unreadableSource(originalURL)
            }
            var image = CIImage(cgImage: baseCG)
            let w = image.extent.width
            let h = image.extent.height

            // 1. Physical perspective crop (Vision bottom-left normalized coords == CIImage bottom-left coords!).
            if edits.cropQuad != .fullFrame && CoordinateMath.quadArea(edits.cropQuad) > 0.01 {
                let q = edits.cropQuad
                if let persp = CIFilter(name: "CIPerspectiveCorrection") {
                    persp.setValue(image, forKey: kCIInputImageKey)
                    persp.setValue(CIVector(x: q.topLeft.x * w, y: q.topLeft.y * h), forKey: "inputTopLeft")
                    persp.setValue(CIVector(x: q.topRight.x * w, y: q.topRight.y * h), forKey: "inputTopRight")
                    persp.setValue(CIVector(x: q.bottomRight.x * w, y: q.bottomRight.y * h), forKey: "inputBottomRight")
                    persp.setValue(CIVector(x: q.bottomLeft.x * w, y: q.bottomLeft.y * h), forKey: "inputBottomLeft")
                    if let out = persp.outputImage, out.extent.width >= 16, out.extent.height >= 16 {
                        image = out.transformed(by: CGAffineTransform(translationX: -out.extent.origin.x, y: -out.extent.origin.y))
                    }
                }
            }

            // 2. Clockwise quarter-turn rotation.
            let rot = ((edits.rotationDegrees % 360) + 360) % 360
            switch rot {
            case 90:
                image = image.oriented(.right)
            case 180:
                image = image.oriented(.down)
            case 270:
                image = image.oriented(.left)
            default:
                break
            }
            if image.extent.origin != .zero {
                image = image.transformed(by: CGAffineTransform(translationX: -image.extent.origin.x, y: -image.extent.origin.y))
            }

            // 3. Conservative readability enhancement (preserves colored ink, stamps & faint pencil!).
            image = applyEnhancement(edits.enhancement, to: image)

            // 4. Composite over opaque white so transparent PNGs never turn black in JPEG!
            let whiteBG = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 1)).cropped(to: image.extent)
            image = image.composited(over: whiteBG)

            guard let rendered = ciContext.createCGImage(image, from: image.extent) else {
                throw ProcessingError.renderFailed
            }

            let jpegData = try encodeJPEG(rendered, quality: jpegQuality)
            let thumbCG = downsampleCGImage(rendered, maxLongEdge: thumbnailMaxEdge) ?? rendered
            let thumbData = try encodeJPEG(thumbCG, quality: 0.72)

            return ProcessedPageOutput(
                jpegData: jpegData,
                thumbnailData: thumbData,
                pixelWidth: rendered.width,
                pixelHeight: rendered.height
            )
        }
    }

    /// Split a 2-page book spread cleanly into two independent perspective-corrected pages.
    public static func splitBookSpreadPage(
        originalURL: URL,
        outerQuad: NormalizedQuad,
        gutterFraction: Double = 0.5,
        enhancement: EnhancementPreset = .auto
    ) throws -> (left: ProcessedPageOutput, right: ProcessedPageOutput) {
        let (leftQ, rightQ) = CoordinateMath.splitBookSpread(outerQuad, gutterFraction: gutterFraction)
        let leftOut = try processPage(originalURL: originalURL, edits: PageEdits(cropQuad: leftQ, enhancement: enhancement))
        let rightOut = try processPage(originalURL: originalURL, edits: PageEdits(cropQuad: rightQ, enhancement: enhancement))
        return (leftOut, rightOut)
    }

    private static func applyEnhancement(_ preset: EnhancementPreset, to input: CIImage) -> CIImage {
        switch preset {
        case .colorOriginal:
            return input
        case .auto:
            // Gentle shadow lift + crisp contrast without blowing out colored stamps or pencil notes!
            var img = input
            if let f = CIFilter(name: "CIHighlightShadowAdjust") {
                f.setValue(img, forKey: kCIInputImageKey)
                f.setValue(0.28, forKey: "inputShadowAmount")
                f.setValue(0.95, forKey: "inputHighlightAmount")
                if let o = f.outputImage { img = o }
            }
            if let c = CIFilter(name: "CIColorControls") {
                c.setValue(img, forKey: kCIInputImageKey)
                c.setValue(1.12, forKey: kCIInputContrastKey)
                c.setValue(0.02, forKey: kCIInputBrightnessKey)
                c.setValue(0.95, forKey: kCIInputSaturationKey)
                if let o = c.outputImage { img = o }
            }
            return img
        case .crispDocument:
            var img = input
            if let f = CIFilter(name: "CIHighlightShadowAdjust") {
                f.setValue(img, forKey: kCIInputImageKey)
                f.setValue(0.45, forKey: "inputShadowAmount")
                f.setValue(1.0, forKey: "inputHighlightAmount")
                if let o = f.outputImage { img = o }
            }
            if let c = CIFilter(name: "CIColorControls") {
                c.setValue(img, forKey: kCIInputImageKey)
                c.setValue(1.32, forKey: kCIInputContrastKey)
                c.setValue(0.05, forKey: kCIInputBrightnessKey)
                c.setValue(0.85, forKey: kCIInputSaturationKey)
                if let o = c.outputImage { img = o }
            }
            if let sh = CIFilter(name: "CISharpenLuminance") {
                sh.setValue(img, forKey: kCIInputImageKey)
                sh.setValue(0.4, forKey: kCIInputSharpnessKey)
                if let o = sh.outputImage { img = o }
            }
            return img
        case .whiteboard:
            var img = input
            if let c = CIFilter(name: "CIColorControls") {
                c.setValue(img, forKey: kCIInputImageKey)
                c.setValue(1.28, forKey: kCIInputContrastKey)
                c.setValue(0.06, forKey: kCIInputBrightnessKey)
                c.setValue(1.30, forKey: kCIInputSaturationKey) // Preserve colored dry-erase markers!
                if let o = c.outputImage { img = o }
            }
            return img
        case .grayscale:
            var img = input
            if let c = CIFilter(name: "CIColorControls") {
                c.setValue(img, forKey: kCIInputImageKey)
                c.setValue(0.0, forKey: kCIInputSaturationKey)
                c.setValue(1.25, forKey: kCIInputContrastKey)
                c.setValue(0.04, forKey: kCIInputBrightnessKey)
                if let o = c.outputImage { img = o }
            }
            return img
        }
    }

    private static func downsampleCGImage(_ cg: CGImage, maxLongEdge: Int) -> CGImage? {
        let maxDim = max(cg.width, cg.height)
        guard maxDim > maxLongEdge else { return cg }
        let scale = CGFloat(maxLongEdge) / CGFloat(maxDim)
        let nw = max(1, Int(CGFloat(cg.width) * scale))
        let nh = max(1, Int(CGFloat(cg.height) * scale))
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        return ctx.makeImage()
    }

    private static func encodeJPEG(_ cg: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            throw ProcessingError.encodeFailed
        }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ProcessingError.encodeFailed
        }
        return data as Data
    }
}
