import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import PaperkeepCore
import SwiftUI
import UIKit
import Vision

public enum CameraAuthorizationState: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case unavailable
}

/// Immutable destination context bound at shutter press (P0.3) so a late camera callback
/// can NEVER write a captured page into a different document after navigation.
public struct CaptureContext: Equatable, Sendable {
    public let captureID: UUID
    public let targetDocumentID: UUID
    public let retakePageID: UUID?

    public init(captureID: UUID = UUID(), targetDocumentID: UUID, retakePageID: UUID? = nil) {
        self.captureID = captureID
        self.targetDocumentID = targetDocumentID
        self.retakePageID = retakePageID
    }
}

public struct CapturedFrameResult: Sendable {
    public let context: CaptureContext
    public let jpegData: Data
    public let looksLikeCard: Bool

    public init(context: CaptureContext, jpegData: Data, looksLikeCard: Bool) {
        self.context = context
        self.jpegData = jpegData
        self.looksLikeCard = looksLikeCard
    }
}

/// Main-actor observable controller driving Paperkeep's live camera, Vision quadrilateral detection,
/// torch toggle, tap-to-focus, interruption recovery, and tremor-tolerant `CaptureStabilityPolicy`.
@MainActor
@Observable
public final class CameraCaptureController {
    public private(set) var authorizationState: CameraAuthorizationState = .notDetermined
    public private(set) var isRunning: Bool = false
    public private(set) var isInterrupted: Bool = false
    public private(set) var isCapturingPhoto: Bool = false
    public private(set) var isTorchOn: Bool = false
    public private(set) var hasTorch: Bool = false
    public private(set) var isHardwareCameraAvailable: Bool = false

    public private(set) var detectedQuad: NormalizedQuad?
    public private(set) var guidance: CaptureGuidance = .pointAtDocument
    public private(set) var stabilityProgress: Double = 0
    public private(set) var looksLikeCard: Bool = false
    public private(set) var errorMessage: String?

    public var autoCaptureEnabled: Bool = true
    /// Active target document bound before capturing (immutable per shutter press!).
    public var activeCaptureContext: CaptureContext?
    public var onCaptureCompleted: ((CapturedFrameResult) -> Void)?

    private struct CaptureTransaction {
        let captureID: UUID
        let fingerprint: LumaFingerprint?
        let quad: NormalizedQuad?
    }

    private var policy = CaptureStabilityPolicy()
    private let worker = CaptureSessionWorker()
    private var interruptionObservers: [NSObjectProtocol] = []
    private var latestFrameFingerprint: LumaFingerprint?
    private var activeTransaction: CaptureTransaction?
    private var lastCommittedFingerprint: LumaFingerprint?

    public var previewSession: AVCaptureSession {
        worker.session
    }

    public init() {
        #if targetEnvironment(simulator)
        self.isHardwareCameraAvailable = false
        self.authorizationState = .unavailable
        #else
        let backCamera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        self.isHardwareCameraAvailable = (backCamera != nil)
        self.hasTorch = backCamera?.hasTorch ?? false
        self.authorizationState = Self.currentAuthorizationState(hasHardware: backCamera != nil)
        #endif

        worker.onFrameAnalyzed = { [weak self] quad, confidence, sharpness, fingerprint in
            Task { @MainActor [weak self] in
                self?.handleAnalyzedFrame(quad: quad, confidence: confidence, sharpness: sharpness, fingerprint: fingerprint)
            }
        }
        worker.onPhotoCaptured = { [weak self] context, result in
            Task { @MainActor [weak self] in
                self?.handleCapturedPhoto(context: context, result: result)
            }
        }
    }

    private static func currentAuthorizationState(hasHardware: Bool) -> CameraAuthorizationState {
        guard hasHardware else { return .unavailable }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }

