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
}
