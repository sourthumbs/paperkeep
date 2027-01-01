import AVFoundation
import PaperkeepCore
import UIKit

/// Optional calm spoken guidance for users with low vision or tremor.
/// Privacy & Accessibility Invariants:
/// 1. STRICTLY NEVER speaks recognized document contents aloud.
/// 2. When VoiceOver is running, routes prompts through `UIAccessibility.post(.announcement)`
///    so Paperkeep never talks over Apple's screen reader.
/// 3. Throttles repeated announcements (minimum 2.2s gap) to keep scanning serene.
@MainActor
public final class VoiceGuidanceEngine {
    private let synthesizer = AVSpeechSynthesizer()
    private var lastSpokenText: String?
    private var lastSpokenTime: Date = .distantPast
    private let minimumInterval: TimeInterval = 2.2

    public var isEnabled: Bool = false

    public init() {}

    public func announceGuidance(_ guidance: CaptureGuidance, force: Bool = false) {
        let message = guidance.rawValue
        announceFixedPrompt(message, force: force)
    }

    public func announceCaptured(pageNumber: Int, isCardFront: Bool) {
        let message = isCardFront
            ? "Front captured. Turn the card over."
            : "Page \(pageNumber) captured."
        announceFixedPrompt(message, force: true)
    }

    public func announceFixedPrompt(_ prompt: String, force: Bool = false) {
        let now = Date()
        if !force {
            if prompt == lastSpokenText, now.timeIntervalSince(lastSpokenTime) < minimumInterval * 2.0 {
                return
            }
            if now.timeIntervalSince(lastSpokenTime) < minimumInterval {
                return
            }
        }

        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: prompt)
            lastSpokenText = prompt
            lastSpokenTime = now
            return
        }

        guard isEnabled else { return }
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .word)
        }
        let utterance = AVSpeechUtterance(string: prompt)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.92
        utterance.pitchMultiplier = 1.0
        utterance.volume = 0.85
        synthesizer.speak(utterance)
        lastSpokenText = prompt
        lastSpokenTime = now
    }

    public func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }
}
