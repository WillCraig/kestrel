import Foundation

/// Creates a fresh, timestamped scratch file at the top level of the
/// Scratchpad (issue #69 §5, used by issue #72's intent).
///
/// Names are `Scratch yyyy-MM-dd HH.mm.txt` in local time; when that
/// minute already has a file, ` 2`, ` 3`, … is appended before the
/// extension. Creation goes through `FileOperations.createFile`, which
/// refuses to overwrite, so an existing scratch file is never clobbered.
///
/// Issue #73 should adopt this creator for its palette command and
/// sidebar "+" (calling `create(in:)` and opening the returned URL)
/// rather than duplicating the naming. The App Intent calls it before
/// delivering the `.newFile` quick action, so window-side `.newFile`
/// handling must open the created file instead of creating a second one
/// for intent-launched runs.
struct ScratchpadNewFileCreator {
    static let defaultExtension = "txt"
    /// Upper bound on same-minute collision suffixes before giving up.
    static let maxAttempts = 1_000

    var now: () -> Date = { Date() }
    var timeZone: TimeZone = .current
    var fileOperations = FileOperations()

    /// Creates the next timestamped scratch file inside `scratchpad`
    /// and returns its URL. The file is empty; callers open it.
    func create(in scratchpad: URL) throws -> URL {
        let base = Self.baseName(at: now(), timeZone: timeZone)
        for suffix in 1...Self.maxAttempts {
            let name = Self.candidateName(baseName: base, suffix: suffix)
            do {
                return try fileOperations.createFile(named: name, in: scratchpad)
            } catch FileOperationError.alreadyExists {
                continue
            }
        }
        throw FileOperationError.alreadyExists(
            scratchpad.appendingPathComponent(
                Self.candidateName(baseName: base, suffix: Self.maxAttempts)).path)
    }

    /// `Scratch 2026-12-15 18.42` for the given instant.
    static func baseName(at date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return "Scratch \(formatter.string(from: date))"
    }

    /// `Scratch 2026-12-15 18.42.txt`, then `… 18.42 2.txt`, `… 3.txt`.
    static func candidateName(
        baseName: String,
        suffix: Int,
        fileExtension: String = defaultExtension
    ) -> String {
        if suffix <= 1 {
            return "\(baseName).\(fileExtension)"
        }
        return "\(baseName) \(suffix).\(fileExtension)"
    }

    /// True only when `url` is an existing regular file directly inside
    /// `scratchpad`. The App Intent creates a file before routing the
    /// action; the window checks this before opening that URL so a
    /// stale, moved, or unrelated path is never opened in place of a
    /// fresh scratch file — it creates one instead.
    static func isUsableCreatedFile(
        _ url: URL,
        in scratchpad: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let file = url.standardizedFileURL
        let root = scratchpad.standardizedFileURL
        guard file.deletingLastPathComponent().path == root.path else { return false }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: file.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else { return false }
        return true
    }
}
