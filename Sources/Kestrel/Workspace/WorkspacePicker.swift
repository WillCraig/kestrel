import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// SwiftUI bridge to `UIDocumentPickerViewController` for choosing a
/// workspace folder from Files (iCloud Drive, On My iPad, Working Copy,
/// and third-party document providers).
///
/// `asCopy: false` is essential: the returned URL refers to the original
/// folder, so a security-scoped bookmark persisted by
/// `RecentWorkspacesStore` reopens that same folder on the next launch.
struct WorkspaceFolderPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    var onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [UTType.folder],
            asCopy: false
        )
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(
        _ uiViewController: UIDocumentPickerViewController,
        context: Context
    ) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    /// Forwards picker callbacks into SwiftUI.
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: (URL) -> Void
        private let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            guard let url = urls.first else {
                onCancel()
                return
            }
            onPick(WorkspacePickerRedirect.resolvedFolder(for: url))
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

/// The folder picker exposes `On My iPad › Kestrel` through the system
/// LocalStorage file provider. On iOS 27 (reproduced on the iPad Air
/// simulator) choosing that app folder hands the app the provider's
/// empty shared `File Provider Storage` directory instead of the
/// app's visible Documents folder (Scratchpad, projects). Redirect
/// that exact empty provider root to Documents; any real picked folder
/// or non-empty provider directory passes through untouched.
enum WorkspacePickerRedirect {
    static let fileProviderStorageName = "File Provider Storage"

    static func resolvedFolder(
        for url: URL,
        documentsDirectory: URL? = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first,
        fileManager: FileManager = .default
    ) -> URL {
        let standardized = url.standardizedFileURL
        guard standardized.lastPathComponent == fileProviderStorageName,
              standardized.path.contains("/Containers/Shared/AppGroup/"),
              let documentsDirectory,
              standardized != documentsDirectory.standardizedFileURL,
              let children = try? fileManager.contentsOfDirectory(atPath: standardized.path),
              children.allSatisfy({ $0 == ".DS_Store" })
        else { return url }
        return documentsDirectory
    }
}
