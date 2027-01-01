import CoreGraphics
import Foundation

/// Exact coordinate transforms between Vision (bottom-left), Core Graphics PDF (bottom-left),
/// and UIKit / SwiftUI display rects (top-left), plus quad geometry & card layout math.
public enum CoordinateMath {

    /// Convert a Vision normalized box (bottom-left origin) into an unflipped PDF destination rect (bottom-left origin).
    public static func visionToPDF(box: NormalizedRect, imageRect: CGRect) -> CGRect {
        CGRect(
            x: imageRect.origin.x + box.x * imageRect.width,
            y: imageRect.origin.y + box.y * imageRect.height,
            width: box.width * imageRect.width,
            height: box.height * imageRect.height
        )
    }

    /// Convert a Vision normalized box (bottom-left origin) into a SwiftUI/UIKit top-left display rect.
    /// Crucial: includes `- box.height` so the rectangle is never shifted down by its own height!
    public static func visionToTopLeft(box: NormalizedRect, containerRect: CGRect) -> CGRect {
        CGRect(
            x: containerRect.origin.x + box.x * containerRect.width,
            y: containerRect.origin.y + (1.0 - box.y - box.height) * containerRect.height,
            width: box.width * containerRect.width,
            height: box.height * containerRect.height
        )
    }

