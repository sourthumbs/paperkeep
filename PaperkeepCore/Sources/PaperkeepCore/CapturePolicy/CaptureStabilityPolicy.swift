import Foundation

/// Compact 32x32 mean-normalized luma + coarse gradient fingerprint sampled inside a detected document quad.
/// Used to compare live frames against the FROZEN last committed capture so stationary pages NEVER
/// trigger rapid-fire duplicate auto-captures while truly replaced pages re-arm cleanly.
public struct LumaFingerprint: Equatable, Sendable {
    public let gridSize: Int
    /// Mean-subtracted normalized luminance samples (`gridSize * gridSize`, values roughly -1...1).
    public let samples: [Float]
    /// Standard deviation of raw luminance (0...1); low variance means nearly blank page (prevents sensor-noise false triggers!).
    public let varianceStd: Float

    public init(gridSize: Int = 32, rawLuma01: [Float]) {
        self.gridSize = gridSize
        let count = max(1, rawLuma01.count)
        let mean = rawLuma01.reduce(0, +) / Float(count)
        var varSum: Float = 0
        var centered = [Float]()
        centered.reserveCapacity(rawLuma01.count)
        for v in rawLuma01 {
            let d = v - mean
            centered.append(d)
            varSum += d * d
        }
        let std = sqrt(varSum / Float(count))
        self.varianceStd = std
        // Minimum variance floor (0.08) so mostly-white forms never amplify tiny camera noise into a fake scene change!
        let denom = max(std, 0.08)
        self.samples = centered.map { max(-2.5, min(2.5, $0 / denom)) }
    }

    /// Bounded visual distance in `0...1` combining normalized luma MAD and coarse spatial gradient difference.
    public func distance(to other: LumaFingerprint) -> Double {
        guard gridSize == other.gridSize, samples.count == other.samples.count, !samples.isEmpty else {
            return 1.0
        }
        // 1. Direct normalized luma MAD (tolerates global brightness / torch shifts!)
        var lumaDiff: Float = 0
        for i in 0..<samples.count {
            lumaDiff += abs(samples[i] - other.samples[i])
        }
        let mad = Double(lumaDiff / Float(samples.count))

        // 2. Coarse horizontal + vertical gradient MAD (robust against gradual shadows across the page!)
        var gradDiff: Float = 0
        var gradCount = 0
        let n = gridSize
        if n >= 4 {
            for y in 0..<(n - 1) {
                let row = y * n
                for x in 0..<(n - 1) {
                    let gx1 = samples[row + x + 1] - samples[row + x]
                    let gy1 = samples[row + n + x] - samples[row + x]
                    let gx2 = other.samples[row + x + 1] - other.samples[row + x]
                    let gy2 = other.samples[row + n + x] - other.samples[row + x]
                    gradDiff += abs(gx1 - gx2) + abs(gy1 - gy2)
                    gradCount += 2
                }
            }
        }
        let gMad = gradCount > 0 ? Double(gradDiff / Float(gradCount)) : mad

        // Calibrated to 0...1: same stationary page ~0.04-0.12; hand/different page ~0.35-0.85
        let combined = (0.55 * mad + 0.45 * gMad) / 1.15
        return min(1.0, max(0.0, combined))
    }
}

/// Calm, debounced, tremor-tolerant auto-capture state machine designed for older adults.
/// Pure Swift value-type state machine so every edge case (tremor, rapid-fire duplicate prevention,
/// card front/back flip, corner clipping, endless "Hold steady" escape) is deterministically unit-tested.
public enum CapturePhase: Equatable, Sendable {
    case searching
    case documentFound
    case checkingFraming
    case stable(progress: Double)
    case capturing
    case waitingForNextPage
}

public enum CaptureGuidance: String, Equatable, Sendable {
    case pointAtDocument = "Point camera at your paper"
    case moveCloser = "Move a little closer"
    case moveBack = "Move back slightly"
    case showAllCorners = "Show all four corners"
    case holdSteady = "Hold still…"
    case tapButtonToCapture = "Tap the big button to take the photo"
    case turnCardOver = "Turn the card over to scan the back"
    case readyForNextPage = "Saved — show the next page, or tap Done"
}

