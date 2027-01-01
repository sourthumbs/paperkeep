import PaperkeepCore
import SwiftUI
import UIKit

/// Smooth handwritten signature canvas (finger or Apple Pencil) with full multi-color sRGB vector inks,
/// Stroke Undo, Clear, and contrast check on white paper even in Dark Mode.
public struct SignaturePadSheet: View {
    public var onPlaceSignature: ([SignatureStroke], String, Double) -> Void
    public var onCancel: () -> Void

    @State private var strokes: [[CGPoint]] = []
    @State private var activeStroke: [CGPoint] = []
    @State private var inkHex: String = SignatureInkSwatch.curated[0].hex
    @State private var customColor: Color = Color(red: 0.086, green: 0.086, blue: 0.086)
    @State private var canvasSize: CGSize = CGSize(width: 320, height: 220)

    public init(
        onPlaceSignature: @escaping ([SignatureStroke], String, Double) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.onPlaceSignature = onPlaceSignature
        self.onCancel = onCancel
    }

    private var strokeColor: Color {
        let rgb = SignatureInkSwatch.parseSRGBHex(inkHex)
        return Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 1.0)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text("Sign with your finger or Apple Pencil")
                    .font(.headline)
                    .foregroundStyle(PaperkeepTheme.inkSecondary)

                // Always white paper preview even in Dark Mode so ink contrast is truthful!
                GeometryReader { geo in
                    ZStack {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color.white)
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .strokeBorder(PaperkeepTheme.hairline, lineWidth: 1.5)
                            )

                        Rectangle()
                            .fill(Color(white: 0.85))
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
                                } else if let dot = activeStroke.first {
                                    // Preserve isolated dots (periods, lowercase 'i' dots) cleanly!
                                    strokes.append([dot, CGPoint(x: dot.x + 0.8, y: dot.y + 0.8)])
                                }
                                activeStroke = []
                            }
                    )
                }
                .frame(height: 230)
                .padding(.horizontal, 20)

                // Curated High-Contrast Ink Swatches + Custom Color Picker
                VStack(alignment: .leading, spacing: 10) {
                    Text("Ink Color")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PaperkeepTheme.inkSecondary)

                    HStack(spacing: 12) {
                        ForEach(SignatureInkSwatch.curated) { swatch in
                            let selected = inkHex.uppercased() == swatch.hex.uppercased()
                            let rgb = SignatureInkSwatch.parseSRGBHex(swatch.hex)
                            Button {
                                inkHex = swatch.hex
                                customColor = Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 1.0)
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 1.0))
                                        .frame(width: 44, height: 44)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(selected ? PaperkeepTheme.warmGold : PaperkeepTheme.hairline, lineWidth: selected ? 3 : 1)
                                        )
                                    if selected {
                                        Image(systemName: "checkmark")
                                            .font(.callout.weight(.bold))
                                            .foregroundStyle(.white)
                                    }
                                }
                            }
                            .accessibilityLabel("\(swatch.name) ink\(selected ? ", selected" : "")")
                        }

                        Spacer(minLength: 4)

                        ColorPicker("Custom Ink Color", selection: $customColor, supportsOpacity: false)
                            .labelsHidden()
                            .frame(width: 44, height: 44)
                            .onChange(of: customColor) { _, next in
                                inkHex = Self.quantizeToSRGBHex(next)
                            }
                            .accessibilityLabel("Choose custom ink color")
                    }

                    if SignatureInkSwatch.isLowContrastOnWhite(inkHex) {
                        Label("This light color may be hard to read on white paper.", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(PaperkeepTheme.warmGold)
                    }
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
                        let raw = normalizedStrokes()
                        guard !raw.isEmpty else { return }
                        let aspect = Double(max(1, canvasSize.width) / max(1, canvasSize.height))
                        let tightened = CoordinateMath.tightlyNormalizedSignature(strokes: raw, canvasAspect: aspect)
                        onPlaceSignature(tightened.strokes, inkHex, tightened.physicalAspect)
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
            .padding(.top, 14)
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

    private static func quantizeToSRGBHex(_ color: Color) -> String {
        let ui = UIColor(color)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        if let converted = ui.cgColor.converted(to: srgb, intent: .defaultIntent, options: nil),
           let comps = converted.components, comps.count >= 3 {
            return SignatureInkSwatch.formatSRGBHex(r: Double(comps[0]), g: Double(comps[1]), b: Double(comps[2]))
        }
        var r: CGFloat = 0.086, g: CGFloat = 0.086, b: CGFloat = 0.086, a: CGFloat = 1
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return SignatureInkSwatch.formatSRGBHex(r: Double(r), g: Double(g), b: Double(b))
    }
}
