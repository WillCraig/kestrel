import Foundation

/// Timestamped names, recency ordering, iCloud download state, and
/// conflict handling for loose Scratchpad files (issue #73).
///
/// Everything here is pure or takes the file system explicitly so the
/// naming, collision, ordering, and conflict decisions can be unit
/// tested without iCloud. The one exception is `NSFileVersion`
/// detection, which only reads metadata and simply reports no
/// conflicts outside a ubiquity container.

/// Naming for "New Scratch File" (issue #73): `Scratch yyyy-MM-dd HH.mm.txt`
/// in local time, with ` 2`, ` 3`, … appended before the extension when
/// that minute's name is already taken. The creator loops on
/// `FileOperations.createFile`'s refusal, so a name is never
/// overwritten even if another writer wins the race between listing
/// and creating.
enum ScratchpadFileNamer {
    static let defaultExtension = "txt"

    static func baseName(at date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return "Scratch " + formatter.string(from: date)
    }

    /// First free name for `date` given the names already taken in the
    /// Scratchpad: the plain timestamped name, then ` 2`, ` 3`, …
    /// (suffix before the extension).
    static func candidateName(
        at date: Date,
        taken: Set<String>,
        extension ext: String = ScratchpadFileNamer.defaultExtension,
        timeZone: TimeZone = .current
    ) -> String {
        let base = baseName(at: date, timeZone: timeZone)
        let suffix = normalizedExtension(ext)
        func name(_ index: Int) -> String {
            let stem = index <= 1 ? base : "\(base) \(index)"
            return suffix.isEmpty ? stem : "\(stem).\(suffix)"
        }
        var index = 1
        while taken.contains(name(index)) {
            index += 1
        }
        return name(index)
    }

    static func normalizedExtension(_ ext: String) -> String {
        ext.hasPrefix(".") ? String(ext.dropFirst()) : ext
    }
}

/// Creates timestamped scratch files at the Scratchpad top level.
/// Creation goes through `FileOperations.createFile`, which refuses
/// an existing destination — so the loop below can retry with the
/// next suffix instead of ever overwriting.
struct ScratchpadNewFileCreator {
    let fileOperations: FileOperations

    init(fileOperations: FileOperations = FileOperations()) {
        self.fileOperations = fileOperations
    }

    @discardableResult
    func create(
        in directory: URL,
        at date: Date = Date(),
        extension ext: String = ScratchpadFileNamer.defaultExtension,
        timeZone: TimeZone = .current
    ) throws -> URL {
        var taken = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        while true {
            let name = ScratchpadFileNamer.candidateName(
                at: date, taken: taken, extension: ext, timeZone: timeZone)
            do {
                return try fileOperations.createFile(named: name, in: directory)
            } catch FileOperationError.alreadyExists {
                // Lost a race between listing and creating: retry with
                // the next suffix, never overwrite.
                taken.insert(name)
            }
        }
    }
}

/// Ordering for the Scratchpad root listing (issue #73): project
/// folders first (by name, like everywhere else), then loose files
/// most recently modified first. A missing modification date sorts
/// last among files; equal dates break ties by name so the order is
/// deterministic.
enum ScratchpadOrdering {
    static func isLooseFile(
        _ entry: DirectoryEntry,
        directlyUnder scratchpadRoot: URL
    ) -> Bool {
        !entry.isDirectory
            && entry.url.deletingLastPathComponent().standardizedFileURL.path
                == scratchpadRoot.standardizedFileURL.path
    }