public struct FrameObservation: Sendable {
    public var timestamp: TimeInterval
    public var quad: NormalizedQuad?
    public var confidence: Double
    public var sharpnessScore: Double // 0...1 (higher is sharper)
    /// Visual distance (`0...1`) compared against the FROZEN last committed capture.
    /// STRICTLY OPTIONAL: `nil` (unknown evidence) MUST NEVER authorize automatic recapture!
    public var sceneDeltaFromLastCapture: Double?

    public init(
        timestamp: TimeInterval,
        quad: NormalizedQuad?,
        confidence: Double,
        sharpnessScore: Double = 0.85,
        sceneDeltaFromLastCapture: Double? = nil
    ) {
        self.timestamp = timestamp
        self.quad = quad
        self.confidence = confidence
        self.sharpnessScore = sharpnessScore
        self.sceneDeltaFromLastCapture = sceneDeltaFromLastCapture
    }
}

public struct CaptureDecision: Equatable, Sendable {
    public var phase: CapturePhase
    public var guidance: CaptureGuidance
    public var shouldAutoCapture: Bool
    public var smoothedQuad: NormalizedQuad?
    public var looksLikeCard: Bool

    public init(
        phase: CapturePhase,
        guidance: CaptureGuidance,
        shouldAutoCapture: Bool,
        smoothedQuad: NormalizedQuad?,
        looksLikeCard: Bool
    ) {
        self.phase = phase
        self.guidance = guidance
        self.shouldAutoCapture = shouldAutoCapture
        self.smoothedQuad = smoothedQuad
        self.looksLikeCard = looksLikeCard
    }
}

public struct CaptureStabilityPolicy: Sendable {
    public var minConfidence: Double = 0.68
    public var minAreaFraction: Double = 0.14
    public var maxAreaFraction: Double = 0.96
    /// Generous tremor tolerance (~2.2% of diagonal per frame) so elderly users with mild hand shake still auto-capture!
    public var maxTremorCornerDrift: Double = 0.022
    public var requiredStableDuration: TimeInterval = 0.80
    /// Never trap someone in endless "Hold steady" — after 5.5s of struggle, calmly invite manual tap!
    public var manualHintAfterSeconds: TimeInterval = 5.5

    // MARK: - Bulletproof Duplicate-Capture Suppression (M5 P0!)
    /// Minimum calm refractory cooldown after any capture before auto-capture can re-arm.
    public var postCaptureCooldownSeconds: TimeInterval = 1.8
    /// Continuous time with NO document visible required to treat the scene as cleared.
    public var requiredAbsenceDurationSeconds: TimeInterval = 0.55
    /// Sustained time with visual change (`>= minSceneDeltaForNextAutoCapture`) required before re-arming.
    public var requiredVisualChangeDurationSeconds: TimeInterval = 0.30
    /// Visual distance threshold against the frozen committed fingerprint for a genuinely NEW page.
    public var minSceneDeltaForNextAutoCapture: Double = 0.25
    /// If the document briefly vanishes and the SAME page reappears (`delta < samePageSuppressionDelta`), stay locked!
    public var samePageSuppressionDelta: Double = 0.16

    public private(set) var phase: CapturePhase = .searching
    public private(set) var lastGuidance: CaptureGuidance = .pointAtDocument
    private var lastGuidanceChangedAt: TimeInterval = -10.0
    private var smoothedQuad: NormalizedQuad?
    private var stableSince: TimeInterval?
    private var strugglingSince: TimeInterval?

    private var lastCapturedQuad: NormalizedQuad?
    private var lastCapturedAt: TimeInterval?
    private var absentSince: TimeInterval?
    private var visualChangeSince: TimeInterval?
    private var confirmedSceneCleared: Bool = false
    private var awaitingCardBackFlip: Bool = false

    public init() {}

    public mutating func markCaptureCommitted(quad: NormalizedQuad?, at timestamp: TimeInterval = 0, isCardFront: Bool) {
        lastCapturedQuad = quad
        lastCapturedAt = timestamp
        absentSince = nil
        visualChangeSince = nil
        confirmedSceneCleared = false
        stableSince = nil
        strugglingSince = nil
        awaitingCardBackFlip = isCardFront
        phase = .waitingForNextPage
        lastGuidance = isCardFront ? .turnCardOver : .readyForNextPage
        lastGuidanceChangedAt = timestamp
    }

    public mutating func cancelInFlightCapture() {
        stableSince = nil
        if phase == .capturing {
            phase = .searching
        }
    }

