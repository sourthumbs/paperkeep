import Foundation

/// Pure value-type document mutations with automatic revision invalidation and full undo snapshots.
public enum DocumentMutationEngine {

    /// Reorder a page safely by index (works for both drag-and-drop AND accessible Move Earlier/Later/To-Page buttons).
    public static func movePage(in doc: inout ScanDocument, pageID: UUID, toIndex targetIndex: Int, now: Date = Date()) -> Bool {
        guard let from = doc.pages.firstIndex(where: { $0.id == pageID }) else { return false }
        let clamped = min(max(0, targetIndex), max(0, doc.pages.count - 1))
        guard from != clamped else { return false }
        let page = doc.pages.remove(at: from)
        doc.pages.insert(page, at: clamped)
        doc.updatedAt = now
        return true
    }

    /// Rotate a page clockwise by 90 degrees and invalidate stale OCR / derived artifacts!
    public static func rotatePageClockwise(in doc: inout ScanDocument, pageID: UUID, now: Date = Date()) -> Bool {
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else { return false }
        doc.pages[idx].edits.rotationDegrees = (doc.pages[idx].edits.rotationDegrees + 90) % 360
        doc.pages[idx].edits.processingRevision += 1
        doc.pages[idx].processedFilename = nil
        doc.pages[idx].ocrRevision = nil
        doc.updatedAt = now
        return true
    }

    /// Update crop quad and STRICTLY invalidate OCR so cropped-out text can NEVER leak into exported PDFs!
    public static func updateCrop(in doc: inout ScanDocument, pageID: UUID, cropQuad: NormalizedQuad, now: Date = Date()) -> Bool {
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else { return false }
        guard CoordinateMath.quadArea(cropQuad) > 0.01 else { return false }
        doc.pages[idx].edits.cropQuad = cropQuad
        doc.pages[idx].edits.processingRevision += 1
        doc.pages[idx].processedFilename = nil
        doc.pages[idx].ocrRevision = nil
        doc.updatedAt = now
        return true
    }

    public static func updateEnhancement(in doc: inout ScanDocument, pageID: UUID, preset: EnhancementPreset, now: Date = Date()) -> Bool {
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else { return false }
        doc.pages[idx].edits.enhancement = preset
        doc.pages[idx].edits.processingRevision += 1
        doc.pages[idx].processedFilename = nil
        doc.updatedAt = now
        return true
    }

    public static func updateAdjustments(in doc: inout ScanDocument, pageID: UUID, adjustments: PageAdjustments, now: Date = Date()) -> Bool {
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else { return false }
        guard doc.pages[idx].edits.adjustments != adjustments else { return false }
        doc.pages[idx].edits.adjustments = adjustments
        doc.pages[idx].edits.processingRevision += 1
        doc.pages[idx].processedFilename = nil
        doc.pages[idx].ocrRevision = nil
        doc.updatedAt = now
        return true
    }

    public static func addSignature(
        in doc: inout ScanDocument,
        pageID: UUID,
        signature: SignaturePlacement,
        expectedProcessingRevision: Int? = nil,
        now: Date = Date()
    ) -> Bool {
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else { return false }
        if let expectedProcessingRevision, doc.pages[idx].edits.processingRevision != expectedProcessingRevision {
            return false
        }
        var clamped = signature
        clamped.placementRect = CoordinateMath.clampedSignatureRect(signature.placementRect)
        doc.pages[idx].edits.signatures.append(clamped)
        doc.updatedAt = now
        return true
    }

    public static func updateSignature(
        in doc: inout ScanDocument,
        pageID: UUID,
        signatureID: UUID,
        placementRect: NormalizedRect,
        inkHex: String? = nil,
        expectedProcessingRevision: Int? = nil,
        now: Date = Date()
    ) -> Bool {
        guard let pageIdx = doc.pages.firstIndex(where: { $0.id == pageID }),
              let sigIdx = doc.pages[pageIdx].edits.signatures.firstIndex(where: { $0.id == signatureID }) else {
            return false
        }
        if let expectedProcessingRevision, doc.pages[pageIdx].edits.processingRevision != expectedProcessingRevision {
            return false
        }
        doc.pages[pageIdx].edits.signatures[sigIdx].placementRect = CoordinateMath.clampedSignatureRect(placementRect)
        if let inkHex {
            doc.pages[pageIdx].edits.signatures[sigIdx].inkHex = inkHex
        }
        doc.updatedAt = now
        return true
    }

