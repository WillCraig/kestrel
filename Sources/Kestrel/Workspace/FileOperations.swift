import Darwin
import Foundation

/// Failures from the file-operations layer (issue #43). Payloads are
/// paths or short reasons, not raw `NSError` values, so the sidebar
/// can show them verbatim and tests can match on the case.
public enum FileOperationError: Error, Equatable {
    case emptyName
    case invalidName(String)
    case alreadyExists(String)
    case notFound(String)
    case notDirectory(String)
    case ioFailure(String)
}

extension FileOperationError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "Enter a name first."
        case .invalidName(let reason):
            return reason
        case .alreadyExists(let path):
            return "“\((path as NSString).lastPathComponent)” already exists there."
        case .notFound(let path):
            return "“\((path as NSString).lastPathComponent)” no longer exists. The folder may have changed outside Kestrel — it has been refreshed."
        case .notDirectory(let path):
            return "“\((path as NSString).lastPathComponent)” isn’t a folder."
        case .ioFailure(let detail):
            return "That didn’t work. \(detail)"
        }
    }
}

/// Create / rename / delete for the file browser (issue #43).
///
/// Every operation validates the requested name and refuses to
/// clobber: creating or renaming onto an existing item throws
/// `alreadyExists` and leaves both items untouched. Deletes are
/// permanent `removeItem` calls — the sidebar confirms first,
/// especially for folders and for files with unsaved buffer edits.
public struct FileOperations {
    public let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    /// Trims surrounding whitespace and rejects names a file browser
    /// must never create: empty, `.`/`..`, path separators, NUL and
    /// other control characters. Dotfiles (`.gitignore`) stay legal.
    public static func validatedName(_ rawName: String) throws -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw FileOperationError.emptyName
        }
        guard name != ".", name != ".." else {
            throw FileOperationError.invalidName("“\(name)” isn’t a usable name.")
        }
        guard !name.contains("/"), !name.contains("\0") else {
            throw FileOperationError.invalidName("Names can’t contain “/”.")
        }
        let hasControlCharacter = name.unicodeScalars.contains {
            $0.value < 0x20 || $0.value == 0x7F
        }
        guard !hasControlCharacter else {
            throw FileOperationError.invalidName("Names can’t contain control characters.")
        }
        return name
    }

    /// True when an item with `name` (validated) already sits in
    /// `directory`. Used for inline duplicate warnings in name prompts.
    public func destinationExists(named name: String, in directory: URL) -> Bool {
        fileManager.fileExists(
            atPath: directory.appendingPathComponent(name).path)
    }

    /// Creates an empty file `name` inside `directory` and returns
    /// its URL. Throws instead of truncating when the name is taken.
    @discardableResult
    public func createFile(named rawName: String, in directory: URL) throws -> URL {
        let name = try Self.validatedName(rawName)
        try requireDirectory(directory)
        let destination = directory.appendingPathComponent(name)
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw FileOperationError.alreadyExists(destination.path)
        }
        guard fileManager.createFile(atPath: destination.path, contents: nil, attributes: nil) else {
            throw FileOperationError.ioFailure(
                "Couldn't create “\(name)” in \(directory.lastPathComponent).")
        }
        return destination
    }

    /// Creates a folder `name` inside `directory` and returns its URL.
    @discardableResult
    public func createFolder(named rawName: String, in directory: URL) throws -> URL {
        let name = try Self.validatedName(rawName)
        try requireDirectory(directory)
        let destination = directory.appendingPathComponent(name)
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw FileOperationError.alreadyExists(destination.path)
        }
        do {
            try fileManager.createDirectory(
                at: destination, withIntermediateDirectories: false)
        } catch {
            throw Self.mapped(error, path: destination.path)
        }
        return destination
    }

    /// Renames `url` to `newName` in the same folder and returns the
    /// new URL. Renaming to the current name is a no-op success so
    /// the rename sheet can submit unchanged text harmlessly.
    @discardableResult
    public func rename(_ url: URL, to rawName: String) throws -> URL {
        let name = try Self.validatedName(rawName)
        let destination = url.deletingLastPathComponent().appendingPathComponent(name)
        if destination.path == url.path {
            return url
        }
        guard fileManager.fileExists(atPath: url.path) else {
            throw FileOperationError.notFound(url.path)
        }
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw FileOperationError.alreadyExists(destination.path)
        }
        do {
            try fileManager.moveItem(at: url, to: destination)
        } catch {
            throw Self.mapped(error, path: destination.path)
        }
        return destination
    }

    /// Permanently deletes the item at `url` (a folder goes with
    /// everything inside it). Callers confirm with the user first
    /// and close any open documents pointing at the path.
    public func delete(_ url: URL) throws {
        guard fileManager.fileExists(atPath: url.path) else {
            throw FileOperationError.notFound(url.path)
        }
        do {
            try fileManager.removeItem(at: url)
        } catch {
            throw Self.mapped(error, path: url.path)
        }
    }

    private func requireDirectory(_ directory: URL) throws {
        guard fileManager.fileExists(atPath: directory.path) else {
            throw FileOperationError.notFound(directory.path)
        }
        let isDirectory = (try? directory.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory
        guard isDirectory == true else {
            throw FileOperationError.notDirectory(directory.path)
        }
    }

    /// Maps common Cocoa file errors onto operation errors so the
    /// sidebar never shows a raw errno string for the routine cases
    /// (races between the existence check and the mutation).
    private static func mapped(_ error: Error, path: String) -> FileOperationError {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case 516: // fileExists
                return .alreadyExists(path)
            case 4, 260: // no such file / file doesn't exist
                return .notFound(path)
            default:
                break
            }
        }
        return .ioFailure(nsError.localizedDescription)
    }
}