    public mutating func allowNextCaptureNow() {
        confirmedSceneCleared = true
        awaitingCardBackFlip = false
        lastCapturedAt = nil
        phase = .searching
    }

    public mutating func reset() {
        phase = .searching
        lastGuidance = .pointAtDocument
        lastGuidanceChangedAt = -10.0
        smoothedQuad = nil
        stableSince = nil
        strugglingSince = nil
        lastCapturedQuad = nil
        lastCapturedAt = nil
        absentSince = nil
        visualChangeSince = nil
        confirmedSceneCleared = false
        awaitingCardBackFlip = false
    }

    /// Smoothly update guidance at most once every 0.65s so elderly users aren't startled by flickering banners.
    private mutating func debouncedGuidance(_ desired: CaptureGuidance, at now: TimeInterval) -> CaptureGuidance {
        if desired == lastGuidance { return lastGuidance }
        if (now - lastGuidanceChangedAt) >= 0.65 {
            lastGuidance = desired
            lastGuidanceChangedAt = now
        }
        return lastGuidance
    }

    /// Heuristic card detector (standard ISO/IEC 7810 ID-1 is 1.586:1; Medicare/insurance cards span ~1.35...1.85).
    public static func quadLooksLikeCard(_ q: NormalizedQuad) -> Bool {
        let ar = CoordinateMath.quadAspectRatio(q)
        let normAR = ar >= 1.0 ? ar : (1.0 / max(ar, 1e-6))
        let area = CoordinateMath.quadArea(q)
        return normAR >= 1.38 && normAR <= 1.92 && area >= 0.14 && area <= 0.62
    }