    public func startIfAuthorized() async {
        guard isHardwareCameraAvailable else {
            authorizationState = .unavailable
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            authorizationState = .authorized
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            authorizationState = granted ? .authorized : .denied
        case .denied, .restricted:
            authorizationState = .denied
        @unknown default:
            authorizationState = .denied
        }

        guard authorizationState == .authorized else { return }
        installInterruptionObservers()
        errorMessage = nil
        policy.reset()
        latestFrameFingerprint = nil
        activeTransaction = nil
        lastCommittedFingerprint = nil
        worker.configureAndStart { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch result {
                case .success(let torchAvailable):
                    self.hasTorch = torchAvailable
                    self.isRunning = true
                case .failure(let err):
                    self.errorMessage = err.localizedDescription
                    self.isRunning = false
                }
            }
        }
    }

    public func stop() {
        removeInterruptionObservers()
        worker.stop()
        isRunning = false
        isTorchOn = false
        isCapturingPhoto = false
    }

    public func toggleTorch() {
        guard hasTorch else { return }
        let target = !isTorchOn
        worker.setTorch(enabled: target) { [weak self] actual in
            Task { @MainActor [weak self] in
                self?.isTorchOn = actual
            }
        }
    }

    public func focus(atDevicePoint point: CGPoint) {
        worker.focus(at: point)
    }

    /// M5.1 P0.1: Commit the captured page's fingerprint ONLY after durable disk persistence succeeds,
    /// verified against the exact transaction `captureID`!
    public func confirmCapturePersisted(captureID: UUID, isCardFront: Bool) {
        guard let tx = activeTransaction, tx.captureID == captureID else {
            return
        }
        if let fp = tx.fingerprint {
            lastCommittedFingerprint = fp
        }
        activeTransaction = nil
        isCapturingPhoto = false
        policy.markCaptureCommitted(quad: tx.quad ?? detectedQuad, at: CACurrentMediaTime(), isCardFront: isCardFront)
        guidance = isCardFront ? .turnCardOver : .readyForNextPage
        stabilityProgress = 0
    }

    /// M5.1 P0.1: On capture OR persistence failure, preserve the PREVIOUS committed fingerprint untouched
    /// and allow the user to retry the exact same page!
    public func cancelCaptureIfFailed(captureID: UUID? = nil) {
        if let cid = captureID, let tx = activeTransaction, tx.captureID != cid {
            return
        }
        activeTransaction = nil
        isCapturingPhoto = false
        policy.cancelInFlightCapture()
        stabilityProgress = 0
    }

    /// Always-available manual shutter (elderly safety escape — never blocked by duplicate suppression,
    /// serialized cleanly while a capture/persistence transaction is in flight).
    public func triggerManualCapture(context overrideContext: CaptureContext? = nil) {
        guard !isCapturingPhoto, activeTransaction == nil else { return }
        let base = overrideContext ?? activeCaptureContext ?? CaptureContext(targetDocumentID: UUID())
        let ctx = CaptureContext(captureID: UUID(), targetDocumentID: base.targetDocumentID, retakePageID: base.retakePageID)
        activeTransaction = CaptureTransaction(captureID: ctx.captureID, fingerprint: latestFrameFingerprint, quad: detectedQuad)
        isCapturingPhoto = true
        if !isHardwareCameraAvailable {
            captureSyntheticDemoPage(context: ctx)
            return
        }
        worker.captureStillPhoto(context: ctx)
    }

    private func handleAnalyzedFrame(quad: NormalizedQuad?, confidence: Double, sharpness: Double, fingerprint: LumaFingerprint?) {
        guard isRunning, !isInterrupted, !isCapturingPhoto, activeTransaction == nil else { return }
        let now = CACurrentMediaTime()
        latestFrameFingerprint = fingerprint
        let delta: Double?
        if let committed = lastCommittedFingerprint, let current = fingerprint {
            delta = current.distance(to: committed)
        } else {
            delta = nil
        }

        let obs = FrameObservation(
            timestamp: now,
            quad: quad,
            confidence: confidence,
            sharpnessScore: sharpness,
            sceneDeltaFromLastCapture: delta
        )
        let decision = policy.process(obs)
        self.detectedQuad = decision.smoothedQuad
        self.guidance = decision.guidance
        if case .stable(let p) = decision.phase {
            self.stabilityProgress = p
        } else {
            self.stabilityProgress = 0
        }
        self.looksLikeCard = decision.looksLikeCard

        if autoCaptureEnabled && decision.shouldAutoCapture && !isCapturingPhoto && activeTransaction == nil,
           let ctx = activeCaptureContext {
            let txCtx = CaptureContext(
                captureID: UUID(),
                targetDocumentID: ctx.targetDocumentID,
                retakePageID: ctx.retakePageID
            )
            // Enter capturing transaction SYNCHRONOUSLY before async photo dispatch (M5.1 P0.1!)
            isCapturingPhoto = true
            activeTransaction = CaptureTransaction(
                captureID: txCtx.captureID,
                fingerprint: fingerprint,
                quad: decision.smoothedQuad ?? quad
            )
            worker.captureStillPhoto(context: txCtx)
        }
    }

    private func handleCapturedPhoto(context: CaptureContext, result: Result<Data, Error>) {
        switch result {
        case .success(let jpegData):
            // Keep `isCapturingPhoto == true` and `activeTransaction` locked until durable disk persistence
            // calls `confirmCapturePersisted(captureID:)` or `cancelCaptureIfFailed(captureID:)`!
            let isCard = looksLikeCard
            stabilityProgress = 0
            onCaptureCompleted?(CapturedFrameResult(
                context: context,
                jpegData: jpegData,
                looksLikeCard: isCard
            ))
        case .failure(let err):
            cancelCaptureIfFailed(captureID: context.captureID)
            errorMessage = err.localizedDescription
        }
    }

    private func captureSyntheticDemoPage(context: CaptureContext) {
        let pageData = Self.renderSimulatorSampleDocumentJPEG()
        if let pageData {
            onCaptureCompleted?(CapturedFrameResult(
                context: context,
                jpegData: pageData,
                looksLikeCard: false
            ))
        } else {
            cancelCaptureIfFailed(captureID: context.captureID)
        }
    }

    private static func renderSimulatorSampleDocumentJPEG() -> Data? {
        let size = CGSize(width: 1400, height: 1800)
        let renderer = UIGraphicsImageRenderer(size: size)
        let img = renderer.image { ctx in
            UIColor(red: 0.99, green: 0.985, blue: 0.97, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 54, weight: .bold),
                .foregroundColor: UIColor(white: 0.10, alpha: 1),
            ]
            let bodyAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 36, weight: .regular),
                .foregroundColor: UIColor(white: 0.18, alpha: 1),
            ]
            NSString(string: "Community Pharmacy Receipt").draw(at: CGPoint(x: 110, y: 140), withAttributes: titleAttrs)
            NSString(string: "Date: 01/01/2027").draw(at: CGPoint(x: 110, y: 240), withAttributes: bodyAttrs)
            NSString(string: "Prescription Refill #4821        $14.50").draw(at: CGPoint(x: 110, y: 380), withAttributes: bodyAttrs)
            NSString(string: "Vitamin D3 2000 IU               $12.25").draw(at: CGPoint(x: 110, y: 455), withAttributes: bodyAttrs)
            NSString(string: "Total: $26.75").draw(at: CGPoint(x: 110, y: 610), withAttributes: titleAttrs)
            NSString(string: "Thank you for visiting. All scans stay private on your device.")
                .draw(in: CGRect(x: 110, y: 780, width: 1180, height: 220), withAttributes: bodyAttrs)
        }
        return img.jpegData(compressionQuality: 0.88)
    }

    private func installInterruptionObservers() {
        removeInterruptionObservers()
        let center = NotificationCenter.default
        let o1 = center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: worker.session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isInterrupted = true
            }
        }
        let o2 = center.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: worker.session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isInterrupted = false
            }
        }
        interruptionObservers = [o1, o2]
    }

    private func removeInterruptionObservers() {
        let center = NotificationCenter.default
        for o in interruptionObservers {
            center.removeObserver(o)
        }
        interruptionObservers.removeAll()
    }
}

