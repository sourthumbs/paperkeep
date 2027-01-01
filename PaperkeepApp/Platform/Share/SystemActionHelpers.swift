import Contacts
import ContactsUI
import PaperkeepCore
import SwiftUI
import UIKit

/// Native iOS Share Sheet (`UIActivityViewController`) wrapper.
public struct NativeShareSheet: UIViewControllerRepresentable {
    public let items: [Any]
    public var onComplete: (() -> Void)?
    public var onCompletedResult: ((Bool) -> Void)?

    public init(items: [Any], onComplete: (() -> Void)? = nil, onCompletedResult: ((Bool) -> Void)? = nil) {
        self.items = items
        self.onComplete = onComplete
        self.onCompletedResult = onCompletedResult
    }

    public func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.completionWithItemsHandler = { _, completed, _, _ in
            onCompletedResult?(completed)
            onComplete?()
        }
        return vc
    }

    public func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Native iOS File Picker (`UIDocumentPickerViewController`) for importing PDFs & images.
public struct NativeDocumentPicker: UIViewControllerRepresentable {
    public var onPickedURLs: ([URL]) -> Void
    public var onCancel: () -> Void

    public init(onPickedURLs: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void = {}) {
        self.onPickedURLs = onPickedURLs
        self.onCancel = onCancel
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onPickedURLs: onPickedURLs, onCancel: onCancel)
    }

    public func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.pdf, .image])
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    public func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    public final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPickedURLs: ([URL]) -> Void
        private let onCancel: () -> Void

        init(onPickedURLs: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onPickedURLs = onPickedURLs
            self.onCancel = onCancel
        }

        public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPickedURLs(urls)
        }

        public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

/// Native iOS Add-to-Contacts sheet for scanned business cards (zero background contact harvesting!).
public struct AddBusinessCardContactSheet: UIViewControllerRepresentable {
    public let contactInfo: ExtractedContactInfo
    public var onDismiss: () -> Void

    public init(contactInfo: ExtractedContactInfo, onDismiss: @escaping () -> Void) {
        self.contactInfo = contactInfo
        self.onDismiss = onDismiss
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onDismiss: onDismiss)
    }

    public func makeUIViewController(context: Context) -> UINavigationController {
        let contact = CNMutableContact()
        let rawName = contactInfo.fullName ?? ""
        let parts = rawName.split(separator: " ", maxSplits: 1)
        contact.givenName = parts.first.map(String.init) ?? rawName
        if parts.count > 1 {
            contact.familyName = String(parts[1])
        }
        if let org = contactInfo.organization {
            contact.organizationName = org
        }
        if let phone = contactInfo.phone {
            contact.phoneNumbers = [CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: phone))]
        }
        if let email = contactInfo.email {
            contact.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: email as NSString)]
        }

        let vc = CNContactViewController(forNewContact: contact)
        vc.delegate = context.coordinator
        return UINavigationController(rootViewController: vc)
    }

    public func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    public final class Coordinator: NSObject, CNContactViewControllerDelegate {
        private let onDismiss: () -> Void
        init(onDismiss: @escaping () -> Void) { self.onDismiss = onDismiss }

        public func contactViewController(_ viewController: CNContactViewController, didCompleteWith contact: CNContact?) {
            onDismiss()
        }
    }
}

/// Native AirPrint helper for 1-tap printing of exported searchable PDFs.
@MainActor
public enum AirPrintHelper {
    public static func printPDF(at url: URL, jobName: String, onFinished: (() -> Void)? = nil) {
        guard UIPrintInteractionController.canPrint(url) else {
            onFinished?()
            return
        }
        let printController = UIPrintInteractionController.shared
        let info = UIPrintInfo(dictionary: nil)
        info.outputType = .general
        info.jobName = jobName
        printController.printInfo = info
        printController.printingItem = url
        printController.present(animated: true) { controller, _, _ in
            controller.printingItem = nil
            onFinished?()
        }
    }
}