    public static func removeSignature(
        in doc: inout ScanDocument,
        pageID: UUID,
        signatureID: UUID,
        expectedProcessingRevision: Int? = nil,
        now: Date = Date()
    ) -> Bool {
        guard let pageIdx = doc.pages.firstIndex(where: { $0.id == pageID }),
              let sigIdx = doc.pages[pageIdx].edits.signatures.firstIndex(where: { $0.id == signatureID }) else {
            return false
        }
        if let expectedProcessingRevision, doc.pages[pageIdx].edits.processingRevision != expectedProcessingRevision {
            return false
        }
        doc.pages[pageIdx].edits.signatures.remove(at: sigIdx)
        doc.updatedAt = now
        return true
    }

    public static func removePage(in doc: inout ScanDocument, pageID: UUID, now: Date = Date()) -> ScannedPage? {
        guard let idx = doc.pages.firstIndex(where: { $0.id == pageID }) else { return nil }
        let removed = doc.pages.remove(at: idx)
        doc.deletedPageIDs.insert(pageID)
        doc.updatedAt = now
        return removed
    }

    public static func restoreRemovedPage(_ page: ScannedPage, into doc: inout ScanDocument, at index: Int? = nil, now: Date = Date()) {
        doc.deletedPageIDs.remove(page.id)
        let target = min(max(0, index ?? doc.pages.count), doc.pages.count)
        doc.pages.insert(page, at: target)
        doc.updatedAt = now
    }

    /// Smart auto-naming & content extraction from recognized OCR text (receipts, business cards, letters).
    public static func extractReceiptInfo(from text: String) -> ExtractedReceiptInfo? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        let upper = text.uppercased()
        let receiptSignals = ["TOTAL", "SUBTOTAL", "TAX", "RECEIPT", "CHANGE DUE", "VISA", "MASTERCARD", "CASH"]
        let matchCount = receiptSignals.filter { upper.contains($0) }.count
        guard matchCount >= 2 else { return nil }

        // Extract largest currency amount near TOTAL or anywhere in receipt
        var bestTotal: String?
        let totalPattern = try? NSRegularExpression(pattern: #"(?:TOTAL|AMOUNT|BALANCE)[^0-9$]*(\$?\s?[0-9]+\.[0-9]{2})"#, options: [.caseInsensitive])
        let fullRange = NSRange(text.startIndex..., in: text)
        if let m = totalPattern?.matches(in: text, range: fullRange).last,
           let r = Range(m.range(at: 1), in: text) {
            let raw = String(text[r]).replacingOccurrences(of: " ", with: "")
            bestTotal = raw.hasPrefix("$") ? raw : "$\(raw)"
        }
        let merchant = lines.first(where: { $0.count >= 3 && $0.count <= 42 && !$0.allSatisfy(\.isNumber) })
        let datePat = try? NSRegularExpression(pattern: #"\b(\d{1,2}[/-]\d{1,2}[/-]\d{2,4}|\d{4}-\d{2}-\d{2})\b"#)
        var dateStr: String?
        if let m = datePat?.firstMatch(in: text, range: fullRange), let r = Range(m.range(at: 1), in: text) {
            dateStr = String(text[r])
        }
        return ExtractedReceiptInfo(merchant: merchant, totalAmount: bestTotal, dateText: dateStr)
    }

    public static func extractContactInfo(from text: String) -> ExtractedContactInfo? {
        let fullRange = NSRange(text.startIndex..., in: text)
        let emailPat = try? NSRegularExpression(pattern: #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, options: [.caseInsensitive])
        let phonePat = try? NSRegularExpression(pattern: #"(?:\+?1[-.\s]?)?\(?\d{3}\)?[-.\s]?\d{3}[-.\s]?\d{4}"#)

        var email: String?
        if let m = emailPat?.firstMatch(in: text, range: fullRange), let r = Range(m.range, in: text) {
            email = String(text[r])
        }
        var phone: String?
        if let m = phonePat?.firstMatch(in: text, range: fullRange), let r = Range(m.range, in: text) {
            phone = String(text[r])
        }
        guard email != nil || phone != nil else { return nil }

        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // Keep short text only (business card, not a 4-page contract containing a phone number!).
        guard lines.count <= 14 else { return nil }
        let name = lines.first(where: { !$0.contains("@") && $0.rangeOfCharacter(from: .decimalDigits) == nil && $0.count >= 3 && $0.count <= 40 })
        return ExtractedContactInfo(fullName: name, email: email, phone: phone)
    }
}
