import Foundation

/// Failures while creating the Scratchpad folder or moving the local
/// fallback into iCloud. Payloads are short reasons so tests can match
/// the case without comparing `NSError`.
enum ScratchpadStoreError: Error, Equatable {
    /// A migration destination is already occupied. The store refuses
    /// the move so neither copy is overwritten.
    case destinationExists(String)
    case ioFailure(String)
}

extension ScratchpadStoreError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .destinationExists(let name):
            return "“\(name)” is already in the iCloud Scratchpad, so the local copy was left in place."
        case .ioFailure(let detail):
            return detail
        }
    }
}

/// The folder later UI opens as the Scratchpad workspace.
struct ScratchpadLocation: Equatable, Sendable {
    /// `Documents/Scratchpad` in the iCloud container, or in the app's
    /// local Documents directory when iCloud is unavailable.
    var url: URL
    /// True when this iPad is the only copy. The banner is
    /// `ScratchpadStore.localOnlyBanner`.
    var isLocalOnly: Bool
}

/// One top-level local Scratchpad item moved into iCloud.
struct ScratchpadMovedItem: Equatable, Sendable {
    var fromName: String
    var toName: String
}

/// Result of resolving the Scratchpad, including anything just migrated.
struct ScratchpadResolution: Equatable, Sendable {
    var location: ScratchpadLocation
    /// Local items moved during this call, in name order. Empty when
    /// iCloud is unavailable, the local folder is missing, or a previous
    /// call already migrated them.
    var moved: [ScratchpadMovedItem]
}

/// Collision names for the local-to-iCloud move.
///
/// A free name is kept. A taken name gains ` (local)` before its
/// extension (`notes.txt` → `notes (local).txt`), then ` (local 2)`,
/// ` (local 3)`, and so on. A leading-dot name with no further dot
/// (`.gitignore`) has no extension, so the suffix goes at the end.
enum ScratchpadMigrationNames {
    static func destinationName(for original: String, taken: Set<String>) -> String {
        guard taken.contains(original) else { return original }
        var index = 1
        while true {
            let candidate = suffixed(original, index: index)
            if !taken.contains(candidate) {
                return candidate
            }
            index += 1
        }
    }

    private static func suffixed(_ name: String, index: Int) -> String {
        let marker = index == 1 ? " (local)" : " (local \(index))"
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else {
            return name + marker
        }
        let extensionStart = name.index(after: dot)
        guard !name[extensionStart...].isEmpty else { return name + marker }
        return String(name[..<dot]) + marker + String(name[dot...])
    }
}

/// File-system calls the Scratchpad resolver needs. Tests supply an
/// in-memory implementation; the app uses `FileManagerScratchpadFiles`.
///
/// `ubiquityContainerURL` maps to `FileManager.url(forUbiquityContainerIdentifier:)`,
/// which can block. `ScratchpadStore` calls it off the main thread.
protocol ScratchpadFileLocating: Sendable {
    func ubiquityContainerURL(for containerIdentifier: String?) -> URL?
    func localDocumentsURL() -> URL
    func itemExists(at url: URL) -> Bool
    func createDirectoryIfNeeded(at url: URL) throws
    func childNames(at url: URL) throws -> [String]
    func makeUbiquitous(itemAt source: URL, destinationURL: URL) throws
}

/// Resolves, creates, and (when iCloud appears later) migrates the
/// Scratchpad directory. One place for the rest of the app to ask
/// where the Scratchpad is.
struct ScratchpadStore: Sendable {
    static let folderName = "Scratchpad"
    static let containerIdentifier = "iCloud.com.willcraig.kestrel"
    /// Non-blocking banner copy when `ScratchpadLocation.isLocalOnly`.
    static let localOnlyBanner = "Scratchpad is stored only on this iPad"

    private let files: any ScratchpadFileLocating

    init(files: any ScratchpadFileLocating = FileManagerScratchpadFiles()) {
        self.files = files
    }

