import PaperkeepCore
import SwiftUI
import UIKit

/// Granular non-destructive per-page photo adjustment editor (Exposure, Contrast, Shadows,
/// plus collapsible Highlights, Sharpness, Warmth, and Saturation).
/// Renders a coalesced 1200px preview without spamming Undo history or re-running OCR until Apply.
public struct PageAdjustmentsSheet: View {
    public let originalURL: URL
    public let baseEdits: PageEdits
    public var onApply: (PageAdjustments) -> Void
    public var onCancel: () -> Void

    @State private var draft: PageAdjustments
    @State private var previewImage: UIImage?
    @State private var originalPreviewImage: UIImage?
    @State private var comparingOriginal = false
    @State private var showMoreAdjustments = false
    @State private var renderTask: Task<Void, Never>?

    public init(
        originalURL: URL,
        baseEdits: PageEdits,
        onApply: @escaping (PageAdjustments) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.originalURL = originalURL
        self.baseEdits = baseEdits
        self.onApply = onApply
        self.onCancel = onCancel
        _draft = State(initialValue: baseEdits.adjustments)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Live Preview Stage
                ZStack(alignment: .bottomTrailing) {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(PaperkeepTheme.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1)
                        )

                    if let shown = (comparingOriginal ? originalPreviewImage : previewImage) ?? originalPreviewImage {
                        Image(uiImage: shown)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .padding(8)
                    } else {
                        ProgressView("Loading preview…")
                    }

                    Button {
                        comparingOriginal.toggle()
                    } label: {
                        Label(comparingOriginal ? "Original" : "Compare", systemImage: "eye")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(comparingOriginal ? PaperkeepTheme.forestOnPrimary : PaperkeepTheme.inkPrimary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(comparingOriginal ? PaperkeepTheme.forestPrimary : PaperkeepTheme.surface.opacity(0.94)))
                            .overlay(Capsule().strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    }
                    .padding(14)
                    .accessibilityLabel(comparingOriginal ? "Showing original photo. Double tap for adjusted preview." : "Compare with original photo")
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: 240, maxHeight: 330)
                .padding(.horizontal, 20)
                .padding(.top, 10)

                // Calm Sliders List
                ScrollView {
                    VStack(spacing: 18) {
                        adjustmentSlider(
                            title: "Exposure",
                            valueText: String(format: "%+.2f EV", draft.exposureEV),
                            value: $draft.exposureEV,
                            range: -2.0...2.0,
                            defaultValue: 0.0
                        )

                        adjustmentSlider(
                            title: "Contrast",
                            valueText: "\(Int((draft.contrast * 100).rounded()))%",
                            value: $draft.contrast,
                            range: 0.5...1.8,
                            defaultValue: 1.0
                        )

                        adjustmentSlider(
                            title: "Shadows",
                            valueText: "\(Int((draft.shadowLift * 100).rounded()))%",
                            value: $draft.shadowLift,
                            range: 0.0...1.0,
                            defaultValue: 0.0
                        )

                        DisclosureGroup(isExpanded: $showMoreAdjustments) {
                            VStack(spacing: 18) {
                                adjustmentSlider(
                                    title: "Highlights",
                                    valueText: "\(Int((draft.highlightRecovery * 100).rounded()))%",
                                    value: $draft.highlightRecovery,
                                    range: 0.0...1.0,
                                    defaultValue: 0.0
                                )

                                adjustmentSlider(
                                    title: "Sharpness",
                                    valueText: "\(Int((draft.sharpness * 100).rounded()))%",
                                    value: $draft.sharpness,
                                    range: 0.0...1.0,
                                    defaultValue: 0.0
                                )

                                adjustmentSlider(
                                    title: "Warmth",
                                    valueText: String(format: "%+d", Int((draft.warmth * 100).rounded())),
                                    value: $draft.warmth,
                                    range: -1.0...1.0,
                                    defaultValue: 0.0
                                )

                                adjustmentSlider(
                                    title: "Color Saturation",
                                    valueText: "\(Int((draft.saturation * 100).rounded()))%",
                                    value: $draft.saturation,
                                    range: 0.0...1.5,
                                    defaultValue: 1.0
                                )
                            }
                            .padding(.top, 14)
                        } label: {
                            Text("More Adjustments")
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(PaperkeepTheme.forestPrimary)
                        }
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PaperkeepTheme.surface))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                }

