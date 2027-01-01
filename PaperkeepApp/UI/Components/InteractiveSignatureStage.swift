import ImageIO
import PaperkeepCore
import SwiftUI
import UIKit

/// Transient editing session ensuring multi-step drags, pinches, nudges, and scaling
/// commit as ONE clean Undo transaction (or revert cleanly on Cancel).
public struct SignatureEditingSession: Equatable {
    public let documentID: UUID
    public let pageID: UUID
    public let signatureID: UUID
    public let processingRevision: Int
    public let strokes: [SignatureStroke]
    public let originalPlacement: NormalizedRect
    public var draftPlacement: NormalizedRect
    public let originalInk: String
    public var draftInk: String
    public let isNewSignature: Bool

    public init(
        documentID: UUID,
        pageID: UUID,
        signature: SignaturePlacement,
        processingRevision: Int,
        isNewSignature: Bool
    ) {
        self.documentID = documentID
        self.pageID = pageID
        self.signatureID = signature.id
        self.processingRevision = processingRevision
        self.strokes = signature.strokes
        self.originalPlacement = CoordinateMath.clampedSignatureRect(signature.placementRect)
        self.draftPlacement = CoordinateMath.clampedSignatureRect(signature.placementRect)
        self.originalInk = signature.inkHex
        self.draftInk = signature.inkHex
        self.isNewSignature = isNewSignature
    }
}

/// Authoritative single-coordinate-space page + signature renderer.
/// Computes the exact aspect-fitted page rect `F = CoordinateMath.aspectFitRect(...)` inside the available container,
/// renders the page image at `F`, and maps every signature AND every drag/pinch gesture exclusively in `F`!
public struct PageSignatureCanvasView: View {
    public let imageURL: URL?
    public let fallbackPixelSize: CGSize
    public let signatures: [SignaturePlacement]
    public let editingSession: Binding<SignatureEditingSession?>
    public let isEditingMode: Bool
    public let onSelectSignature: (SignaturePlacement) -> Void
    public let onDeleteEditingSignature: () -> Void

    @State private var loadedImage: UIImage?
    @State private var loadedKey: String = ""
    @State private var gestureBaseRect: NormalizedRect?
    @State private var activeTranslation: CGSize = .zero
    @State private var activeMagnification: Double = 1.0
    @State private var lastObservedPageFrame: CGRect = .zero

    public init(
        imageURL: URL?,
        fallbackPixelSize: CGSize,
        signatures: [SignaturePlacement],
        editingSession: Binding<SignatureEditingSession?>,
        isEditingMode: Bool,
        onSelectSignature: @escaping (SignaturePlacement) -> Void,
        onDeleteEditingSignature: @escaping () -> Void
    ) {
        self.imageURL = imageURL
        self.fallbackPixelSize = fallbackPixelSize
        self.signatures = signatures
        self.editingSession = editingSession
        self.isEditingMode = isEditingMode
        self.onSelectSignature = onSelectSignature
        self.onDeleteEditingSignature = onDeleteEditingSignature
    }

    private var resolvedImageSize: CGSize {
        if let loadedImage, loadedImage.size.width > 0, loadedImage.size.height > 0 {
            return loadedImage.size
        }
        if fallbackPixelSize.width > 0, fallbackPixelSize.height > 0 {
            return fallbackPixelSize
        }
        return CGSize(width: 850, height: 1100)
    }