    /// Creates the Scratchpad folder if needed and returns it.
    ///
    /// iCloud wins when `url(forUbiquityContainerIdentifier:)` returns
    /// the container: the folder is `<container>/Documents/Scratchpad`.
    /// A nil container (signed out, iCloud Drive off, or the entitlement
    /// not on the profile yet) uses `<app Documents>/Scratchpad` and
    /// reports `isLocalOnly`. Local items are moved into iCloud with
    /// `setUbiquitous` once the container exists. Taken names keep both
    /// copies; the local one is renamed with a ` (local)` suffix.
    func resolve() async throws -> ScratchpadResolution {
        let files = self.files
        let container: URL? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let url = files.ubiquityContainerURL(for: ScratchpadStore.containerIdentifier)
                continuation.resume(returning: url)
            }
        }
        if let container {
            let scratchpad = Self.scratchpadURL(
                documents: container.appendingPathComponent("Documents", isDirectory: true))
            try files.createDirectoryIfNeeded(at: scratchpad)
            let moved = try migrateLocalScratchpad(into: scratchpad)
            return ScratchpadResolution(
                location: ScratchpadLocation(url: scratchpad, isLocalOnly: false),
                moved: moved)
        }
        let scratchpad = Self.scratchpadURL(documents: files.localDocumentsURL())
        try files.createDirectoryIfNeeded(at: scratchpad)
        return ScratchpadResolution(
            location: ScratchpadLocation(url: scratchpad, isLocalOnly: true),
            moved: [])
    }

    private static func scratchpadURL(documents: URL) -> URL {
        documents.appendingPathComponent(folderName, isDirectory: true)
    }

    private func migrateLocalScratchpad(into icloudScratch: URL) throws -> [ScratchpadMovedItem] {
        let localScratch = Self.scratchpadURL(documents: files.localDocumentsURL())
        guard files.itemExists(at: localScratch) else { return [] }
        let localNames = try files.childNames(at: localScratch).sorted()
        var taken = Set(try files.childNames(at: icloudScratch))
        var moved: [ScratchpadMovedItem] = []
        for name in localNames {
            let destinationName = ScratchpadMigrationNames.destinationName(for: name, taken: taken)
            let destination = icloudScratch.appendingPathComponent(destinationName)
            if files.itemExists(at: destination) {
                throw ScratchpadStoreError.destinationExists(destinationName)
            }
            try files.makeUbiquitous(
                itemAt: localScratch.appendingPathComponent(name),
                destinationURL: destination)
            taken.insert(destinationName)
            moved.append(ScratchpadMovedItem(fromName: name, toName: destinationName))
        }
        return moved
    }
}

/// Production file system. The ubiquity lookup is synchronous and can
/// block; call it through `ScratchpadStore.resolve()`, which leaves the
/// main thread first.
struct FileManagerScratchpadFiles: ScratchpadFileLocating, @unchecked Sendable {
    private let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func ubiquityContainerURL(for containerIdentifier: String?) -> URL? {
        fileManager.url(forUbiquityContainerIdentifier: containerIdentifier)
    }

    func localDocumentsURL() -> URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    func itemExists(at url: URL) -> Bool {
        fileManager.fileExists(atPath: url.path)
    }

    func createDirectoryIfNeeded(at url: URL) throws {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw ScratchpadStoreError.ioFailure(
                    "\(url.lastPathComponent) exists and is not a folder.")
            }
            return
        }
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw ScratchpadStoreError.ioFailure(error.localizedDescription)
        }
    }

    func childNames(at url: URL) throws -> [String] {
        do {
            return try fileManager.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [])
                .map(\.lastPathComponent)
        } catch {
            throw ScratchpadStoreError.ioFailure(error.localizedDescription)
        }
    }

    func makeUbiquitous(itemAt source: URL, destinationURL: URL) throws {
        if fileManager.fileExists(atPath: destinationURL.path) {
            throw ScratchpadStoreError.destinationExists(destinationURL.lastPathComponent)
        }
        do {
            try fileManager.setUbiquitous(true, itemAt: source, destinationURL: destinationURL)
        } catch {
            throw ScratchpadStoreError.ioFailure(error.localizedDescription)
        }
    }
}