                // Bottom Reset + Apply Bar
                HStack(spacing: 12) {
                    Button {
                        draft = .neutral
                    } label: {
                        Text("Reset")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(draft.isNeutral ? PaperkeepTheme.inkSecondary.opacity(0.45) : PaperkeepTheme.inkPrimary)
                            .frame(minWidth: 100, minHeight: 54)
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    }
                    .disabled(draft.isNeutral)

                    Button {
                        onApply(draft)
                    } label: {
                        Text("Apply")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.forestPrimary))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(
                    PaperkeepTheme.surface
                        .overlay(alignment: .top) { Rectangle().fill(PaperkeepTheme.hairline).frame(height: 1) }
                        .ignoresSafeArea(edges: .bottom)
                )
            }
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle("Adjust Photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
            .task {
                await renderInitialAndLivePreview()
            }
            .onChange(of: draft) { _, _ in
                scheduleCoalescedPreview()
            }
            .onDisappear {
                renderTask?.cancel()
            }
        }
    }

    private func adjustmentSlider(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        defaultValue: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PaperkeepTheme.inkPrimary)
                Spacer()
                Button {
                    value.wrappedValue = defaultValue
                } label: {
                    Text(valueText)
                        .font(.footnote.monospacedDigit().weight(.semibold))
                        .foregroundStyle(PaperkeepTheme.inkSecondary)
                }
                .accessibilityHint("Double tap to reset \(title)")
            }
            Slider(value: value, in: range)
                .tint(PaperkeepTheme.forestPrimary)
                .accessibilityLabel(title)
                .accessibilityValue(valueText)
        }
    }

    private func renderInitialAndLivePreview() async {
        let url = originalURL
        var neutralEdits = baseEdits
        neutralEdits.adjustments = .neutral
        let currentEdits = PageEdits(
            cropQuad: baseEdits.cropQuad,
            rotationDegrees: baseEdits.rotationDegrees,
            enhancement: baseEdits.enhancement,
            adjustments: draft,
            signatures: baseEdits.signatures,
            processingRevision: baseEdits.processingRevision
        )
        let (origImg, curImg): (UIImage?, UIImage?) = await Task.detached(priority: .userInitiated) {
            let o = try? ImageProcessingEngine.renderAdjustmentPreview(originalURL: url, edits: neutralEdits, maxLongEdge: 1200)
            let c = try? ImageProcessingEngine.renderAdjustmentPreview(originalURL: url, edits: currentEdits, maxLongEdge: 1200)
            return (o.map(UIImage.init(cgImage:)), c.map(UIImage.init(cgImage:)))
        }.value
        originalPreviewImage = origImg
        previewImage = curImg ?? origImg
    }

    private func scheduleCoalescedPreview() {
        renderTask?.cancel()
        let url = originalURL
        let nextEdits = PageEdits(
            cropQuad: baseEdits.cropQuad,
            rotationDegrees: baseEdits.rotationDegrees,
            enhancement: baseEdits.enhancement,
            adjustments: draft,
            signatures: baseEdits.signatures,
            processingRevision: baseEdits.processingRevision
        )
        renderTask = Task {
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            let rendered: UIImage? = await Task.detached(priority: .userInitiated) {
                guard let cg = try? ImageProcessingEngine.renderAdjustmentPreview(originalURL: url, edits: nextEdits, maxLongEdge: 1100) else {
                    return nil
                }
                return UIImage(cgImage: cg)
            }.value
            if !Task.isCancelled, let rendered {
                previewImage = rendered
            }
        }
    }
}