    public mutating func process(_ obs: FrameObservation) -> CaptureDecision {
        // Handle absence of document cleanly (distinguishing brief detector flicker from genuine page removal!)
        guard let rawQuad = obs.quad, obs.confidence >= minConfidence else {
            stableSince = nil
            smoothedQuad = nil
            visualChangeSince = nil
            if phase == .waitingForNextPage {
                if absentSince == nil {
                    absentSince = obs.timestamp
                }
                if let aSince = absentSince, (obs.timestamp - aSince) >= requiredAbsenceDurationSeconds {
                    confirmedSceneCleared = true
                }
            } else {
                phase = .searching
            }
            let g = awaitingCardBackFlip ? CaptureGuidance.turnCardOver : debouncedGuidance(.pointAtDocument, at: obs.timestamp)
            return CaptureDecision(phase: phase, guidance: g, shouldAutoCapture: false, smoothedQuad: nil, looksLikeCard: false)
        }

        // Document is visible again — reset absence timer
        absentSince = nil

        // Duplicate-capture lock after a page was just committed!
        if phase == .waitingForNextPage {
            let lockedGuidance: CaptureGuidance = awaitingCardBackFlip ? .turnCardOver : .readyForNextPage

            // 1. Always honor minimum calm refractory cooldown
            if let capTime = lastCapturedAt, (obs.timestamp - capTime) < postCaptureCooldownSeconds {
                return CaptureDecision(
                    phase: .waitingForNextPage,
                    guidance: lockedGuidance,
                    shouldAutoCapture: false,
                    smoothedQuad: rawQuad,
                    looksLikeCard: Self.quadLooksLikeCard(rawQuad)
                )
            }

            // 2. Check visual difference against FROZEN committed capture fingerprint!
            //    CRITICAL: `nil` (unknown delta) NEVER unlocks automatic recapture!
            let delta = obs.sceneDeltaFromLastCapture
            let clearlySamePage = (delta != nil && delta! < samePageSuppressionDelta)

            if let d = delta, d >= minSceneDeltaForNextAutoCapture {
                if visualChangeSince == nil {
                    visualChangeSince = obs.timestamp
                }
            } else {
                visualChangeSince = nil
            }

            let sustainedVisualChange = visualChangeSince.map { (obs.timestamp - $0) >= requiredVisualChangeDurationSeconds } ?? false
            // Re-arm ONLY if (a) sustained visual change on a genuinely different page, OR
            // (b) scene was cleared for >= 0.55s AND the reappearing page is NOT clearly the same unchanged page!
            let shouldRearm = sustainedVisualChange || (confirmedSceneCleared && !clearlySamePage)

            if shouldRearm {
                confirmedSceneCleared = false
                visualChangeSince = nil
                awaitingCardBackFlip = false
                smoothedQuad = rawQuad
                stableSince = nil
                phase = .documentFound
            } else {
                return CaptureDecision(
                    phase: .waitingForNextPage,
                    guidance: lockedGuidance,
                    shouldAutoCapture: false,
                    smoothedQuad: rawQuad,
                    looksLikeCard: Self.quadLooksLikeCard(rawQuad)
                )
            }
        }

        // Exponential moving average on quad corners for silky visual lock-on and tremor forgiveness.
        let prevSmoothed = smoothedQuad
        let nextSmoothed: NormalizedQuad
        if let prev = prevSmoothed {
            let a = 0.42
            func lerp(_ p: NormalizedPoint, _ q: NormalizedPoint) -> NormalizedPoint {
                NormalizedPoint(x: p.x + (q.x - p.x) * a, y: p.y + (q.y - p.y) * a)
            }
            nextSmoothed = NormalizedQuad(
                topLeft: lerp(prev.topLeft, rawQuad.topLeft),
                topRight: lerp(prev.topRight, rawQuad.topRight),
                bottomRight: lerp(prev.bottomRight, rawQuad.bottomRight),
                bottomLeft: lerp(prev.bottomLeft, rawQuad.bottomLeft)
            )
        } else {
            nextSmoothed = rawQuad
        }
        smoothedQuad = nextSmoothed

        let isCard = Self.quadLooksLikeCard(nextSmoothed)
        let area = CoordinateMath.quadArea(nextSmoothed)
        if area < minAreaFraction {
            stableSince = nil
            phase = .checkingFraming
            let g = debouncedGuidance(.moveCloser, at: obs.timestamp)
            return CaptureDecision(phase: phase, guidance: g, shouldAutoCapture: false, smoothedQuad: nextSmoothed, looksLikeCard: isCard)
        }
        if area > maxAreaFraction {
            stableSince = nil
            phase = .checkingFraming
            let g = debouncedGuidance(.moveBack, at: obs.timestamp)
            return CaptureDecision(phase: phase, guidance: g, shouldAutoCapture: false, smoothedQuad: nextSmoothed, looksLikeCard: isCard)
        }
        if !CoordinateMath.allCornersVisible(nextSmoothed) {
            stableSince = nil
            phase = .checkingFraming
            let g = debouncedGuidance(.showAllCorners, at: obs.timestamp)
            return CaptureDecision(phase: phase, guidance: g, shouldAutoCapture: false, smoothedQuad: nextSmoothed, looksLikeCard: isCard)
        }

        // Check tremor-tolerant stability & sharpness
        let drift = prevSmoothed.map { CoordinateMath.medianCornerMovement(from: $0, to: nextSmoothed) } ?? 0.0
        if drift <= maxTremorCornerDrift && obs.sharpnessScore >= 0.45 {
            if stableSince == nil {
                stableSince = obs.timestamp
            }
            let elapsed = obs.timestamp - (stableSince ?? obs.timestamp)
            let prog = min(1.0, max(0.0, elapsed / requiredStableDuration))
            if elapsed >= requiredStableDuration {
                phase = .capturing
                return CaptureDecision(phase: .capturing, guidance: .holdSteady, shouldAutoCapture: true, smoothedQuad: nextSmoothed, looksLikeCard: isCard)
            } else {
                phase = .stable(progress: prog)
                let g = debouncedGuidance(.holdSteady, at: obs.timestamp)
                return CaptureDecision(phase: phase, guidance: g, shouldAutoCapture: false, smoothedQuad: nextSmoothed, looksLikeCard: isCard)
            }
        } else {
            stableSince = nil
            if strugglingSince == nil {
                strugglingSince = obs.timestamp
            }
            phase = .checkingFraming
            let struggleElapsed = obs.timestamp - (strugglingSince ?? obs.timestamp)
            let desired: CaptureGuidance = struggleElapsed >= manualHintAfterSeconds ? .tapButtonToCapture : .holdSteady
            let g = debouncedGuidance(desired, at: obs.timestamp)
            return CaptureDecision(phase: phase, guidance: g, shouldAutoCapture: false, smoothedQuad: nextSmoothed, looksLikeCard: isCard)
        }
    }
}
