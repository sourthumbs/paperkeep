import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// Nondestructive, conservative CoreImage document processor (works identically on iOS & macOS!).
/// - Applies exact EXIF orientation normalization first.
/// - Physically crops & perspective-corrects (`CIPerspectiveCorrection`) so excluded pixels are
///   permanently absent from derived export assets (P0.3 privacy invariant!).
/// - Applies conservative outer dead-border trimming when a perspective crop leaves uniform
///   empty outer background, without ever cutting into text, page numbers, or faint pencil!
/// - Applies EnhancementPreset + granular non-destructive `PageAdjustments` in canonical order:
///   White Balance -> Exposure -> Shadow/Highlight Recovery -> Contrast/Saturation -> Sharpness -> sRGB Composite.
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

    /// Render a canonical upright, physically cropped, rotated, enhanced & adjusted JPEG + small thumbnail.
    public static func processPage(
        originalURL: URL,
        edits: PageEdits,
        maxLongEdge: Int = 2800,
        thumbnailMaxEdge: Int = 420,
        jpegQuality: Double = 0.86,
        trimDeadOuterMargin: Bool = false
    ) throws -> ProcessedPageOutput {
        try autoreleasepool {
            guard let baseCG = LocalOCREngine.loadBoundedUprightCGImage(url: originalURL, maxLongEdge: maxLongEdge) else {
                throw ProcessingError.unreadableSource(originalURL)
            }
            var image = buildGeometryCorrectedImage(from: baseCG, edits: edits)

            // Conservative post-warp dead-border trim ONLY on auto-cropped camera pages (never if user manually zoomed in tight)
            if trimDeadOuterMargin && edits.cropQuad != .fullFrame {
                if let trimmedExtent = computeSafeOuterBorderTrimRect(for: image) {
                    image = image.cropped(to: trimmedExtent)
                    image = image.transformed(by: CGAffineTransform(translationX: -image.extent.origin.x, y: -image.extent.origin.y))
                }
            }

            // Apply preset + granular non-destructive adjustments in Astra's canonical color order
            image = applyAppearancePipeline(preset: edits.enhancement, adjustments: edits.adjustments, to: image)

            // Composite over opaque white so transparent PNGs never turn black in JPEG!
            let whiteBG = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 1)).cropped(to: image.extent)
            image = image.composited(over: whiteBG)

            let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            guard let rendered = ciContext.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: srgb) else {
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

    /// Fast bounded live preview renderer (~1200px) for interactive Exposure/Contrast/Shadows/Sharpness sliders!
    /// Never writes to disk and never touches OCR or Undo stacks during slider drags.
    public static func renderAdjustmentPreview(
        originalURL: URL,
        edits: PageEdits,
        maxLongEdge: Int = 1200
    ) throws -> CGImage {
        try autoreleasepool {
            guard let baseCG = LocalOCREngine.loadBoundedUprightCGImage(url: originalURL, maxLongEdge: maxLongEdge) else {
                throw ProcessingError.unreadableSource(originalURL)
            }
            var image = buildGeometryCorrectedImage(from: baseCG, edits: edits)
            image = applyAppearancePipeline(preset: edits.enhancement, adjustments: edits.adjustments, to: image)
            let whiteBG = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 1)).cropped(to: image.extent)
            image = image.composited(over: whiteBG)
            let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            guard let cg = ciContext.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: srgb) else {
                throw ProcessingError.renderFailed
            }
            return cg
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

    // MARK: - Geometry + Conservative Dead-Border Trimming

    private static func buildGeometryCorrectedImage(from baseCG: CGImage, edits: PageEdits) -> CIImage {
        var image = CIImage(cgImage: baseCG)
        let w = image.extent.width
        let h = image.extent.height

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

        let rot = ((edits.rotationDegrees % 360) + 360) % 360
        switch rot {
        case 90: image = image.oriented(.right)
        case 180: image = image.oriented(.down)
        case 270: image = image.oriented(.left)
        default: break
        }
        if image.extent.origin != .zero {
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.origin.x, y: -image.extent.origin.y))
        }
        return image
    }

    /// Conservatively trims ONLY uniform dead outer margins (excess background or blank outer border)
    /// while preserving a safe breathing margin (`1.6%`) around any ink, page number, rule line, or faint pencil!
    /// Never trims more than 12% per side so low-contrast pages or sparse receipts are NEVER over-cropped.
    private static func computeSafeOuterBorderTrimRect(for image: CIImage) -> CGRect? {
        let ext = image.extent
        guard ext.width >= 120, ext.height >= 120 else { return nil }

        // Render tiny 240px grayscale analysis bitmap (<1ms!)
        let maxSide: CGFloat = 240.0
        let scale = min(maxSide / ext.width, maxSide / ext.height)
        let sw = max(32, Int((ext.width * scale).rounded()))
        let sh = max(32, Int((ext.height * scale).rounded()))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: CGFloat(sw) / ext.width, y: CGFloat(sh) / ext.height))
        let grayCS = CGColorSpaceCreateDeviceGray()
        var pixels = [UInt8](repeating: 255, count: sw * sh)
        ciContext.render(scaled, toBitmap: &pixels, rowBytes: sw, bounds: CGRect(x: 0, y: 0, width: sw, height: sh), format: .L8, colorSpace: grayCS)

        // Estimate dominant paper/background brightness from the outer 4-pixel perimeter
        var borderSamples: [Int] = []
        borderSamples.reserveCapacity((sw + sh) * 2)
        for x in 0..<sw {
            borderSamples.append(Int(pixels[x]))
            borderSamples.append(Int(pixels[(sh - 1) * sw + x]))
        }
        for y in 0..<sh {
            borderSamples.append(Int(pixels[y * sw]))
            borderSamples.append(Int(pixels[y * sw + (sw - 1)]))
        }
        borderSamples.sort()
        let bgLuma = borderSamples[borderSamples.count / 2]

        // Only trim bright uniform white/paper-like or uniform desk borders (gradient < threshold & close to border tone)
        let maxTrimX = Int(Double(sw) * 0.12)
        let maxTrimY = Int(Double(sh) * 0.12)

        func rowHasContent(_ y: Int) -> Bool {
            let base = y * sw
            var diffCount = 0
            for x in 1..<(sw - 1) {
                let v = Int(pixels[base + x])
                let grad = abs(v - Int(pixels[base + x - 1]))
                if abs(v - bgLuma) > 18 || grad > 14 {
                    diffCount += 1
                    if diffCount >= 2 { return true } // Stop immediately at even tiny page numbers or thin border lines!
                }
            }
            return false
        }

        func colHasContent(_ x: Int) -> Bool {
            var diffCount = 0
            for y in 1..<(sh - 1) {
                let v = Int(pixels[y * sw + x])
                let grad = abs(v - Int(pixels[(y - 1) * sw + x]))
                if abs(v - bgLuma) > 18 || grad > 14 {
                    diffCount += 1
                    if diffCount >= 2 { return true }
                }
            }
            return false
        }

        // CIImage bitmaps render bottom-up or top-down depending on row origin; compute top/bottom symmetrically
        var topTrim = 0
        while topTrim < maxTrimY && !rowHasContent(topTrim) { topTrim += 1 }
        var botTrim = 0
        while botTrim < maxTrimY && !rowHasContent(sh - 1 - botTrim) { botTrim += 1 }
        var leftTrim = 0
        while leftTrim < maxTrimX && !colHasContent(leftTrim) { leftTrim += 1 }
        var rightTrim = 0
        while rightTrim < maxTrimX && !colHasContent(sw - 1 - rightTrim) { rightTrim += 1 }

        // Keep a generous 1.6% breathing margin so we NEVER crowd or touch text!
        let padX = max(2, Int(Double(sw) * 0.016))
        let padY = max(2, Int(Double(sh) * 0.016))
        let effTop = max(0, topTrim - padY)
        let effBot = max(0, botTrim - padY)
        let effLeft = max(0, leftTrim - padX)
        let effRight = max(0, rightTrim - padX)

        // Skip tiny <1% trims to avoid unnecessary resampling
        if effTop + effBot + effLeft + effRight < 4 { return nil }

        // In CIImage.render(toBitmap:), row 0 is the TOP of the bitmap (maxY in CIImage bottom-left coords)!
        let cropMinX = ext.minX + (CGFloat(effLeft) / CGFloat(sw)) * ext.width
        let cropMaxX = ext.maxX - (CGFloat(effRight) / CGFloat(sw)) * ext.width
        let cropMinY = ext.minY + (CGFloat(effBot) / CGFloat(sh)) * ext.height
        let cropMaxY = ext.maxY - (CGFloat(effTop) / CGFloat(sh)) * ext.height

        let newW = cropMaxX - cropMinX
        let newH = cropMaxY - cropMinY
        guard newW >= ext.width * 0.72, newH >= ext.height * 0.72 else { return nil }
        return CGRect(x: cropMinX, y: cropMinY, width: newW, height: newH)
    }

    // MARK: - Canonical Appearance Pipeline (Preset + Granular Adjustments)

    private static func applyAppearancePipeline(
        preset: EnhancementPreset,
        adjustments: PageAdjustments,
        to input: CIImage
    ) -> CIImage {
        var img = applyEnhancement(preset, to: input)
        guard !adjustments.isNeutral else { return img }

        // 1. White balance warmth (`CITemperatureAndTint`)
        if abs(adjustments.warmth) >= 0.005, let wb = CIFilter(name: "CITemperatureAndTint") {
            wb.setValue(img, forKey: kCIInputImageKey)
            wb.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
            // Shift target neutral temperature cleanly (-1 cool = 8200K target, +1 warm = 4800K target)
            let targetK = 6500.0 - adjustments.warmth * 1700.0
            wb.setValue(CIVector(x: targetK, y: 0), forKey: "inputTargetNeutral")
            if let o = wb.outputImage { img = o }
        }

        // 2. Exposure (`CIExposureAdjust`)
        if abs(adjustments.exposureEV) >= 0.005, let exp = CIFilter(name: "CIExposureAdjust") {
            exp.setValue(img, forKey: kCIInputImageKey)
            exp.setValue(adjustments.exposureEV, forKey: kCIInputEVKey)
            if let o = exp.outputImage { img = o }
        }

        // 3. Shadow Lift & Highlight Recovery (`CIHighlightShadowAdjust`: neutral highlight=1.0, shadow=0.0)
        if (adjustments.shadowLift >= 0.005 || adjustments.highlightRecovery >= 0.005),
           let hs = CIFilter(name: "CIHighlightShadowAdjust") {
            hs.setValue(img, forKey: kCIInputImageKey)
            hs.setValue(adjustments.shadowLift * 0.9, forKey: "inputShadowAmount")
            hs.setValue(max(0.2, 1.0 - adjustments.highlightRecovery * 0.7), forKey: "inputHighlightAmount")
            if let o = hs.outputImage { img = o }
        }

        // 4. Contrast & Saturation (`CIColorControls`)
        if (abs(adjustments.contrast - 1.0) >= 0.005 || abs(adjustments.saturation - 1.0) >= 0.005),
           let cc = CIFilter(name: "CIColorControls") {
            cc.setValue(img, forKey: kCIInputImageKey)
            cc.setValue(adjustments.contrast, forKey: kCIInputContrastKey)
            cc.setValue(adjustments.saturation, forKey: kCIInputSaturationKey)
            if let o = cc.outputImage { img = o }
        }

        // 5. Luminance Sharpness (`CISharpenLuminance`)
        if adjustments.sharpness >= 0.005, let sh = CIFilter(name: "CISharpenLuminance") {
            sh.setValue(img, forKey: kCIInputImageKey)
            sh.setValue(adjustments.sharpness * 1.15, forKey: kCIInputSharpnessKey)
            if let o = sh.outputImage { img = o }
        }

        return img.cropped(to: input.extent)
    }

    private static func applyEnhancement(_ preset: EnhancementPreset, to input: CIImage) -> CIImage {
        switch preset {
        case .colorOriginal:
            return input
        case .auto:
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
                c.setValue(0.03, forKey: kCIInputBrightnessKey)
                c.setValue(1.02, forKey: kCIInputSaturationKey)
                if let o = c.outputImage { img = o }
            }
            return img
        case .crispDocument:
            var img = input
            if let f = CIFilter(name: "CIHighlightShadowAdjust") {
                f.setValue(img, forKey: kCIInputImageKey)
                f.setValue(0.42, forKey: "inputShadowAmount")
                f.setValue(0.92, forKey: "inputHighlightAmount")
                if let o = f.outputImage { img = o }
            }
            if let c = CIFilter(name: "CIColorControls") {
                c.setValue(img, forKey: kCIInputImageKey)
                c.setValue(1.26, forKey: kCIInputContrastKey)
                c.setValue(0.06, forKey: kCIInputBrightnessKey)
                c.setValue(0.92, forKey: kCIInputSaturationKey)
                if let o = c.outputImage { img = o }
            }
            if let s = CIFilter(name: "CISharpenLuminance") {
                s.setValue(img, forKey: kCIInputImageKey)
                s.setValue(0.45, forKey: kCIInputSharpnessKey)
                if let o = s.outputImage { img = o }
            }
            return img
        case .whiteboard:
            var img = input
            if let c = CIFilter(name: "CIColorControls") {
                c.setValue(img, forKey: kCIInputImageKey)
                c.setValue(1.30, forKey: kCIInputContrastKey)
                c.setValue(0.07, forKey: kCIInputBrightnessKey)
                c.setValue(1.28, forKey: kCIInputSaturationKey)
                if let o = c.outputImage { img = o }
            }
            return img
        case .grayscale:
            var img = input
            if let c = CIFilter(name: "CIColorControls") {
                c.setValue(img, forKey: kCIInputImageKey)
                c.setValue(0.0, forKey: kCIInputSaturationKey)
                c.setValue(1.22, forKey: kCIInputContrastKey)
                c.setValue(0.04, forKey: kCIInputBrightnessKey)
                if let o = c.outputImage { img = o }
            }
            return img
        }
    }

    private static func encodeJPEG(_ cgImage: CGImage, quality: Double) throws -> Data {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else {
            throw ProcessingError.encodeFailed
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ProcessingError.encodeFailed
        }
        return out as Data
    }

    private static func downsampleCGImage(_ cgImage: CGImage, maxLongEdge: Int) -> CGImage? {
        let w = cgImage.width
        let h = cgImage.height
        let longest = max(w, h)
        guard longest > maxLongEdge else { return cgImage }
        let scale = Double(maxLongEdge) / Double(longest)
        let nw = max(1, Int(Double(w) * scale))
        let nh = max(1, Int(Double(h) * scale))
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
            space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        return ctx.makeImage()
    }
}