    static func sorted(_ entries: [DirectoryEntry]) -> [DirectoryEntry] {
        entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            if lhs.isDirectory {
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            let lhsDate = lhs.modificationDate ?? .distantPast
            let rhsDate = rhs.modificationDate ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

/// iCloud download state for one Scratchpad entry (issue #73).
/// Evicted files (present in the container but not on this device)
/// show a cloud badge and start downloading when opened.
enum ScratchpadCloudState: Equatable {
    case downloaded
    case notDownloaded
    case unknown

    var needsBadge: Bool { self == .notDownloaded }
    var needsDownloadOnOpen: Bool { self == .notDownloaded }

    static func state(
        downloadingStatus: URLUbiquitousItemDownloadingStatus?
    ) -> ScratchpadCloudState {
        switch downloadingStatus {
        case .notDownloaded:
            return .notDownloaded
        case .downloaded, .current:
            return .downloaded
        case .none:
            return .unknown
        @unknown default:
            return .unknown
        }
    }

    /// Pure open-time decision: only evicted files start a download.
    static func shouldStartDownload(_ state: ScratchpadCloudState) -> Bool {
        state.needsDownloadOnOpen
    }
}

/// Starts downloading an evicted ubiquity item. Returns whether a
/// download was kicked off. Local (non-ubiquitous) files return
/// false and are opened normally.
enum ScratchpadCloudDownloader {
    @discardableResult
    static func startDownloadingIfNeeded(
        at url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let status = (try? url.resourceValues(
            forKeys: [.ubiquitousItemDownloadingStatusKey]))?
            .ubiquitousItemDownloadingStatus
        guard ScratchpadCloudState.shouldStartDownload(
            ScratchpadCloudState.state(downloadingStatus: status)) else {
            return false
        }
        do {
            try fileManager.startDownloadingUbiquitousItem(at: url)
            return true
        } catch {
            return false
        }
    }
}

/// Autosave timing for Scratchpad documents (issue #73, #69 §6):
/// a short quiet period after the last edit, so edits land on disk
/// well within ~2 s of stopping typing. Flushing (backgrounding,
/// tab/workspace switch) writes immediately. Applies only inside
/// the Scratchpad; other workspaces keep explicit save.
public enum ScratchpadAutosave {
    public static let debounceInterval: TimeInterval = 1
}

/// Writes through `NSFileCoordinator` so iCloud sees consistent
/// Scratchpad writes (issue #69 §6): the atomic temp-sibling + rename
/// still happens, inside a coordinated replacing write.
enum ScratchpadCoordinatedWriter {
    static func write(text: String, to url: URL) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var writeError: Error?
        coordinator.coordinate(
            writingItemAt: url, options: .forReplacing, error: &coordinationError
        ) { coordinatedURL in
            do {
                try AtomicFileWriter.write(text: text, to: coordinatedURL)
            } catch {
                writeError = error
            }
        }
        if let writeError {
            throw writeError
        }
        if let coordinationError {
            throw FileOperationError.ioFailure(coordinationError.localizedDescription)
        }
    }
}

/// What the user can do about a Scratchpad conflict (issue #73).
/// No choice is ever picked automatically: both sides differing
/// always needs the user, and Keep Both preserves both versions.
enum ScratchpadConflictChoice: Equatable {
    case keepMine
    case useOther
    case keepBoth
}

enum ScratchpadConflictDecision: Equatable {
    /// Buffer and disk agree (or only the buffer moved): saving is
    /// safe, no prompt.
    case noConflict
    /// Only the disk moved: reloading loses nothing.
    case reloadIsSafe
    /// Both sides moved to different content (or there is no
    /// baseline to prove otherwise): the user must choose.
    case needsUserChoice
    /// The file vanished on disk: the buffer is the only copy.
    case deletedOnDisk

    static func decide(
        savedText: String?,
        bufferText: String,
        diskText: String?
    ) -> ScratchpadConflictDecision {
        switch ExternalChangePlanner.classify(
            savedText: savedText, bufferText: bufferText, diskText: diskText) {
        case .unchanged, .localOnly:
            return .noConflict
        case .externalOnly:
            return .reloadIsSafe
        case .conflict:
            return .needsUserChoice
        case .deleted:
            return .deletedOnDisk
        }
    }
}

/// Conflict file naming (issue #69 §7): the other version lands next
/// to the original as `name (conflict from yyyy-MM-dd HH.mm).ext`,
/// with ` 2`, ` 3`, … before the extension if that name is taken.
enum ScratchpadConflictNamer {
    static func candidateName(
        forOriginalName original: String,
        taken: Set<String>,
        at date: Date,
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let marker = " (conflict from \(formatter.string(from: date)))"

        let stem: String
        let ext: String
        if let dot = original.lastIndex(of: "."), dot != original.startIndex {
            stem = String(original[..<dot])
            ext = String(original[dot...])
        } else {
            stem = original
            ext = ""
        }

        var index = 1
        while true {
            let suffix = index <= 1 ? "" : " \(index)"
            let candidate = stem + marker + suffix + ext
            if !taken.contains(candidate) {
                return candidate
            }
            index += 1
        }
    }
}

/// Executes a conflict choice against real files. Keep Both is the
/// load-bearing case: the other version is written to a fresh
/// sibling *before* the buffer overwrites the original, so neither
/// version can be lost, and the sibling name never overwrites an
/// existing file.
enum ScratchpadConflictResolver {
    /// Writes `otherText` beside `originalURL` under a conflict name
    /// and `bufferText` to `originalURL` itself. Returns the sibling
    /// URL holding the other version.
    @discardableResult
    static func keepBoth(
        bufferText: String,
        otherText: String,
        originalURL: URL,
        at date: Date = Date(),
        timeZone: TimeZone = .current,
        fileManager: FileManager = .default
    ) throws -> URL {
        let directory = originalURL.deletingLastPathComponent()
        var taken = Set(
            (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [])
        let siblingName = ScratchpadConflictNamer.candidateName(
            forOriginalName: originalURL.lastPathComponent,
            taken: taken, at: date, timeZone: timeZone)
        let siblingURL = directory.appendingPathComponent(siblingName)

        // Other version first: if this write fails, the original and
        // the buffer are both untouched and nothing is lost.
        try AtomicFileWriter.write(text: otherText, to: siblingURL)
        try ScratchpadCoordinatedWriter.write(text: bufferText, to: originalURL)
        return siblingURL
    }

    /// Unresolved `NSFileVersion` conflicts reported by iCloud for
    /// this item. Empty for local files and outside a container.
    static func unresolvedConflictVersions(at url: URL) -> [NSFileVersion] {
        NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []
    }

    static func hasUnresolvedConflict(at url: URL) -> Bool {
        !unresolvedConflictVersions(at: url).isEmpty
    }

    /// Marks iCloud conflicts resolved after an explicit user choice
    /// (used by Keep Mine / Keep Both once the winning text is on
    /// disk). Best-effort: the file contents are already safe.
    static func removeOtherVersions(at url: URL) {
        _ = try? NSFileVersion.removeOtherVersionsOfItem(at: url)
    }
}

/// Watches ubiquity metadata under the Scratchpad root (issue
/// #73, #69 §7): a download finishing or a file arriving from
/// another device fires `onUpdate` on the main queue, so the
/// sidebar badges refresh and a waited-for download opens.
/// Inert outside iCloud — local-only Scratchpads never start it.
final class ScratchpadMetadataMonitor {
    private let query = NSMetadataQuery()
    private var observer: NSObjectProtocol?
    private var startedRootPath: String?

    /// Starts (or re-scopes) the query. Restarting for the same
    /// root is a no-op, so resolving on every window is cheap.
    func start(root: URL, onUpdate: @escaping () -> Void) {
        let rootPath = root.standardizedFileURL.path
        guard startedRootPath != rootPath else { return }
        stop()
        startedRootPath = rootPath
            query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        query.predicate = NSPredicate(
            format: "%K BEGINSWITH %@",
            NSMetadataItemPathKey, rootPath)
            observer = NotificationCenter.default.addObserver(
                forName: NSNotification.Name.NSMetadataQueryDidUpdate,
            object: query, queue: .main
        ) { _ in
            onUpdate()
        }
        query.start()
    }

    func stop() {
        query.stop()
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        startedRootPath = nil
    }
}

