# Paperkeep

**100% Free, Zero-Paywall, On-Device iOS Document Scanner.**

Paperkeep scans letters, multi-page contracts, receipts, front-and-back ID/Medicare cards, business cards, handwritten notes, whiteboards, and book spreads into crisp, searchable PDFs — **forever free, with zero subscriptions, zero ads, zero watermarks, zero accounts, and zero network connections.**

Built to **"just work"** like Apple's own apps — designed from first principles for older adults and non-technical users as well as everyday power users.

---

## Core Design Principles

- **Calm 3-Screen Flow:**
  1. **Home:** One giant high-contrast **Scan** button, **Import Photo or PDF**, and a spacious single-column **Recent Scans** list (`84pt+` rows). Swipe-to-delete is **off by default**; deleted scans rest safely in a **30-day Trash Archive**.
  2. **Live Capture:** Custom `AVFoundation` + Apple Vision (`VNDetectDocumentSegmentationRequest`) with a tremor-tolerant auto-capture state machine, breathing warm-gold lock-on overlay, an always-available `80pt` centered manual shutter, dynamic *"Turn the card over"* detection for 2-sided cards, torch toggle, optional spoken framing hints (respecting VoiceOver and never reading document contents aloud), and an opt-in Apple VisionKit Classic switcher.
  3. **Review & Send:** Instant preview, accessible **Previous / Next** page controls, smart receipt/card/contact chips, **3-tap Send or Print** (native Share Sheet, AirPrint, Save to Photos), plus **Add Page**, **Edit** (conservative ink-preserving Look presets, Rotate 90°, interactive 4-corner Crop with `52pt` handles, Retake, Book Spread Split), **Sign** (resolution-independent vector signatures), **Pages** (drag + Move Earlier/Later/Remove buttons), **Copy All Words**, and **Undo**.

- **Hard Privacy & Engineering Invariants:**
  - **Zero Network & Zero Telemetry:** Verified statically and via `otool -L` on the Release ARM64 binary — zero `URLSession`, zero `CFNetwork`/`Network.framework`, zero `WebKit`, zero `StoreKit`, zero third-party SDKs, and `PrivacyInfo.xcprivacy` declaring `NSPrivacyTracking = false` and zero collected data.
  - **Zero Cropped-Text Leaks:** Revision-addressed storage (`original_r<rev>`, `processed_r<rev>.jpg`, `ocr_r<rev>.json`) with physical CoreImage perspective cropping and strict revision matching guarantees cropped-out text can never leak into exported PDF text layers.
  - **Bounded Memory on Giant Documents:** Streaming file-backed `CGPDFContext` with zero-decode `/DCTDecode` JPEG passthrough exports **100-page searchable PDFs in `1.14s` with `+0.6 MiB` peak `phys_footprint` delta**.
  - **Hardware-Encrypted Local Vault & Crash Recovery:** Atomic writes with iOS `.completeFileProtectionUntilFirstUserAuthentication`, export leases pinning files against concurrent retake/delete, durable deletion tombstones, and startup crash recovery.
  - **Full Accessibility Parity:** Adaptive layouts tested through **AX5 Accessibility Extra Extra Extra Large** Dynamic Type, Light & Dark modes, WCAG AAA contrast, `accessibilityReduceMotion` fallbacks, and VoiceOver announcements.

---

## Architecture

- **`PaperkeepCore/`** — Pure Swift 6 (`strict concurrency: complete`) cross-platform package (`.iOS(.v17)`, `.macOS(.v14)`):
  - `Domain/DocumentModels.swift`
  - `Geometry/CoordinateMath.swift`
  - `CapturePolicy/CaptureStabilityPolicy.swift`
  - `DocumentEditing/DocumentMutationEngine.swift`
  - `Imaging/ImageProcessingEngine.swift`
  - `Vision/LocalOCREngine.swift`
  - `Persistence/DocumentRepository.swift`
  - `Export/SearchablePDFEngine.swift`
- **`PaperkeepApp/`** — Native iOS 17+ SwiftUI application generated via `XcodeGen` (`project.yml`):
  - `App/` (`PaperkeepApp.swift`, `PaperkeepStore.swift`)
  - `Platform/` (`CameraCaptureController.swift`, `VisionKitScannerBridge.swift`, `DocumentImporter.swift`, `VoiceGuidanceEngine.swift`, `SystemActionHelpers.swift`)
  - `UI/` (`PaperkeepTheme.swift`, `HomeLibraryView.swift`, `CameraScanView.swift`, `DocumentReviewView.swift`, `SettingsTrashView.swift`, `CropEditorSheet.swift`, `SignaturePadSheet.swift`, `PageOrganizerSheet.swift`)
- **`PaperkeepTests/`** — iOS Simulator integration & Red-Team regression suite.

---

## Building & Testing (macOS with Xcode 16+ / XcodeGen)

```bash
# 1. Run all 14 PaperkeepCore unit & Red-Team tests (Debug + Release)
cd PaperkeepCore
swift test
swift test -c release

# 2. Generate Xcode project & build Release ARM64 iOS binary
cd ..
xcodegen generate
xcodebuild build \
  -project Paperkeep.xcodeproj \
  -scheme Paperkeep \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO

# 3. Run iOS Simulator tests
xcodebuild test \
  -project Paperkeep.xcodeproj \
  -scheme Paperkeep \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=NO
```

## License

100% Free & Open Source.
