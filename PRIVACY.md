# Paperkeep Privacy Policy

**Effective Date:** January 1, 2027

Paperkeep is built on a simple promise: **your documents belong only to you.**

## 1. Zero Data Collection
Paperkeep does **not** collect, transmit, sell, or share any personal information, scanned documents, photos, recognized text, signatures, analytics, crash logs, advertising identifiers, or usage telemetry.

- **No accounts or sign-ins**
- **No servers or cloud uploads controlled by us**
- **No analytics, tracking SDKs, or ads**
- **Zero networking code inside the app binary**

## 2. 100% On-Device Processing
All camera edge detection, perspective correction, readability enhancement, text recognition (Apple Vision OCR), signature rendering, and PDF generation run strictly on your iPhone or iPad.

## 3. Permissions Used Only When You Choose
- **Camera (`NSCameraUsageDescription`):** Used strictly while scanning documents, receipts, cards, or books.
- **Photos Add-Only (`NSPhotoLibraryAddUsageDescription`):** Used only if you explicitly tap *Save Image to Photos*. Importing from Photos uses Apple's privacy-preserving system `PhotosPicker`.
- **Contacts (`NSContactsUsageDescription`):** Used only if you explicitly tap *Add to Contacts* on a scanned business card. Paperkeep never reads or uploads your address book.

## 4. Local Storage, Portable Backups & Sharing
Your scans are stored locally in Paperkeep's private app container protected by iOS file encryption and participate in iCloud/device backups only if you have enabled device backups in iOS Settings. Documents leave your device **only** when you explicitly choose to share, print, or export a `.paperkeep` backup archive using Apple's native Share Sheet, Files picker, or AirDrop.

- **Zero Paperkeep Servers:** Paperkeep operates no document-hosting servers and never initiates uploads to our infrastructure. If you choose to save a `.paperkeep` backup to a third-party cloud storage provider (such as iCloud Drive, Google Drive, Dropbox, or OneDrive) via Apple's Files integration, that provider transmits and stores the file under its own terms.
- **What Backups Contain:** Portable `.paperkeep` backups preserve your original photographs, imported PDFs, non-destructive edits, signatures, recognized text, folders, and tags so you can continue editing after moving to a new iPhone. Password protection (AES-256-GCM) is enabled by default; **Paperkeep cannot recover a forgotten backup password**. Anyone with access to an explicitly unprotected backup file can view its contents.

## 5. Contact
Questions or privacy inquiries: https://sourthumbs.com (GitHub: https://github.com/sourthumbs/paperkeep).