/// Identity of a file's on-disk state at one moment: enough to tell
/// "the file changed since I read it" (mtime or size moved) from
/// "nothing happened". Captured when a document loads and after
/// every successful save; compared before the next save so an
/// external edit is never silently overwritten (issue #43).
public struct DiskFingerprint: Equatable {
    public let modificationDate: Date
    public let sizeBytes: UInt64

    public init(modificationDate: Date, sizeBytes: UInt64) {
        self.modificationDate = modificationDate
        self.sizeBytes = sizeBytes
    }

    /// Current fingerprint for `url`, or nil when the item can't be
    /// stat'ed (deleted, unreadable, provider offline).
    public static func current(
        for url: URL,
        fileManager: FileManager = .default
    ) -> DiskFingerprint? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date
        else {
            return nil
        }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        return DiskFingerprint(modificationDate: modified, sizeBytes: size)
    }
}

/// Atomic file writes (issue #43): the new bytes land in a temporary
/// sibling file, are fsync'ed, then `rename(2)` — atomic within the
/// same directory — swaps them over the destination. A crash or
/// failure at any point leaves the previous file fully intact; the
/// temporary is always cleaned up. Existing destination permissions
/// are carried onto the replacement.
public enum AtomicFileWriter {
    public static func write(
        text: String,
        to url: URL,
        encoding: String.Encoding = .utf8,
        fileManager: FileManager = .default
    ) throws {
        guard let data = text.data(using: encoding) else {
            throw FileOperationError.ioFailure(
                "Couldn't encode “\(url.lastPathComponent)” as text.")
        }
        try write(data: data, to: url, fileManager: fileManager)
    }

