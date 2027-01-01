import PaperkeepCore
import SwiftUI
import UIKit

/// Screen 2 — Live Capture View.
/// Features:
/// - Breathing warm-gold quadrilateral lock-on spring (`0.45 / 0.70`)
/// - One calm, debounced guidance banner (never jittery red warnings!)
/// - 80pt centered tactile shutter button (always available manual escape!)
/// - Shutter-to-paper-stack spring settle (`0.55 / 0.82`)
/// - Dynamic "Turn the card over" prompt when a card-shaped scan is detected
/// - Optional Apple VisionKit scanner mode when supported on device
public struct CameraScanView: View {
    @Bindable public var store: PaperkeepStore
    public let documentID: UUID
    public var retakePageID: UUID?
    public var onFinished: (UUID) -> Void

    @State private var camera = CameraCaptureController()
    @State private var voiceEngine = VoiceGuidanceEngine()
    @State private var showingVisionKit = false
    @State private var shutterFlashVisible = false
    @State private var stackPulse = false
    @State private var cardFlipPromptActive = false
    @State private var isSavingCapture = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        store: PaperkeepStore,
        documentID: UUID,
        retakePageID: UUID? = nil,
        onFinished: @escaping (UUID) -> Void
    ) {
        self.store = store
        self.documentID = documentID
        self.retakePageID = retakePageID
        self.onFinished = onFinished
    }

    private var currentDocument: ScanDocument? {
        store.document(id: documentID)
    }

    private var pageCount: Int {
        currentDocument?.pages.count ?? 0
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 1. Live Camera Feed OR Simulator Demo Studio Stage
            if camera.authorizationState == .authorized && camera.isHardwareCameraAvailable {
                CameraPreviewView(
                    session: camera.previewSession,
                    onTapToFocus: { devicePoint in
                        camera.focus(atDevicePoint: devicePoint)
                    }
                )
                .ignoresSafeArea()
            } else if camera.authorizationState == .denied {
                cameraPermissionDeniedView
            } else {
                simulatorPreviewStage
            }

            // 2. Breathing Warm-Gold Document Quadrilateral Overlay
            if let quad = camera.detectedQuad, camera.isRunning {
                DocumentQuadOverlay(
                    quad: quad,
                    stabilityProgress: camera.stabilityProgress,
                    reduceMotion: reduceMotion
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }

            // 3. Soft White Shutter Flash (disabled under Reduce Motion)
            if shutterFlashVisible && !reduceMotion {
                Color.white
                    .opacity(0.65)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            // 4. Calm Top & Bottom Capture Chrome
            VStack(spacing: 0) {
                topCalmBar
                Spacer()
                if cardFlipPromptActive {
                    cardFlipBanner
                        .padding(.bottom, 14)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                bottomCaptureDeck
            }
            .animation(PaperkeepTheme.sheetCalmAnimation(reduceMotion: reduceMotion), value: cardFlipPromptActive)
        }
        .statusBarHidden(true)
        .onAppear {
            camera.autoCaptureEnabled = store.autoCaptureEnabled
            voiceEngine.isEnabled = store.voiceGuidanceEnabled
            camera.activeCaptureContext = CaptureContext(
                targetDocumentID: documentID,
                retakePageID: retakePageID
            )
            camera.onCaptureCompleted = { result in
                Task { @MainActor in
                    await persistCapture(result)
                }
            }
            Task {
                await camera.startIfAuthorized()
            }
        }
        .onDisappear {
            camera.stop()
            voiceEngine.stop()
        }
        .onChange(of: camera.guidance) { _, nextGuidance in
            voiceEngine.announceGuidance(nextGuidance)
        }
        .fullScreenCover(isPresented: $showingVisionKit) {
            VisionKitScannerBridge(
                onScanCompleted: { pages in
                    showingVisionKit = false
                    Task {
                        for data in pages {
                            _ = try? await store.appendCapturedPage(
                                to: documentID,
                                jpegData: data,
                                autoDetectStillQuad: false
                            )
                        }
                        onFinished(documentID)
                    }
                },
                onCancel: {
                    showingVisionKit = false
                },
                onError: { msg in
                    showingVisionKit = false
                    store.showBanner(msg)
                }
            )
            .ignoresSafeArea()
        }
    }

    // MARK: - Top Calm Bar

    private var topCalmBar: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    onFinished(documentID)
                } label: {
                    Text(pageCount == 0 ? "Cancel" : "Close")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 48)
                        .background(Capsule().fill(.black.opacity(0.55)))
                }
                .accessibilityIdentifier("camera.cancelButton")

                Spacer()

                if camera.hasTorch {
                    Button {
                        camera.toggleTorch()
                    } label: {
                        Label(camera.isTorchOn ? "Light On" : "Light", systemImage: camera.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(camera.isTorchOn ? .black : .white)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 48)
                            .background(Capsule().fill(camera.isTorchOn ? PaperkeepTheme.warmGold : .black.opacity(0.55)))
                    }
                    .accessibilityLabel(camera.isTorchOn ? "Turn camera light off" : "Turn camera light on")
                }

                if VisionKitScannerBridge.isSupported && retakePageID == nil {
                    Button {
                        camera.stop()
                        showingVisionKit = true
                    } label: {
                        Label("Classic", systemImage: "viewfinder")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 48)
                            .background(Capsule().fill(.black.opacity(0.55)))
                    }
                    .accessibilityLabel("Switch to Apple Classic Scanner")
                }
            }

            // Single calm debounced guidance pill
            Text(activeBannerText)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(
                    Capsule()
                        .fill(.black.opacity(0.66))
                        .overlay(
                            Capsule()
                                .strokeBorder(PaperkeepTheme.warmGold.opacity(0.65), lineWidth: 1.5)
                        )
                )
                .accessibilityLabel(activeBannerText)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
    }

    private var activeBannerText: String {
        if camera.isInterrupted {
            return "Camera paused — return when ready"
        }
        if isSavingCapture {
            return "Saving page…"
        }
        if !camera.isHardwareCameraAvailable {
            return "Tap the big white button to scan a sample page"
        }
        if retakePageID != nil {
            return "Line up the page to retake"
        }
        return camera.guidance.rawValue
    }

    // MARK: - Dynamic Card Flip Prompt

    private var cardFlipBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "rectangle.portrait.rotate")
                .font(.title2)
                .foregroundStyle(PaperkeepTheme.warmGold)
            Text("Front saved. Turn the card over to scan the back — or tap Done.")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(PaperkeepTheme.forestPrimary.opacity(0.95))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(PaperkeepTheme.warmGold, lineWidth: 1.5)
                )
        )
        .padding(.horizontal, 18)
    }

    // MARK: - Bottom Capture Deck (80pt Centered Shutter!)

    private var bottomCaptureDeck: some View {
        VStack(spacing: 14) {
            HStack(alignment: .center) {
                // Left: Animated Paper Stack Thumbnail Badge
                Group {
                    if pageCount > 0, let lastPage = currentDocument?.pages.last {
                        Button {
                            onFinished(documentID)
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                BoundedDiskImageView(
                                    url: store.thumbnailURL(docID: documentID, page: lastPage),
                                    maxPixelSize: 160,
                                    contentMode: .fill
                                )
                                .frame(width: 58, height: 74)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(.white, lineWidth: 2)
                                )
                                .scaleEffect(stackPulse && !reduceMotion ? 1.12 : 1.0)
                                .animation(PaperkeepTheme.pageSettleAnimation(reduceMotion: reduceMotion), value: stackPulse)

                                Text("\(pageCount)")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(PaperkeepTheme.warmGold))
                                    .offset(x: 8, y: -8)
                            }
                        }
                        .accessibilityLabel("View \(pageCount) scanned pages")
                    } else {
                        Color.clear.frame(width: 72, height: 74)
                    }
                }
                .frame(width: 86, alignment: .leading)

                Spacer()

                // Center: Giant 80pt Tactile Shutter Button (ALWAYS clickable!)
                Button {
                    camera.triggerManualCapture()
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(.white.opacity(0.35), lineWidth: 5)
                            .frame(width: 88, height: 88)

                        // Golden Stability Lock-On Halo
                        Circle()
                            .trim(from: 0, to: CGFloat(max(0.0, min(1.0, camera.stabilityProgress))))
                            .stroke(PaperkeepTheme.warmGold, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 88, height: 88)
                            .animation(PaperkeepTheme.quadLockAnimation(reduceMotion: reduceMotion), value: camera.stabilityProgress)

                        Circle()
                            .fill(isSavingCapture ? Color.white.opacity(0.6) : Color.white)
                            .frame(width: 70, height: 70)
                    }
                }
                .disabled(isSavingCapture)
                .buttonStyle(PaperkeepTactileButtonStyle())
                .accessibilityLabel("Take scan photo")
                .accessibilityIdentifier("camera.shutterButton")

                Spacer()

                // Right: Prominent High-Contrast "Done" Pill
                Group {
                    if pageCount > 0 && retakePageID == nil {
                        Button {
                            onFinished(documentID)
                        } label: {
                            Text("Done (\(pageCount))")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .frame(minWidth: 86, minHeight: 54)
                                .background(
                                    Capsule()
                                        .fill(PaperkeepTheme.forestPrimary)
                                        .overlay(Capsule().strokeBorder(PaperkeepTheme.warmGold, lineWidth: 1.5))
                                )
                        }
                        .buttonStyle(PaperkeepTactileButtonStyle())
                        .accessibilityIdentifier("camera.doneButton")
                    } else {
                        // Auto / Manual capture calm toggle when 0 pages captured yet
                        Button {
                            store.autoCaptureEnabled.toggle()
                            camera.autoCaptureEnabled = store.autoCaptureEnabled
                        } label: {
                            Text(store.autoCaptureEnabled ? "Auto" : "Manual")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .frame(minWidth: 82, minHeight: 48)
                                .background(Capsule().fill(.white.opacity(0.18)))
                        }
                        .accessibilityLabel(store.autoCaptureEnabled ? "Automatic capture is on. Double tap for manual capture." : "Manual capture is on. Double tap for automatic capture.")
                    }
                }
                .frame(width: 104, alignment: .trailing)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 28)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.0), .black.opacity(0.75), .black.opacity(0.92)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
    }

    // MARK: - Camera Permission Denied & Simulator Studio Stage

    private var cameraPermissionDeniedView: some View {
        VStack(spacing: 18) {
            Image(systemName: "camera.fill")
                .font(.system(size: 48))
                .foregroundStyle(PaperkeepTheme.warmGold)
            Text("Camera Access Needed")
                .font(.title2.weight(.bold))
                .foregroundStyle(.white)
            Text("Paperkeep needs your camera to scan paper documents. Your scans stay privately on your iPhone.")
                .font(.body)
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Text("Open iPhone Settings")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 24)
                    .frame(minHeight: 54)
                    .background(Capsule().fill(PaperkeepTheme.warmGold))
            }
        }
    }

    private var simulatorPreviewStage: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.11, green: 0.14, blue: 0.13), Color(red: 0.06, green: 0.08, blue: 0.08)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            // Crisp sample paper preview card centered in the golden viewfinder guide
            VStack(spacing: 16) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(red: 0.99, green: 0.985, blue: 0.965))
                    .frame(width: 248, height: 326)
                    .overlay(
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Community Pharmacy")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(.black)
                            Text("Date: 01/01/2027")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Divider()
                            HStack {
                                Text("Prescription Refill")
                                Spacer()
                                Text("$14.50")
                            }
                            .font(.subheadline)
                            .foregroundStyle(.black.opacity(0.85))
                            HStack {
                                Text("Vitamin D3 2000 IU")
                                Spacer()
                                Text("$12.25")
                            }
                            .font(.subheadline)
                            .foregroundStyle(.black.opacity(0.85))
                            Spacer()
                            HStack {
                                Text("TOTAL")
                                    .font(.headline.bold())
                                Spacer()
                                Text("$26.75")
                                    .font(.headline.bold())
                            }
                            .foregroundStyle(.black)
                        }
                        .padding(22)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(PaperkeepTheme.warmGold, lineWidth: 3)
                    )
                    .shadow(color: PaperkeepTheme.warmGold.opacity(0.28), radius: 20)
            }
        }
    }

    // MARK: - Durable Capture Persistence (P0.3 + P0.4 Compliant!)

    private func persistCapture(_ result: CapturedFrameResult) async {
        isSavingCapture = true
        defer { isSavingCapture = false }

        do {
            let targetDocID = result.context.targetDocumentID
            if let retakeID = result.context.retakePageID {
                await store.retakePage(docID: targetDocID, pageID: retakeID, newJPEG: result.jpegData)
                triggerCaptureSuccessFeedback(pageNumber: 1, isCardFront: false)
                onFinished(targetDocID)
                return
            }

            let isCardBack = cardFlipPromptActive
            let (updatedDoc, _) = try await store.appendCapturedPage(
                to: targetDocID,
                jpegData: result.jpegData,
                autoDetectStillQuad: camera.isHardwareCameraAvailable,
                isCardBackSide: isCardBack,
                looksLikeCard: result.looksLikeCard
            )

            // P0.4: Haptic, flash, paper-stack spring & voice confirmation ONLY AFTER durable persistence succeeds!
            let shouldOfferCardBack = result.looksLikeCard && updatedDoc.pages.count == 1
            cardFlipPromptActive = shouldOfferCardBack
            triggerCaptureSuccessFeedback(pageNumber: updatedDoc.pages.count, isCardFront: shouldOfferCardBack)

            if isCardBack && updatedDoc.pages.count == 2 {
                // Both sides of the card captured cleanly -> proceed straight to Review!
                onFinished(targetDocID)
            }
        } catch {
            store.showBanner("Could not save scan. Please check available iPhone storage.")
        }
    }

    private func triggerCaptureSuccessFeedback(pageNumber: Int, isCardFront: Bool) {
        let haptic = UIImpactFeedbackGenerator(style: .medium)
        haptic.impactOccurred()

        voiceEngine.announceCaptured(pageNumber: pageNumber, isCardFront: isCardFront)

        if !reduceMotion {
            shutterFlashVisible = true
            stackPulse = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(160))
                shutterFlashVisible = false
                try? await Task.sleep(for: .milliseconds(220))
                stackPulse = false
            }
        }
    }
}