    /// Convert a Vision normalized point (bottom-left origin) to top-left display coordinates.
    public static func visionPointToTopLeft(_ pt: NormalizedPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: pt.x * size.width, y: (1.0 - pt.y) * size.height)
    }

    /// Convert a top-left SwiftUI/UIKit point back to Vision bottom-left normalized coordinates (clamped 0...1).
    public static func topLeftPointToVision(_ pt: CGPoint, in size: CGSize) -> NormalizedPoint {
        guard size.width > 0, size.height > 0 else { return NormalizedPoint(x: 0, y: 0) }
        let nx = min(1.0, max(0.0, pt.x / size.width))
        let ny = min(1.0, max(0.0, 1.0 - (pt.y / size.height)))
        return NormalizedPoint(x: nx, y: ny)
    }

    /// Compute aspect-fit destination rect inside `bounds` respecting `margin`.
    public static func aspectFitRect(imageSize: CGSize, in bounds: CGRect, margin: CGFloat = 0) -> CGRect {
        let avail = bounds.insetBy(dx: margin, dy: margin)
        guard imageSize.width > 0, imageSize.height > 0, avail.width > 0, avail.height > 0 else {
            return avail
        }
        let scale = min(avail.width / imageSize.width, avail.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: avail.midX - w / 2.0,
            y: avail.midY - h / 2.0,
            width: w,
            height: h
        )
    }

    /// Compute printable US Letter / A4 layout for a Front + Back ID / Medicare / Insurance card.
    /// Places both sides centered cleanly at realistic physical card scale (~3.375" wide = 243 pt,
    /// capped cleanly to ~320 pt for comfortable elderly readability without absurd full-page upscaling).
    public static func dualSidedCardRects(
        frontSize: CGSize,
        backSize: CGSize?,
        pageBounds: CGRect
    ) -> (front: CGRect, back: CGRect?) {
        let targetWidth = min(pageBounds.width * 0.52, 310.0)
        let gap: CGFloat = 36.0

        func fitted(_ sz: CGSize) -> CGSize {
            let aspect = (sz.width > 0 && sz.height > 0) ? (sz.height / sz.width) : (1.0 / 1.586)
            let clampedAspect = min(max(aspect, 0.45), 1.4)
            return CGSize(width: targetWidth, height: targetWidth * clampedAspect)
        }

        let fSize = fitted(frontSize)
        if let bSz = backSize {
            let bkSize = fitted(bSz)
            let totalH = fSize.height + gap + bkSize.height
            let startY = pageBounds.midY - totalH / 2.0
            // Bottom-left PDF coordinates: back on bottom, front on top!
            let backRect = CGRect(
                x: pageBounds.midX - bkSize.width / 2.0,
                y: startY,
                width: bkSize.width,
                height: bkSize.height
            )
            let frontRect = CGRect(
                x: pageBounds.midX - fSize.width / 2.0,
                y: startY + bkSize.height + gap,
                width: fSize.width,
                height: fSize.height
            )
            return (frontRect, backRect)
        } else {
            let frontRect = CGRect(
                x: pageBounds.midX - fSize.width / 2.0,
                y: pageBounds.midY - fSize.height / 2.0,
                width: fSize.width,
                height: fSize.height
            )
            return (frontRect, nil)
        }
    }

    /// Shoelace area of a normalized quad (0...1).
    public static func quadArea(_ q: NormalizedQuad) -> Double {
        let pts = q.points
        var sum = 0.0
        for i in 0..<4 {
            let a = pts[i]
            let b = pts[(i + 1) % 4]
            sum += (a.x * b.y - b.x * a.y)
        }
        return abs(sum) * 0.5
    }

    /// Width / height aspect ratio of a normalized quad.
    public static func quadAspectRatio(_ q: NormalizedQuad) -> Double {
        let topW = hypot(q.topRight.x - q.topLeft.x, q.topRight.y - q.topLeft.y)
        let botW = hypot(q.bottomRight.x - q.bottomLeft.x, q.bottomRight.y - q.bottomLeft.y)
        let leftH = hypot(q.topLeft.x - q.bottomLeft.x, q.topLeft.y - q.bottomLeft.y)
        let rightH = hypot(q.topRight.x - q.bottomRight.x, q.topRight.y - q.bottomRight.y)
        let avgW = (topW + botW) * 0.5
        let avgH = max((leftH + rightH) * 0.5, 1e-6)
        return avgW / avgH
    }

    /// Median corner displacement between two quads (normalized to frame diagonal sqrt(2)).
    public static func medianCornerMovement(from a: NormalizedQuad, to b: NormalizedQuad) -> Double {
        let dists = zip(a.points, b.points).map { p, q in
            hypot(p.x - q.x, p.y - q.y) / 1.41421356237
        }.sorted()
        return (dists[1] + dists[2]) * 0.5
    }

    /// Verify all 4 corners stay safely inside the visible frame margin.
    public static func allCornersVisible(_ q: NormalizedQuad, edgeMargin: Double = 0.015) -> Bool {
        q.points.allSatisfy { pt in
            pt.x >= edgeMargin && pt.x <= (1.0 - edgeMargin) &&
            pt.y >= edgeMargin && pt.y <= (1.0 - edgeMargin)
        }
    }

    /// Split a 2-page book spread quad cleanly into left & right page quads along a normalized gutter fraction (0.2...0.8).
    public static func splitBookSpread(_ q: NormalizedQuad, gutterFraction: Double = 0.5) -> (left: NormalizedQuad, right: NormalizedQuad) {
        let t = min(0.8, max(0.2, gutterFraction))
        let topMid = NormalizedPoint(
            x: q.topLeft.x + (q.topRight.x - q.topLeft.x) * t,
            y: q.topLeft.y + (q.topRight.y - q.topLeft.y) * t
        )
        let botMid = NormalizedPoint(
            x: q.bottomLeft.x + (q.bottomRight.x - q.bottomLeft.x) * t,
            y: q.bottomLeft.y + (q.bottomRight.y - q.bottomLeft.y) * t
        )
        let left = NormalizedQuad(topLeft: q.topLeft, topRight: topMid, bottomRight: botMid, bottomLeft: q.bottomLeft)
        let right = NormalizedQuad(topLeft: topMid, topRight: q.topRight, bottomRight: q.bottomRight, bottomLeft: botMid)
        return (left, right)
    }

    // MARK: - Hardware Preview Coordinate Mapping & Anti-Skew Geometric Regularization

    /// Convert a portrait upright Vision normalized point (bottom-left origin, `orientation: .right` on back camera)
    /// into AVFoundation `captureDevicePoint` (landscape sensor top-left origin) for exact pixel-locked
    /// `AVCaptureVideoPreviewLayer.layerPointConverted(fromCaptureDevicePoint:)`.
    public static func visionPortraitToCaptureDevicePoint(_ p: NormalizedPoint) -> CGPoint {
        CGPoint(x: 1.0 - p.y, y: 1.0 - p.x)
    }

    /// Canonically sort any 4 corner points into `[topLeft, topRight, bottomRight, bottomLeft]` in Vision bottom-left space.
    public static func canonicalOrder(_ q: NormalizedQuad) -> NormalizedQuad {
        let byY = q.points.sorted { $0.y > $1.y }
        let topTwo = Array(byY.prefix(2)).sorted { $0.x < $1.x }
        let botTwo = Array(byY.suffix(2)).sorted { $0.x < $1.x }
        return NormalizedQuad(
            topLeft: topTwo[0],
            topRight: topTwo[1],
            bottomRight: botTwo[1],
            bottomLeft: botTwo[0]
        )
    }

    /// Validate a detected document quad in true pixel-aspect space (`imageAspect = width / height`, e.g. `0.75` for 3:4 portrait),
    /// rejecting wildly skewed/unequal polygons (common on monitors & curved books), snapping nearly perpendicular detections
    /// into crisp symmetrical rectangles, and expanding slightly outward (`outwardPadding`) so page edges are never cut off.
    public static func validateAndRegularizeQuad(
        _ raw: NormalizedQuad,
        imageAspect: Double = 0.75,
        minArea: Double = 0.14,
        maxCornerAngleDeviationDegrees: Double = 22.0,
        maxOppositeSideRatio: Double = 1.30,
        outwardPadding: Double = 0.015
    ) -> NormalizedQuad? {
        let ordered = canonicalOrder(raw)
        guard quadArea(ordered) >= minArea else { return nil }

        let aspect = max(0.25, min(4.0, imageAspect))
        // Convert to aspect-accurate physical 2D vectors (y in 0...1, x in 0...aspect)
        let pts: [CGPoint] = ordered.points.map { CGPoint(x: $0.x * aspect, y: $0.y) }

        // 1. Verify strict convexity (consistent cross-product sign around loop)
        var sign: Double = 0
        for i in 0..<4 {
            let a = pts[i]
            let b = pts[(i + 1) % 4]
            let c = pts[(i + 2) % 4]
            let cross = Double((b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x))
            if abs(cross) < 1e-6 { return nil }
            if sign == 0 {
                sign = cross > 0 ? 1 : -1
            } else if (cross > 0 ? 1.0 : -1.0) != sign {
                return nil
            }
        }

        // 2. Measure true edge lengths & interior corner angles in aspect-accurate space
        let topLen = hypot(Double(pts[1].x - pts[0].x), Double(pts[1].y - pts[0].y))
        let rightLen = hypot(Double(pts[2].x - pts[1].x), Double(pts[2].y - pts[1].y))
        let botLen = hypot(Double(pts[3].x - pts[2].x), Double(pts[3].y - pts[2].y))
        let leftLen = hypot(Double(pts[0].x - pts[3].x), Double(pts[0].y - pts[3].y))

        guard min(topLen, rightLen, botLen, leftLen) > 0.08 else { return nil }

        let horizRatio = max(topLen, botLen) / min(topLen, botLen)
        let vertRatio = max(leftLen, rightLen) / min(leftLen, rightLen)
        guard horizRatio <= maxOppositeSideRatio, vertRatio <= maxOppositeSideRatio else {
            return nil
        }

        var maxAngleDev = 0.0
        for i in 0..<4 {
            let prev = pts[(i + 3) % 4]
            let curr = pts[i]
            let next = pts[(i + 1) % 4]
            let v1x = Double(prev.x - curr.x), v1y = Double(prev.y - curr.y)
            let v2x = Double(next.x - curr.x), v2y = Double(next.y - curr.y)
            let denom = max(1e-9, hypot(v1x, v1y) * hypot(v2x, v2y))
            let cosTheta = max(-1.0, min(1.0, (v1x * v2x + v1y * v2y) / denom))
            let angleDeg = acos(cosTheta) * 180.0 / .pi
            maxAngleDev = max(maxAngleDev, abs(angleDeg - 90.0))
        }
        guard maxAngleDev <= maxCornerAngleDeviationDegrees else {
            return nil
        }

        // 3. When camera is held nearly perpendicular (<=10 deg corner deviation & <=12% side difference),
        //    snap cleanly to a true oriented rectangle (preserving slight roll angle!) so the frame never looks crooked!
        var finalPts = pts
        if maxAngleDev <= 10.5 && horizRatio <= 1.14 && vertRatio <= 1.14 {
            let cx = pts.map { Double($0.x) }.reduce(0, +) / 4.0
            let cy = pts.map { Double($0.y) }.reduce(0, +) / 4.0
            // Average horizontal unit axis from top & bottom edges
            let hx = (Double(pts[1].x - pts[0].x) + Double(pts[2].x - pts[3].x)) * 0.5
            let hy = (Double(pts[1].y - pts[0].y) + Double(pts[2].y - pts[3].y)) * 0.5
            let hMag = max(1e-9, hypot(hx, hy))
            let ux = hx / hMag
            let uy = hy / hMag
            // Exact perpendicular upward unit axis (90 deg CCW from right-pointing u)
            let vx = -uy
            let vy = ux

            let halfW = ((topLen + botLen) * 0.25)
            let halfH = ((leftLen + rightLen) * 0.25)

            finalPts = [
                CGPoint(x: cx - ux * halfW + vx * halfH, y: cy - uy * halfW + vy * halfH), // topLeft
                CGPoint(x: cx + ux * halfW + vx * halfH, y: cy + uy * halfW + vy * halfH), // topRight
                CGPoint(x: cx + ux * halfW - vx * halfH, y: cy + uy * halfW - vy * halfH), // bottomRight
                CGPoint(x: cx - ux * halfW - vx * halfH, y: cy - uy * halfW - vy * halfH), // bottomLeft
            ]
        }

        // 4. Gentle outward safety padding from centroid so text near margins is NEVER clipped!
        if outwardPadding > 0 {
            let cx = finalPts.map { Double($0.x) }.reduce(0, +) / 4.0
            let cy = finalPts.map { Double($0.y) }.reduce(0, +) / 4.0
            let scale = 1.0 + outwardPadding * 2.0
            finalPts = finalPts.map { p in
                CGPoint(x: cx + (Double(p.x) - cx) * scale, y: cy + (Double(p.y) - cy) * scale)
            }
        }

        // Convert back to clamped Vision normalized 0...1 coordinates
        let normPts = finalPts.map { p in
            NormalizedPoint(
                x: min(1.0, max(0.0, Double(p.x) / aspect)),
                y: min(1.0, max(0.0, Double(p.y)))
            )
        }
        return canonicalOrder(NormalizedQuad(
            topLeft: normPts[0],
            topRight: normPts[1],
            bottomRight: normPts[2],
            bottomLeft: normPts[3]
        ))
    }
}
