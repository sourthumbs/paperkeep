import PaperkeepCore
import SwiftUI

/// Smooth handwritten signature canvas (works with finger or Apple Pencil, outputs resolution-independent vector strokes!).
public struct SignaturePadSheet: View {
    public var onPlaceSignature: ([SignatureStroke], String) -> Void
    public var onCancel: () -> Void

    @State private var strokes: [[CGPoint]] = []
    @State private var activeStroke: [CGPoint] = []
    @State private var inkHex: String = "#142033"
    @State private var canvasSize: CGSize = CGSize(width: 320, height: 220)

    public init(
        onPlaceSignature: @escaping ([SignatureStroke], String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.onPlaceSignature = onPlaceSignature
        self.onCancel = onCancel
    }

    private var strokeColor: Color {
        inkHex == "#1A4B9C"
            ? Color(red: 0.10, green: 0.29, blue: 0.61)
            : Color(red: 0.08, green: 0.12, blue: 0.20)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Text("Sign with your finger below")
                    .font(.headline)
                    .foregroundStyle(PaperkeepTheme.inkSecondary)

                GeometryReader { geo in
                    ZStack {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color.white)
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1.5)
                            )

                        // Baseline guide
                        Rectangle()
                            .fill(PaperkeepTheme.hairline)
                            .frame(height: 1)
                            .padding(.horizontal, 24)
                            .offset(y: geo.size.height * 0.22)

                        Path { path in
                            for s in strokes + (activeStroke.isEmpty ? [] : [activeStroke]) {
                                guard let first = s.first else { continue }
                                path.move(to: first)
                                for pt in s.dropFirst() {
                                    path.addLine(to: pt)
                                }
                            }
                        }
                        .stroke(strokeColor, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                    }
                    .onAppear { canvasSize = geo.size }
                    .onChange(of: geo.size) { _, newSize in canvasSize = newSize }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let pt = value.location
                                if pt.x >= 0, pt.y >= 0, pt.x <= geo.size.width, pt.y <= geo.size.height {
                                    activeStroke.append(pt)
                                }
                            }
                            .onEnded { _ in
                                if activeStroke.count >= 2 {
                                    strokes.append(activeStroke)
                                }
                                activeStroke = []
                            }
                    )
                }
                .frame(height: 240)
                .padding(.horizontal, 20)

                HStack(spacing: 14) {
                    Button {
                        inkHex = "#142033"
                    } label: {
                        Label("Black Ink", systemImage: inkHex == "#142033" ? "checkmark.circle.fill" : "circle")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(RoundedRectangle(cornerRadius: 12).fill(PaperkeepTheme.surface))
                    }
                    .foregroundStyle(PaperkeepTheme.inkPrimary)

                    Button {
                        inkHex = "#1A4B9C"
                    } label: {
                        Label("Blue Ink", systemImage: inkHex == "#1A4B9C" ? "checkmark.circle.fill" : "circle")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(RoundedRectangle(cornerRadius: 12).fill(PaperkeepTheme.surface))
                    }
                    .foregroundStyle(Color(red: 0.10, green: 0.29, blue: 0.61))
                }
                .padding(.horizontal, 20)

                HStack(spacing: 10) {
                    Button {
                        if !strokes.isEmpty {
                            strokes.removeLast()
                        }
                    } label: {
                        Label("Undo Stroke", systemImage: "arrow.uturn.backward")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(strokes.isEmpty ? PaperkeepTheme.inkSecondary.opacity(0.4) : PaperkeepTheme.inkPrimary)
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .background(RoundedRectangle(cornerRadius: 16).fill(PaperkeepTheme.surface))
                            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    }
                    .disabled(strokes.isEmpty)

                    Button {
                        strokes.removeAll()
                        activeStroke.removeAll()
                    } label: {
                        Text("Clear")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(strokes.isEmpty ? PaperkeepTheme.inkSecondary.opacity(0.4) : PaperkeepTheme.inkPrimary)
                            .frame(minWidth: 82, minHeight: 54)
                            .background(RoundedRectangle(cornerRadius: 16).fill(PaperkeepTheme.surface))
                            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(PaperkeepTheme.hairline, lineWidth: 1))
                    }
                    .disabled(strokes.isEmpty)

                    Button {
                        let normalized = normalizedStrokes()
                        guard !normalized.isEmpty else { return }
                        onPlaceSignature(normalized, inkHex)
                    } label: {
                        Text("Place")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(PaperkeepTheme.forestOnPrimary)
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .background(
                                RoundedRectangle(cornerRadius: 16)
                                    .fill(strokes.isEmpty ? PaperkeepTheme.inkSecondary.opacity(0.35) : PaperkeepTheme.forestPrimary)
                            )
                    }
                    .disabled(strokes.isEmpty)
                }
                .padding(.horizontal, 20)

                Spacer()
            }
            .padding(.top, 16)
            .background(PaperkeepTheme.canvas.ignoresSafeArea())
            .navigationTitle("Sign Document")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
        }
    }

    private func normalizedStrokes() -> [SignatureStroke] {
        let w = max(1, canvasSize.width)
        let h = max(1, canvasSize.height)
        return strokes.compactMap { pts in
            guard pts.count >= 2 else { return nil }
            let mapped = pts.map { pt in
                NormalizedPoint(
                    x: min(max(0, pt.x / w), 1),
                    y: min(max(0, 1.0 - (pt.y / h)), 1)
                )
            }
            return SignatureStroke(points: mapped)
        }
    }
}