// MARK: - Breathing Warm-Gold Document Quadrilateral Overlay

private struct DocumentQuadOverlay: View {
    let quad: NormalizedQuad
    let stabilityProgress: Double
    let reduceMotion: Bool

    var body: some View {
        GeometryReader { geo in
            let pts = mappedPoints(in: geo.size)
            ZStack {
                Path { path in
                    path.move(to: pts[0])
                    path.addLine(to: pts[1])
                    path.addLine(to: pts[2])
                    path.addLine(to: pts[3])
                    path.closeSubpath()
                }
                .fill(PaperkeepTheme.goldWash.opacity(0.6 + stabilityProgress * 0.4))

                Path { path in
                    path.move(to: pts[0])
                    path.addLine(to: pts[1])
                    path.addLine(to: pts[2])
                    path.addLine(to: pts[3])
                    path.closeSubpath()
                }
                .stroke(PaperkeepTheme.warmGold, style: StrokeStyle(lineWidth: 3.5, lineJoin: .round))

                ForEach(0..<4, id: \.self) { idx in
                    Circle()
                        .fill(PaperkeepTheme.warmGold)
                        .frame(width: 12, height: 12)
                        .position(pts[idx])
                }
            }
            .animation(PaperkeepTheme.quadLockAnimation(reduceMotion: reduceMotion), value: quad)
        }
    }

    private func mappedPoints(in size: CGSize) -> [CGPoint] {
        // Vision bottom-left (0...1) -> SwiftUI top-left points
        [quad.topLeft, quad.topRight, quad.bottomRight, quad.bottomLeft].map { p in
            CGPoint(x: p.x * size.width, y: (1.0 - p.y) * size.height)
        }
    }
}