    private var cacheKey: String {
        guard let imageURL else { return "none" }
        let mod = (try? FileManager.default.attributesOfItem(atPath: imageURL.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(imageURL.path)-1600-\(mod)"
    }

    public var body: some View {
        GeometryReader { geo in
            let container = CGRect(origin: .zero, size: geo.size)
            let pageFrame = CoordinateMath.aspectFitRect(imageSize: resolvedImageSize, in: container, margin: 4)

            ZStack(alignment: .topLeading) {
                pageBackgroundView(pageFrame: pageFrame)
                staticSignaturesLayer(pageFrame: pageFrame)
                if isEditingMode, let session = editingSession.wrappedValue {
                    activeEditingSignatureLayer(session: session, pageFrame: pageFrame)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: pageFrame) { _, newFrame in
                // Rebase active gestures cleanly on device rotation or geometry transition!
                if lastObservedPageFrame != newFrame {
                    gestureBaseRect = nil
                    activeTranslation = .zero
                    activeMagnification = 1.0
                    lastObservedPageFrame = newFrame
                }
            }
        }
        .task(id: cacheKey) {
            await loadImage()
        }
    }

    @ViewBuilder
    private func pageBackgroundView(pageFrame: CGRect) -> some View {
        Group {
            if let loadedImage {
                Image(uiImage: loadedImage)
                    .resizable()
                    .frame(width: max(1, pageFrame.width), height: max(1, pageFrame.height))
            } else {
                ZStack {
                    PaperkeepTheme.surfaceSubtle
                    Image(systemName: "doc.text")
                        .font(.title2)
                        .foregroundStyle(PaperkeepTheme.inkSecondary.opacity(0.6))
                }
                .frame(width: max(1, pageFrame.width), height: max(1, pageFrame.height))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.11), radius: 14, y: 6)
        .position(x: pageFrame.midX, y: pageFrame.midY)
    }

    @ViewBuilder
    private func staticSignaturesLayer(pageFrame: CGRect) -> some View {
        ForEach(signatures) { sig in
            let isCurrentlyEditingThis = isEditingMode && editingSession.wrappedValue?.signatureID == sig.id
            if !isCurrentlyEditingThis {
                let sigRect = CoordinateMath.visionToTopLeft(box: sig.placementRect, containerRect: pageFrame)
                let tapW = max(sigRect.width + 20, 48)
                let tapH = max(sigRect.height + 20, 48)

                ZStack(alignment: .topLeading) {
                    signatureLayer(
                        strokes: sig.strokes,
                        inkHex: sig.inkHex,
                        placementRect: sig.placementRect,
                        pageFrame: pageFrame,
                        isSelected: false
                    )
                    if !isEditingMode {
                        Color.clear
                            .frame(width: tapW, height: tapH)
                            .contentShape(Rectangle())
                            .position(x: sigRect.midX, y: sigRect.midY)
                            .onTapGesture {
                                onSelectSignature(sig)
                            }
                            .accessibilityElement()
                            .accessibilityLabel("Handwritten signature")
                            .accessibilityHint("Double tap to move or resize this signature")
                            .accessibilityAddTraits(.isButton)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func activeEditingSignatureLayer(session: SignatureEditingSession, pageFrame: CGRect) -> some View {
        let activeRect = CoordinateMath.visionToTopLeft(box: session.draftPlacement, containerRect: pageFrame)
        let hitW = max(activeRect.width + 24, 56)
        let hitH = max(activeRect.height + 24, 56)

        ZStack(alignment: .topLeading) {
            signatureLayer(
                strokes: session.strokes,
                inkHex: session.draftInk,
                placementRect: session.draftPlacement,
                pageFrame: pageFrame,
                isSelected: true
            )

            Color.clear
                .frame(width: hitW, height: hitH)
                .contentShape(Rectangle())
                .position(x: activeRect.midX, y: activeRect.midY)
                .gesture(signatureDragGesture(pageFrame: pageFrame))
                .simultaneousGesture(signatureMagnifyGesture(pageFrame: pageFrame))
                .accessibilityElement()
                .accessibilityLabel("Editing signature")
                .accessibilityValue("Position \(Int(session.draftPlacement.x * 100)) percent from left, \(Int(session.draftPlacement.y * 100)) percent from bottom")
                .accessibilityHint("Drag with one finger to move, pinch with two fingers to resize, or use actions below")
                .accessibilityAction(named: "Move Left") { nudge(dx: -0.04, dy: 0) }
                .accessibilityAction(named: "Move Right") { nudge(dx: 0.04, dy: 0) }
                .accessibilityAction(named: "Move Up") { nudge(dx: 0, dy: 0.04) }
                .accessibilityAction(named: "Move Down") { nudge(dx: 0, dy: -0.04) }
                .accessibilityAction(named: "Make Larger") { scaleBy(1.15) }
                .accessibilityAction(named: "Make Smaller") { scaleBy(0.87) }
                .accessibilityAction(named: "Center Signature") { centerSignature() }
                .accessibilityAction(named: "Reset Position") { resetPosition() }
                .accessibilityAction(named: "Delete Signature") { onDeleteEditingSignature() }
        }
    }

    private func applyComposedGesture(pageFrame: CGRect) {
        guard var current = editingSession.wrappedValue else { return }
        let base = gestureBaseRect ?? current.draftPlacement
        current.draftPlacement = CoordinateMath.composedSignatureRect(
            from: base,
            scaleFactor: activeMagnification,
            deltaDisplay: activeTranslation,
            pageFrame: pageFrame
        )
        editingSession.wrappedValue = current
    }

    private func signatureDragGesture(pageFrame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                guard let current = editingSession.wrappedValue else { return }
                if gestureBaseRect == nil {
                    gestureBaseRect = current.draftPlacement
                }
                activeTranslation = value.translation
                applyComposedGesture(pageFrame: pageFrame)
            }
            .onEnded { _ in
                if let current = editingSession.wrappedValue {
                    gestureBaseRect = current.draftPlacement
                }
                activeTranslation = .zero
                if abs(activeMagnification - 1.0) < 0.001 {
                    gestureBaseRect = nil
                }
            }
    }

    private func signatureMagnifyGesture(pageFrame: CGRect) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                guard let current = editingSession.wrappedValue else { return }
                if gestureBaseRect == nil {
                    gestureBaseRect = current.draftPlacement
                }
                activeMagnification = Double(value.magnification)
                applyComposedGesture(pageFrame: pageFrame)
            }
            .onEnded { _ in
                if let current = editingSession.wrappedValue {
                    gestureBaseRect = current.draftPlacement
                }
                activeMagnification = 1.0
                if activeTranslation == .zero {
                    gestureBaseRect = nil
                }
            }
    }

    // MARK: - Signature Vector Layer + Dual-Contrast Selection Frame

    @ViewBuilder
    private func signatureLayer(
        strokes: [SignatureStroke],
        inkHex: String,
        placementRect: NormalizedRect,
        pageFrame: CGRect,
        isSelected: Bool
    ) -> some View {
        let rect = CoordinateMath.visionToTopLeft(box: placementRect, containerRect: pageFrame)
        let rgb = SignatureInkSwatch.parseSRGBHex(inkHex)
        let strokeWidth = max(1.6, min(3.4, rect.height * 0.05))

        ZStack(alignment: .topLeading) {
            if isSelected {
                // High-contrast dual-stroke frame: dark charcoal halo + warm gold border
                // Visible over white paper, pale yellow receipts, and dark photos. Never exported to PDF!
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(PaperkeepTheme.warmGold.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.55), lineWidth: 3.5)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(PaperkeepTheme.warmGold, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    )
                    .frame(width: max(24, rect.width + 10), height: max(24, rect.height + 10))
                    .position(x: rect.midX, y: rect.midY)

                // Four tactile corner indicators
                ForEach(0..<4, id: \.self) { corner in
                    let cx = (corner == 0 || corner == 3) ? rect.minX - 5 : rect.maxX + 5
                    let cy = (corner == 0 || corner == 1) ? rect.minY - 5 : rect.maxY + 5
                    Circle()
                        .fill(PaperkeepTheme.warmGold)
                        .overlay(Circle().strokeBorder(Color.white, lineWidth: 1.5))
                        .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                        .frame(width: 11, height: 11)
                        .position(x: cx, y: cy)
                }
            }

            Path { path in
                for stroke in strokes where stroke.points.count >= 2 {
                    let first = stroke.points[0]
                    path.move(to: CGPoint(
                        x: rect.minX + first.x * rect.width,
                        y: rect.minY + (1.0 - first.y) * rect.height
                    ))
                    for pt in stroke.points.dropFirst() {
                        path.addLine(to: CGPoint(
                            x: rect.minX + pt.x * rect.width,
                            y: rect.minY + (1.0 - pt.y) * rect.height
                        ))
                    }
                }
            }
            .stroke(
                Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 1.0),
                style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
            )
            .allowsHitTesting(false)
        }
    }

    // MARK: - Accessibility Action Helpers

    private func nudge(dx: Double, dy: Double) {
        guard var s = editingSession.wrappedValue else { return }
        s.draftPlacement = CoordinateMath.nudgedSignatureRect(from: s.draftPlacement, dx: dx, dy: dy)
        editingSession.wrappedValue = s
    }

    private func scaleBy(_ factor: Double) {
        guard var s = editingSession.wrappedValue else { return }
        s.draftPlacement = CoordinateMath.scaledSignatureRect(from: s.draftPlacement, scaleFactor: factor)
        editingSession.wrappedValue = s
    }

    private func centerSignature() {
        guard var s = editingSession.wrappedValue else { return }
        s.draftPlacement = CoordinateMath.centeredSignatureRect(sizeFrom: s.draftPlacement)
        editingSession.wrappedValue = s
    }

    private func resetPosition() {
        guard var s = editingSession.wrappedValue else { return }
        s.draftPlacement = s.originalPlacement
        editingSession.wrappedValue = s
    }

    private func loadImage() async {
        guard let imageURL else {
            loadedImage = nil
            return
        }
        let targetKey = cacheKey
        if loadedKey == targetKey, loadedImage != nil { return }
        let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
            let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let src = CGImageSourceCreateWithURL(imageURL as CFURL, srcOpts as CFDictionary) else {
                return nil
            }
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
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

/// Calm, elderly-accessible bottom editing bar for active signature placement:
/// supports pinch/drag AND full tap-button accessibility (`Smaller`, `Larger`, `Move` directional pad, `Delete`, `Cancel`, `Done`).
public struct SignatureEditingControlBar: View {
    @Binding public var session: SignatureEditingSession
    public var onDelete: () -> Void
    public var onCancel: () -> Void
    public var onCommit: () -> Void

    @State private var showingMovePad = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(
        session: Binding<SignatureEditingSession>,
        onDelete: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onCommit: @escaping () -> Void
    ) {
        self._session = session
        self.onDelete = onDelete
        self.onCancel = onCancel
        self.onCommit = onCommit
    }

    public var body: some View {
        VStack(spacing: 12) {
            Text("Drag with one finger to move · Pinch with two fingers to resize")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(PaperkeepTheme.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if showingMovePad {
                movePadView
            }

            // Accessible size, move, and delete controls
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        actionPill(title: "Smaller", icon: "minus.magnifyingglass") {
                            session.draftPlacement = CoordinateMath.scaledSignatureRect(
                                from: session.draftPlacement,
                                scaleFactor: 0.86
                            )
                        }
                        actionPill(title: "Larger", icon: "plus.magnifyingglass") {
                            session.draftPlacement = CoordinateMath.scaledSignatureRect(
                                from: session.draftPlacement,
                                scaleFactor: 1.16
                            )
                        }
                        actionPill(title: showingMovePad ? "Hide Move" : "Move", icon: "arrow.up.and.down.and.arrow.left.and.right", isHighlighted: showingMovePad) {
                            showingMovePad.toggle()
                        }
                        actionPill(title: "Delete", icon: "trash", isDestructive: true, action: onDelete)
                    }
                } else {
                    HStack(spacing: 8) {
                        actionPill(title: "Smaller", icon: "minus") {
                            session.draftPlacement = CoordinateMath.scaledSignatureRect(
                                from: session.draftPlacement,
                                scaleFactor: 0.86
                            )
                        }
                        actionPill(title: "Larger", icon: "plus") {
                            session.draftPlacement = CoordinateMath.scaledSignatureRect(
                                from: session.draftPlacement,
                                scaleFactor: 1.16
                            )
                        }
                        actionPill(title: "Move", icon: "arrow.up.and.down.and.arrow.left.and.right", isHighlighted: showingMovePad) {
                            showingMovePad.toggle()
                        }
                        actionPill(title: "Delete", icon: "trash", isDestructive: true, action: onDelete)
                    }
                }
            }

            HStack(spacing: 12) {
                Button(action: onCancel) {
                    Text("Cancel")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(PaperkeepTheme.inkPrimary)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.canvas))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                }
                .buttonStyle(PaperkeepTactileButtonStyle())

                Button(action: onCommit) {
                    Text("Done")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.forestPrimary))
                }
                .buttonStyle(PaperkeepTactileButtonStyle())
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 16)
        .background(
            PaperkeepTheme.surface
                .overlay(alignment: .top) {
                    Rectangle().fill(PaperkeepTheme.hairline).frame(height: 1)
                }
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private var movePadView: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                nudgeButton(label: "Left", icon: "arrow.left") {
                    session.draftPlacement = CoordinateMath.nudgedSignatureRect(from: session.draftPlacement, dx: -0.04, dy: 0)
                }
                nudgeButton(label: "Up", icon: "arrow.up") {
                    session.draftPlacement = CoordinateMath.nudgedSignatureRect(from: session.draftPlacement, dx: 0, dy: 0.04)
                }
                nudgeButton(label: "Down", icon: "arrow.down") {
                    session.draftPlacement = CoordinateMath.nudgedSignatureRect(from: session.draftPlacement, dx: 0, dy: -0.04)
                }
                nudgeButton(label: "Right", icon: "arrow.right") {
                    session.draftPlacement = CoordinateMath.nudgedSignatureRect(from: session.draftPlacement, dx: 0.04, dy: 0)
                }
            }
            HStack(spacing: 8) {
                Button {
                    session.draftPlacement = CoordinateMath.centeredSignatureRect(sizeFrom: session.draftPlacement)
                } label: {
                    Text("Center")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PaperkeepTheme.inkPrimary)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PaperkeepTheme.canvas))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                }
                Button {
                    session.draftPlacement = session.originalPlacement
                } label: {
                    Text("Reset Position")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PaperkeepTheme.inkPrimary)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PaperkeepTheme.canvas))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surfaceSubtle))
    }

    private func nudgeButton(label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.body.weight(.bold))
                Text(label)
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(PaperkeepTheme.inkPrimary)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PaperkeepTheme.surface))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
        }
        .accessibilityLabel("Move signature \(label.lowercased())")
    }

    private func actionPill(
        title: String,
        icon: String,
        isHighlighted: Bool = false,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.callout.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(
                isDestructive ? PaperkeepTheme.destructive :
                    (isHighlighted ? PaperkeepTheme.forestOnPrimary : PaperkeepTheme.inkPrimary)
            )
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isHighlighted ? PaperkeepTheme.forestPrimary : PaperkeepTheme.canvas)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(isDestructive ? PaperkeepTheme.destructive.opacity(0.35) : PaperkeepTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(PaperkeepTactileButtonStyle())
    }
}