    public static func write(
        data: Data,
        to url: URL,
        fileManager: FileManager = .default
    ) throws {
        let directory = url.deletingLastPathComponent()
        let temporaryURL = directory.appendingPathComponent(
            ".\(url.lastPathComponent).kestrel-tmp-\(UUID().uuidString)")

        var attributes: [FileAttributeKey: Any]?
        if let existing = try? fileManager.attributesOfItem(atPath: url.path),
           let permissions = existing[.posixPermissions] as? NSNumber {
            attributes = [.posixPermissions: permissions]
        }
        guard fileManager.createFile(
            atPath: temporaryURL.path, contents: nil, attributes: attributes)
        else {
            throw FileOperationError.ioFailure(
                "Couldn't create a temporary file next to “\(url.lastPathComponent)”.")
        }

        do {
            let handle = try FileHandle(forWritingTo: temporaryURL)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            // Same-directory rename: the destination is never in a
            // partial state — readers see either the old file or the
            // complete new one.
            guard Darwin.rename(temporaryURL.path, url.path) == 0 else {
                let message = String(cString: Darwin.strerror(Darwin.errno))
                throw FileOperationError.ioFailure(
                    "Couldn't replace “\(url.lastPathComponent)”: \(message).")
            }
            fsyncDirectory(directory)
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            if let operationError = error as? FileOperationError {
                throw operationError
            }
            throw FileOperationError.ioFailure((error as NSError).localizedDescription)
        }
    }

    /// Best-effort fsync of the containing directory so the rename
    /// itself survives a crash. Failure is not actionable — the
    /// write has already landed.
    private static func fsyncDirectory(_ directory: URL) {
        guard let handle = try? FileHandle(forReadingFrom: directory) else { return }
        try? handle.synchronize()
        try? handle.close()
    }
}

/// Cheap change token for one directory listing: the sorted child
/// names. Comparing snapshots tells the tree store whether an
/// external change actually altered what the sidebar shows, without
/// stat'ing every entry (issue #43).
public struct DirectorySnapshot: Equatable {
    public let childNames: [String]

    public init(childNames: [String]) {
        self.childNames = childNames.sorted()
    }

    public static func snapshot(
        of directory: URL,
        fileManager: FileManager = .default
    ) -> DirectorySnapshot? {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else {
            return nil
        }
        return DirectorySnapshot(childNames: names)
    }

    public func hasChanged(comparedTo other: DirectorySnapshot) -> Bool {
        childNames != other.childNames
    }
}

/// Windowing for very large folders (issue #43): the sidebar renders
/// one page of rows per directory and grows by a page per
/// "Show More", so a folder with thousands of entries neither stalls
/// the main thread on first expansion nor builds thousands of views.
public enum DirectoryWindowPolicy {
    public static let pageSize = 250

    public static func visibleCount(requested: Int, totalCount: Int) -> Int {
        max(0, min(requested, totalCount))
    }

    public static func nextRequested(after requested: Int) -> Int {
        requested + pageSize
    }

    public static func hasMore(requested: Int, totalCount: Int) -> Bool {
        requested < totalCount
    }
}

/// Which unsaved changes must be confirmed before an action that
/// leaves the current folder context (switching or closing the
/// workspace) or discards a buffer (deleting its file) — issue #43.
///
/// Only local, on-disk documents count: starter samples have no
/// backing file to lose, remote buffers belong to a host session
/// with its own lifecycle, and documents outside the open folder
/// are not at risk from a folder switch.
public enum UnsavedChangesPolicy {
    public static func dirtyLocalDocuments(
        _ documents: [EditorDocument],
        under workspaceURL: URL?
    ) -> [EditorDocument] {
        let rootPath = workspaceURL?.standardizedFileURL.path
        return documents.filter { document in
            guard document.isDirty, !document.isRemote, document.path.hasPrefix("/")
            else { return false }
            guard let rootPath else { return true }
            return document.path == rootPath || document.path.hasPrefix(rootPath + "/")
        }
    }

    public static func requiresConfirmation(
        for documents: [EditorDocument],
        under workspaceURL: URL?
    ) -> Bool {
        !dirtyLocalDocuments(documents, under: workspaceURL).isEmpty
    }

    /// One-sentence, VoiceOver-friendly summary used by the switch
    /// and delete confirmations.
    public static func summary(dirtyDocuments: [EditorDocument]) -> String {
        let names = dirtyDocuments.map(\.displayName)
        switch names.count {
        case 0:
            return "No files have unsaved changes."
        case 1:
            return "“\(names[0])” has unsaved changes."
        case 2:
            return "“\(names[0])” and “\(names[1])” have unsaved changes."
        default:
            return "“\(names[0])”, “\(names[1])” and \(names.count - 2) more have unsaved changes."
        }
    }
}
