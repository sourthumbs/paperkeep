import PaperkeepCore
import SwiftUI

/// Interactive 4-corner perspective crop editor with generous 48pt draggable corner handles
/// so older adults can easily fine-tune any edge without precision frustration.
public struct CropEditorSheet: View {
    public let imageURL: URL
    public let initialQuad: NormalizedQuad
    public var onApply: (NormalizedQuad) -> Void
    public var onCancel: () -> Void

    @State private var quad: NormalizedQuad

    public init(
        imageURL: URL,
        initialQuad: NormalizedQuad,
        onApply: @escaping (NormalizedQuad) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.imageURL = imageURL
        self.initialQuad = initialQuad
        self.onApply = onApply
        self.onCancel = onCancel
        _quad = State(initialValue: initialQuad)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text("Drag any golden corner handle to adjust the edges.")
                    .font(.callout)
                    .foregroundStyle(PaperkeepTheme.inkSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)

                GeometryReader { geo in
                    let frameSize = geo.size
                    ZStack {
                        BoundedDiskImageView(url: imageURL, maxPixelSize: 1400, contentMode: .fit)
                            .frame(width: frameSize.width, height: frameSize.height)
                            .overlay {
                                quadOverlay(in: frameSize)
                            }
                    }
                }
                .padding(.horizontal, 24)

                HStack(spacing: 10) {
                    Button {
                        quad = initialQuad
                    } label: {
                        Text("Reset")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                            .frame(minWidth: 84, minHeight: 54)
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    }

                    Button {
                        quad = .fullFrame
                    } label: {
                        Text("Full Photo")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PaperkeepTheme.inkPrimary)
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.surface))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    }

                    Button {
                        onApply(quad)
                    } label: {
                        Text("Apply Crop")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PaperkeepTheme.forestPrimary))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
            .padding(.top, 10)
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle("Adjust Corners")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
        }
    }

    @ViewBuilder
    private func quadOverlay(in size: CGSize) -> some View {
        let tl = toUI(quad.topLeft, in: size)
        let tr = toUI(quad.topRight, in: size)
        let br = toUI(quad.bottomRight, in: size)
        let bl = toUI(quad.bottomLeft, in: size)

        ZStack {
            Path { p in
                p.move(to: tl)
                p.addLine(to: tr)
                p.addLine(to: br)
                p.addLine(to: bl)
                p.closeSubpath()
            }
            .fill(PaperkeepTheme.goldWash)

            Path { p in
                p.move(to: tl)
                p.addLine(to: tr)
                p.addLine(to: br)
                p.addLine(to: bl)
                p.closeSubpath()
            }
            .stroke(PaperkeepTheme.warmGold, style: StrokeStyle(lineWidth: 3, lineJoin: .round))

            cornerHandle(position: tl, label: "Top Left Corner") { pt in
                quad.topLeft = toVision(pt, in: size)
            }
            cornerHandle(position: tr, label: "Top Right Corner") { pt in
                quad.topRight = toVision(pt, in: size)
            }
            cornerHandle(position: br, label: "Bottom Right Corner") { pt in
                quad.bottomRight = toVision(pt, in: size)
            }
            cornerHandle(position: bl, label: "Bottom Left Corner") { pt in
                quad.bottomLeft = toVision(pt, in: size)
            }
        }
    }

    private func cornerHandle(position: CGPoint, label: String, onDrag: @escaping (CGPoint) -> Void) -> some View {
        ZStack {
            Circle()
                .fill(Color.clear)
                .frame(width: 68, height: 68)
                .contentShape(Circle())
            Circle()
                .fill(PaperkeepTheme.warmGold.opacity(0.28))
                .frame(width: 52, height: 52)
            Circle()
                .fill(PaperkeepTheme.warmGold)
                .frame(width: 24, height: 24)
                .overlay(Circle().strokeBorder(.white, lineWidth: 3))
                .shadow(color: .black.opacity(0.25), radius: 4)
        }
        .position(position)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    onDrag(value.location)
                }
        )
        .accessibilityLabel(label)
    }

    private func toUI(_ p: NormalizedPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: p.x * size.width, y: (1.0 - p.y) * size.height)
    }

    private func toVision(_ pt: CGPoint, in size: CGSize) -> NormalizedPoint {
        let nx = min(max(0.0, pt.x / max(1, size.width)), 1.0)
        let ny = min(max(0.0, 1.0 - (pt.y / max(1, size.height))), 1.0)
        return NormalizedPoint(x: nx, y: ny)
    }
}
