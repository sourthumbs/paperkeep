import Foundation

/// Calm, debounced, tremor-tolerant auto-capture state machine designed for older adults.
/// Pure Swift value-type state machine so every edge case (tremor, duplicate card front,
/// corner clipping, endless "Hold steady" escape) is deterministically unit-tested.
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
    case readyForNextPage = "Ready for the next page, or tap Done"
}

public struct FrameObservation: Sendable {
    public var timestamp: TimeInterval
    public var quad: NormalizedQuad?
    public var confidence: Double
    public var sharpnessScore: Double // 0...1 (higher is sharper)
    public var sceneDeltaFromLastCapture: Double // 0...1 (difference from last captured frame)

    public init(
        timestamp: TimeInterval,
        quad: NormalizedQuad?,
        confidence: Double,
        sharpnessScore: Double = 0.85,
        sceneDeltaFromLastCapture: Double = 1.0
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
    public var minConfidence: Double = 0.65
    public var minAreaFraction: Double = 0.14
    public var maxAreaFraction: Double = 0.94
    /// Generous tremor tolerance (~2.2% of diagonal per frame) so elderly users with mild hand shake still auto-capture!
    public var maxTremorCornerDrift: Double = 0.022
    public var requiredStableDuration: TimeInterval = 0.75
    /// Never trap someone in endless "Hold steady" — after 5.5s of struggle, calmly invite manual tap!
    public var manualHintAfterSeconds: TimeInterval = 5.5
    /// Duplicate capture suppression: require either document removal or >= 0.22 scene delta before auto-firing again.
    public var minSceneDeltaForNextAutoCapture: Double = 0.22

    public private(set) var phase: CapturePhase = .searching
    public private(set) var lastGuidance: CaptureGuidance = .pointAtDocument
    private var lastGuidanceChangedAt: TimeInterval = -10.0
    private var smoothedQuad: NormalizedQuad?
    private var stableSince: TimeInterval?
    private var strugglingSince: TimeInterval?
    private var lastCapturedQuad: NormalizedQuad?
    private var sawGapSinceLastCapture: Bool = true
    private var awaitingCardBackFlip: Bool = false

    public init() {}

    public mutating func markCaptureCommitted(quad: NormalizedQuad?, isCardFront: Bool) {
        lastCapturedQuad = quad
        sawGapSinceLastCapture = false
        stableSince = nil
        strugglingSince = nil
        awaitingCardBackFlip = isCardFront
        phase = .waitingForNextPage
        lastGuidance = isCardFront ? .turnCardOver : .readyForNextPage
    }

    public mutating func allowNextCaptureNow() {
        sawGapSinceLastCapture = true
        awaitingCardBackFlip = false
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
        sawGapSinceLastCapture = true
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
        guard let rawQuad = obs.quad, obs.confidence >= minConfidence else {
            sawGapSinceLastCapture = true
            stableSince = nil
            smoothedQuad = nil
            if phase != .waitingForNextPage {
                phase = .searching
            }
            let g = awaitingCardBackFlip ? CaptureGuidance.turnCardOver : debouncedGuidance(.pointAtDocument, at: obs.timestamp)
            return CaptureDecision(phase: phase, guidance: g, shouldAutoCapture: false, smoothedQuad: nil, looksLikeCard: false)
        }

        // Duplicate-capture suppression after a page was just committed!
        if phase == .waitingForNextPage {
            let movedEnough: Bool
            if let prev = lastCapturedQuad {
                movedEnough = CoordinateMath.medianCornerMovement(from: prev, to: rawQuad) >= 0.12
            } else {
                movedEnough = true
            }
            let sceneChanged = obs.sceneDeltaFromLastCapture >= minSceneDeltaForNextAutoCapture
            if sawGapSinceLastCapture || sceneChanged || movedEnough {
                sawGapSinceLastCapture = true
                awaitingCardBackFlip = false
                phase = .documentFound
            } else {
                let g: CaptureGuidance = awaitingCardBackFlip ? .turnCardOver : .readyForNextPage
                return CaptureDecision(phase: .waitingForNextPage, guidance: g, shouldAutoCapture: false, smoothedQuad: rawQuad, looksLikeCard: Self.quadLooksLikeCard(rawQuad))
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
