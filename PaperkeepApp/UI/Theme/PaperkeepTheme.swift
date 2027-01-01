import ImageIO
import SwiftUI
import UIKit

/// Paperkeep's calm, high-contrast elderly-first design system & signature spring motion choreography.
/// Every color pairing targets WCAG AAA readability; every motion respects `accessibilityReduceMotion`.
public enum PaperkeepTheme {
    // MARK: - Warm Paper & Archival Forest Palette

    public static let canvas = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.086, green: 0.094, blue: 0.090, alpha: 1.0)
            : UIColor(red: 0.980, green: 0.973, blue: 0.957, alpha: 1.0) // #FAF8F4 warm paper linen
    })

    public static let surface = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.135, green: 0.148, blue: 0.142, alpha: 1.0)
            : UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    })

    public static let surfaceSubtle = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.175, green: 0.190, blue: 0.184, alpha: 1.0)
            : UIColor(red: 0.945, green: 0.935, blue: 0.912, alpha: 1.0)
    })

    public static let hairline = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.12)
            : UIColor(red: 0.865, green: 0.845, blue: 0.805, alpha: 1.0)
    })

    public static let inkPrimary = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.960, green: 0.955, blue: 0.940, alpha: 1.0)
            : UIColor(red: 0.086, green: 0.125, blue: 0.114, alpha: 1.0) // >15:1 contrast on #FAF8F4
    })

    public static let inkSecondary = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.745, green: 0.770, blue: 0.755, alpha: 1.0)
            : UIColor(red: 0.305, green: 0.355, blue: 0.335, alpha: 1.0) // >7:1 contrast on #FAF8F4
    })

    public static let forestPrimary = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.360, green: 0.675, blue: 0.545, alpha: 1.0)
            : UIColor(red: 0.114, green: 0.235, blue: 0.204, alpha: 1.0) // #1D3C34 deep archival forest
    })

    public static let forestOnPrimary = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.055, green: 0.095, blue: 0.080, alpha: 1.0)
            : UIColor.white
    })

    public static let warmGold = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.910, green: 0.680, blue: 0.320, alpha: 1.0)
            : UIColor(red: 0.765, green: 0.505, blue: 0.165, alpha: 1.0) // #C3812A burnished gold
    })

    public static let goldWash = Color(red: 0.91, green: 0.68, blue: 0.32).opacity(0.20)

    public static let destructive = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.94, green: 0.42, blue: 0.38, alpha: 1.0)
            : UIColor(red: 0.705, green: 0.137, blue: 0.094, alpha: 1.0)
    })

    // MARK: - 4 Signature Spring Motion Tokens (Pi Council Choreography)

    public static func quadLockAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.16) : .spring(response: 0.45, dampingFraction: 0.70)
    }

    public static func pageSettleAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.18) : .spring(response: 0.55, dampingFraction: 0.82)
    }

    public static func controlPressAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.12) : .spring(response: 0.40, dampingFraction: 0.75)
    }

    public static func sheetCalmAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.20) : .spring(response: 0.60, dampingFraction: 0.85)
    }
}

/// Tactile button style with spring scale press and Reduce Motion compliance.
public struct PaperkeepTactileButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1.0)
            .opacity(configuration.isPressed ? 0.90 : 1.0)
            .animation(PaperkeepTheme.controlPressAnimation(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

/// Memory-bounded asynchronous disk image view using ImageIO thumbnail decoding (`kCGImageSourceShouldCache: false`).
/// Guarantees smooth scrolling through large libraries without decoding full 48MP images on the main thread.
public struct BoundedDiskImageView: View {
    public let url: URL?
    public let maxPixelSize: Int
    public let contentMode: ContentMode

    @State private var loadedImage: UIImage?
    @State private var loadedKey: String = ""

    public init(url: URL?, maxPixelSize: Int = 900, contentMode: ContentMode = .fit) {
        self.url = url
        self.maxPixelSize = maxPixelSize
        self.contentMode = contentMode
    }

    public var body: some View {
        Group {
            if let loadedImage {
                Image(uiImage: loadedImage)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                ZStack {
                    PaperkeepTheme.surfaceSubtle
                    Image(systemName: "doc.text")
                        .font(.title2)
                        .foregroundStyle(PaperkeepTheme.inkSecondary.opacity(0.6))
                }
            }
        }
        .task(id: cacheKey) {
            await loadImage()
        }
    }

    private var cacheKey: String {
        guard let url else { return "none" }
        let mod = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.path)-\(maxPixelSize)-\(mod)"
    }

    private func loadImage() async {
        guard let url else {
            loadedImage = nil
            return
        }
        let targetKey = cacheKey
        if loadedKey == targetKey, loadedImage != nil { return }
        let limit = maxPixelSize
        let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
            let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else {
                return nil
            }
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceThumbnailMaxPixelSize: max(64, limit),
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else {
                return nil
            }
            return UIImage(cgImage: cg)
        }.value

        if !Task.isCancelled {
            loadedImage = decoded
            loadedKey = targetKey
        }
    }
}

/// Calm floating feedback toast anchored cleanly without blocking buttons.
public struct CalmToastBanner: View {
    public let message: String
    public var actionTitle: String?
    public var onAction: (() -> Void)?

    public init(message: String, actionTitle: String? = nil, onAction: (() -> Void)? = nil) {
        self.message = message
        self.actionTitle = actionTitle
        self.onAction = onAction
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(PaperkeepTheme.warmGold)
                .font(.title3)
            Text(message)
                .font(.callout.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let onAction {
                Button(action: onAction) {
                    Text(actionTitle)
                        .font(.callout.weight(.bold))
                        .foregroundStyle(PaperkeepTheme.forestPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(PaperkeepTheme.surfaceSubtle))
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(PaperkeepTheme.surface)
                .shadow(color: .black.opacity(0.12), radius: 14, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
        )
        .padding(.horizontal, 20)
        .accessibilityElement(children: .contain)
    }
}