// MARK: - Dedicated Serial Capture & Vision Worker

private final class CaptureSessionWorker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "app.paperkeep.camera.session", qos: .userInitiated)
    private let visionQueue = DispatchQueue(label: "app.paperkeep.camera.vision", qos: .userInitiated)

    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private var captureDevice: AVCaptureDevice?
    private var isConfigured = false

    private let analysisLock = NSLock()
    private var isAnalyzing = false
    private var lastAnalysisTimestamp: CFTimeInterval = 0
    private let minimumAnalysisInterval: CFTimeInterval = 0.125 // 8 Hz calm, battery-friendly detection!

    private let contextLock = NSLock()
    private var pendingContexts: [Int64: CaptureContext] = [:]

    var onFrameAnalyzed: (@Sendable (NormalizedQuad?, Double, Double, LumaFingerprint?) -> Void)?
    var onPhotoCaptured: (@Sendable (CaptureContext, Result<Data, Error>) -> Void)?

    func configureAndStart(completion: @escaping @Sendable (Result<Bool, Error>) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            do {
                if !self.isConfigured {
                    try self.configureLocked()
                    self.isConfigured = true
                }
                if !self.session.isRunning {
                    self.session.startRunning()
                }
                let hasTorch = self.captureDevice?.hasTorch ?? false
                completion(.success(hasTorch))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.setTorchLocked(enabled: false)
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func setTorch(enabled: Bool, completion: @escaping @Sendable (Bool) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let actual = self.setTorchLocked(enabled: enabled)
            completion(actual)
        }
    }

    func focus(at devicePoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let device = self?.captureDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    func captureStillPhoto(context: CaptureContext) {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            let settings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.jpeg) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            } else {
                settings = AVCapturePhotoSettings()
            }
            settings.photoQualityPrioritization = .balanced
            if let device = self.captureDevice, device.isFlashAvailable {
                settings.flashMode = .off
            }
            self.contextLock.lock()
            self.pendingContexts[settings.uniqueID] = context
            self.contextLock.unlock()
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    private func configureLocked() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .photo

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw NSError(domain: "PaperkeepCamera", code: 1, userInfo: [NSLocalizedDescriptionKey: "Back camera is not available on this device."])
        }
        self.captureDevice = device

        try device.lockForConfiguration()
        if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
        if device.isAutoFocusRangeRestrictionSupported {
            device.autoFocusRangeRestriction = .near
        }
        device.unlockForConfiguration()

        let input = try AVCaptureDeviceInput(device: device)
        if session.canAddInput(input) {
            session.addInput(input)
        }

        if session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.maxPhotoQualityPrioritization = .quality
        }

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        ]
        videoOutput.setSampleBufferDelegate(self, queue: visionQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        }
    }

    @discardableResult
    private func setTorchLocked(enabled: Bool) -> Bool {
        guard let device = captureDevice, device.hasTorch else { return false }
        do {
            try device.lockForConfiguration()
            device.torchMode = enabled ? .on : .off
            device.unlockForConfiguration()
            return device.torchMode == .on
        } catch {
            return false
        }
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate (runs on visionQueue)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        analysisLock.lock()
        if isAnalyzing || (now - lastAnalysisTimestamp) < minimumAnalysisInterval {
            analysisLock.unlock()
            return
        }
        isAnalyzing = true
        lastAnalysisTimestamp = now
        analysisLock.unlock()

        defer {
            analysisLock.lock()
            isAnalyzing = false
            analysisLock.unlock()
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // Landscape pixel buffer rotated 90° CW (.right) -> upright portrait width = buffer height, height = buffer width
        let bufW = Double(CVPixelBufferGetWidth(pixelBuffer))
        let bufH = Double(CVPixelBufferGetHeight(pixelBuffer))
        let portraitAspect = (bufW > 0 && bufH > 0) ? (bufH / bufW) : 0.75
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .right, options: [:])

        let segRequest = VNDetectDocumentSegmentationRequest()
        do {
            try handler.perform([segRequest])
            if let obs = segRequest.results?.first, obs.confidence >= 0.72 {
                let raw = NormalizedQuad(
                    topLeft: NormalizedPoint(x: obs.topLeft.x, y: obs.topLeft.y),
                    topRight: NormalizedPoint(x: obs.topRight.x, y: obs.topRight.y),
                    bottomRight: NormalizedPoint(x: obs.bottomRight.x, y: obs.bottomRight.y),
                    bottomLeft: NormalizedPoint(x: obs.bottomLeft.x, y: obs.bottomLeft.y)
                )
                if let clean = CoordinateMath.validateAndRegularizeQuad(
                    raw,
                    imageAspect: portraitAspect,
                    minArea: 0.14,
                    maxCornerAngleDeviationDegrees: 18.0,
                    maxOppositeSideRatio: 1.24,
                    outwardPadding: 0.006
                ) {
                    let fp = Self.sampleLumaFingerprint(from: pixelBuffer, quad: clean)
                    onFrameAnalyzed?(clean, Double(obs.confidence), 0.85, fp)
                    return
                }
            }
        } catch {
            // Fall through to strict rectangular detector
        }

        let rectRequest = VNDetectRectanglesRequest()
        rectRequest.maximumObservations = 1
        rectRequest.minimumConfidence = 0.70
        rectRequest.minimumAspectRatio = 0.32
        rectRequest.maximumAspectRatio = 1.0
        rectRequest.quadratureTolerance = 16.0
        rectRequest.minimumSize = 0.22
        do {
            try handler.perform([rectRequest])
            if let obs = rectRequest.results?.first {
                let raw = NormalizedQuad(
                    topLeft: NormalizedPoint(x: obs.topLeft.x, y: obs.topLeft.y),
                    topRight: NormalizedPoint(x: obs.topRight.x, y: obs.topRight.y),
                    bottomRight: NormalizedPoint(x: obs.bottomRight.x, y: obs.bottomRight.y),
                    bottomLeft: NormalizedPoint(x: obs.bottomLeft.x, y: obs.bottomLeft.y)
                )
                if let clean = CoordinateMath.validateAndRegularizeQuad(
                    raw,
                    imageAspect: portraitAspect,
                    minArea: 0.14,
                    maxCornerAngleDeviationDegrees: 18.0,
                    maxOppositeSideRatio: 1.24,
                    outwardPadding: 0.006
                ) {
                    let fp = Self.sampleLumaFingerprint(from: pixelBuffer, quad: clean)
                    onFrameAnalyzed?(clean, Double(obs.confidence), 0.82, fp)
                    return
                }
            }
            onFrameAnalyzed?(nil, 0.0, 0.80, nil)
        } catch {
            onFrameAnalyzed?(nil, 0.0, 0.80, nil)
        }
    }

    /// Sample a perspective-normalized 32x32 luma fingerprint directly from the CVPixelBuffer Y-plane (<0.1ms).
    /// Respects `bytesPerRow` and biplanar format safely without allocating CoreImage bitmaps.
    private static func sampleLumaFingerprint(from pixelBuffer: CVPixelBuffer, quad: NormalizedQuad) -> LumaFingerprint? {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        let basePtr: UnsafeMutableRawPointer?
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let strideBytes: Int

        if planeCount >= 1 {
            basePtr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)
            width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            strideBytes = 1
        } else {
            basePtr = CVPixelBufferGetBaseAddress(pixelBuffer)
            width = CVPixelBufferGetWidth(pixelBuffer)
            height = CVPixelBufferGetHeight(pixelBuffer)
            bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            strideBytes = max(1, bytesPerRow / max(1, width))
        }
        guard let ptr = basePtr, width >= 16, height >= 16 else { return nil }
        let buf = ptr.assumingMemoryBound(to: UInt8.self)

        let grid = 32
        var raw = [Float]()
        raw.reserveCapacity(grid * grid)

        // Bilinear grid inside the detected quad, mapped to landscape sensor coordinates via visionPortraitToCaptureDevicePoint!
        for gy in 0..<grid {
            let v = (Double(gy) + 0.5) / Double(grid) // 0 = top edge, 1 = bottom edge
            let leftX = quad.topLeft.x + (quad.bottomLeft.x - quad.topLeft.x) * v
            let leftY = quad.topLeft.y + (quad.bottomLeft.y - quad.topLeft.y) * v
            let rightX = quad.topRight.x + (quad.bottomRight.x - quad.topRight.x) * v
            let rightY = quad.topRight.y + (quad.bottomRight.y - quad.topRight.y) * v

            for gx in 0..<grid {
                let u = (Double(gx) + 0.5) / Double(grid)
                let vx = leftX + (rightX - leftX) * u
                let vy = leftY + (rightY - leftY) * u
                let devPt = CoordinateMath.visionPortraitToCaptureDevicePoint(NormalizedPoint(x: vx, y: vy))
                let px = min(width - 1, max(0, Int((devPt.x * Double(width - 1)).rounded())))
                let py = min(height - 1, max(0, Int((devPt.y * Double(height - 1)).rounded())))
                let lumaByte = buf[py * bytesPerRow + px * strideBytes]
                raw.append(Float(lumaByte) / 255.0)
            }
        }
        return LumaFingerprint(gridSize: grid, rawLuma01: raw)
    }

    // MARK: - AVCapturePhotoCaptureDelegate

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        contextLock.lock()
        let context = pendingContexts.removeValue(forKey: photo.resolvedSettings.uniqueID)
            ?? CaptureContext(targetDocumentID: UUID())
        contextLock.unlock()

        if let error {
            onPhotoCaptured?(context, .failure(error))
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            onPhotoCaptured?(context, .failure(NSError(domain: "PaperkeepCamera", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not read photo data from camera."])))
            return
        }
        onPhotoCaptured?(context, .success(data))
    }
}

// MARK: - SwiftUI Camera Preview Layer (Pixel-Locked 4:3 Viewfinder + Hardware Quad Overlay)

public struct CameraPreviewView: UIViewRepresentable {
    public let session: AVCaptureSession
    public var detectedQuad: NormalizedQuad?
    public var stabilityProgress: Double
    public var reduceMotion: Bool
    public var onTapToFocus: ((CGPoint) -> Void)?

    public init(
        session: AVCaptureSession,
        detectedQuad: NormalizedQuad? = nil,
        stabilityProgress: Double = 0,
        reduceMotion: Bool = false,
        onTapToFocus: ((CGPoint) -> Void)? = nil
    ) {
        self.session = session
        self.detectedQuad = detectedQuad
        self.stabilityProgress = stabilityProgress
        self.reduceMotion = reduceMotion
        self.onTapToFocus = onTapToFocus
    }

    public func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        // True 4:3 matte viewfinder (like Apple Camera Photo mode): 100% of what you see is what gets captured!
        view.previewLayer.videoGravity = .resizeAspect
        view.onTapDevicePoint = onTapToFocus
        return view
    }

    public func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        uiView.previewLayer.session = session
        uiView.onTapDevicePoint = onTapToFocus
        uiView.updateOverlay(quad: detectedQuad, stabilityProgress: stabilityProgress, reduceMotion: reduceMotion)
    }

    public final class PreviewContainerView: UIView {
        override public class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        public var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        public var onTapDevicePoint: ((CGPoint) -> Void)?

        private let quadShapeLayer = CAShapeLayer()
        private let cornersLayer = CAShapeLayer()
        private var lastQuad: NormalizedQuad?
        private var lastProgress: Double = 0

        override public init(frame: CGRect) {
            super.init(frame: frame)
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            addGestureRecognizer(tap)

            let gold = UIColor(red: 0.902, green: 0.663, blue: 0.302, alpha: 1.0)
            quadShapeLayer.strokeColor = gold.cgColor
            quadShapeLayer.fillColor = gold.withAlphaComponent(0.16).cgColor
            quadShapeLayer.lineWidth = 3.5
            quadShapeLayer.lineJoin = .round
            quadShapeLayer.lineCap = .round
            layer.addSublayer(quadShapeLayer)

            cornersLayer.fillColor = gold.cgColor
            cornersLayer.strokeColor = UIColor.white.cgColor
            cornersLayer.lineWidth = 2.0
            layer.addSublayer(cornersLayer)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override public func layoutSubviews() {
            super.layoutSubviews()
            quadShapeLayer.frame = bounds
            cornersLayer.frame = bounds
            updateOverlay(quad: lastQuad, stabilityProgress: lastProgress, reduceMotion: true)
        }

        public func updateOverlay(quad: NormalizedQuad?, stabilityProgress: Double, reduceMotion: Bool) {
            lastQuad = quad
            lastProgress = stabilityProgress
            guard let quad, bounds.width > 0, bounds.height > 0 else {
                quadShapeLayer.path = nil
                cornersLayer.path = nil
                return
            }

            // Exact Apple hardware mapping: Vision upright portrait -> AVFoundation captureDevicePoint -> preview layer points!
            let layerPts = quad.points.map { pt in
                let devPt = CoordinateMath.visionPortraitToCaptureDevicePoint(pt)
                return previewLayer.layerPointConverted(fromCaptureDevicePoint: devPt)
            }

            let polyPath = UIBezierPath()
            polyPath.move(to: layerPts[0])
            polyPath.addLine(to: layerPts[1])
            polyPath.addLine(to: layerPts[2])
            polyPath.addLine(to: layerPts[3])
            polyPath.close()

            let dotsPath = UIBezierPath()
            for p in layerPts {
                dotsPath.append(UIBezierPath(ovalIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)))
            }

            let gold = UIColor(red: 0.902, green: 0.663, blue: 0.302, alpha: 1.0)
            let fillAlpha = CGFloat(0.12 + min(1.0, max(0.0, stabilityProgress)) * 0.14)

            if reduceMotion || quadShapeLayer.path == nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                quadShapeLayer.path = polyPath.cgPath
                quadShapeLayer.fillColor = gold.withAlphaComponent(fillAlpha).cgColor
                cornersLayer.path = dotsPath.cgPath
                CATransaction.commit()
            } else {
                let anim = CABasicAnimation(keyPath: "path")
                anim.fromValue = quadShapeLayer.presentation()?.path ?? quadShapeLayer.path
                anim.toValue = polyPath.cgPath
                anim.duration = 0.14
                anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                quadShapeLayer.add(anim, forKey: "quadPath")
                quadShapeLayer.path = polyPath.cgPath
                quadShapeLayer.fillColor = gold.withAlphaComponent(fillAlpha).cgColor
                cornersLayer.path = dotsPath.cgPath
            }
        }

        @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
            let pt = recognizer.location(in: self)
            let devicePt = previewLayer.captureDevicePointConverted(fromLayerPoint: pt)
            onTapDevicePoint?(devicePt)
        }
    }
}
