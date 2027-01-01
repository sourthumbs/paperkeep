import SwiftUI
import UIKit
import VisionKit

/// Secondary Apple VisionKit scanner bridge (`VNDocumentCameraViewController`).
/// Strictly explicit & opt-in (never auto-launched mid-session). Streams each scanned page
/// directly to compressed JPEG bytes inside `autoreleasepool` to avoid holding giant bitmaps in RAM.
public struct VisionKitScannerBridge: UIViewControllerRepresentable {
    public var onScanCompleted: ([Data]) -> Void
    public var onCancel: () -> Void
    public var onError: (String) -> Void

    public static var isSupported: Bool {
        VNDocumentCameraViewController.isSupported
    }

    public init(
        onScanCompleted: @escaping ([Data]) -> Void,
        onCancel: @escaping () -> Void,
        onError: @escaping (String) -> Void
    ) {
        self.onScanCompleted = onScanCompleted
        self.onCancel = onCancel
        self.onError = onError
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onScanCompleted: onScanCompleted, onCancel: onCancel, onError: onError)
    }

    public func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    public func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    public final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        private let onScanCompleted: ([Data]) -> Void
        private let onCancel: () -> Void
        private let onError: (String) -> Void

        init(
            onScanCompleted: @escaping ([Data]) -> Void,
            onCancel: @escaping () -> Void,
            onError: @escaping (String) -> Void
        ) {
            self.onScanCompleted = onScanCompleted
            self.onCancel = onCancel
            self.onError = onError
        }

        public func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            onCancel()
        }

        public func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            onError(error.localizedDescription)
        }

        public func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            var encodedPages: [Data] = []
            encodedPages.reserveCapacity(scan.pageCount)
            for idx in 0..<scan.pageCount {
                autoreleasepool {
                    let img = scan.imageOfPage(at: idx)
                    if let data = img.jpegData(compressionQuality: 0.88) {
                        encodedPages.append(data)
                    }
                }
            }
            onScanCompleted(encodedPages)
        }
    }
}
