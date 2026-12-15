import Foundation

/// How a document's file on disk relates to its saved state and its
/// live buffer (issue #50). Mirrors kestrel-core's
/// `KestrelExternalChange` discriminants (core #450, stable ABI —
/// see `kestrel.h`): the Swift planner below implements the same
/// truth table so prompting can be unit-tested (and can fall back)
/// without an editor handle, and the bridge maps core's verdict
/// onto these cases one-to-one.
public enum ExternalChangeVerdict: Equatable {
    /// Disk bytes and buffer agree (untouched, or both sides changed
    /// independently to identical content): nothing to do.
    case unchanged
    /// Only the disk changed since the save: reloading is safe.
    case externalOnly
    /// Only the buffer changed since the save: a plain save suffices.
    case localOnly
    /// Both sides changed to different contents: prompt the user.
    case conflict
    /// The file no longer exists on disk.
    case deleted
}

/// Pure external-change classification (issue #50): the truth table
/// of core's `check_external_change`, over Swift strings instead of
/// serialized bytes. The app's full-text documents load strict
/// UTF-8 (`LargeFileLoader` path in `EditorWindowModel`), so string
/// equality is content equality for every document this planner
/// classifies; non-UTF-8 disk bytes never reach it (the caller
/// maps a decode failure to `.conflict`, the safe prompt).
public enum ExternalChangePlanner {
    /// - Parameters:
    ///   - savedText: content at load/last save, or nil when the
    ///     buffer has no saved baseline (imported, restored, or
    ///     newly created documents).
    ///   - bufferText: the live buffer text.
    ///   - diskText: the file's current on-disk text, or nil when
    ///     the file is missing/deleted.
    public static func classify(
        savedText: String?,
        bufferText: String,
        diskText: String?
    ) -> ExternalChangeVerdict {
        guard let diskText else { return .deleted }
        guard let savedText else {
            // No baseline to compare against: identical contents
            // need no action, anything else might be someone else's
            // edit, so it prompts as a conflict.
            return diskText == bufferText ? .unchanged : .conflict
        }
        // Both sides converged on the same content (core checks
        // this first): nothing to prompt about, a save just writes
        // the same bytes.
        if diskText == bufferText { return .unchanged }
        switch (diskText == savedText, bufferText == savedText) {
        case (true, true):
            return .unchanged
        case (true, false):
            return .localOnly
        case (false, true):
            return .externalOnly
        case (false, false):
            return .conflict
        }
    }
}

/// FNV-1a 64-bit content hash as 16 lowercase hex characters —
/// byte-for-byte kestrel-core's `content_hash` (project recovery
/// store, issue #451). The recovery entry id for a key is this
/// hash of the key's bytes, and each entry header records this
/// hash of its payload, so the shell can recognise "the payload
/// already equals the file on disk" (a save that landed just
/// before a crash) without trusting core's best-effort
/// `differs_from_target` (computed through a recovery-rooted
/// filesystem, where absolute target paths usually read as
/// missing). Corruption detection only — not cryptographic,
/// exactly as in core.
public enum ContentHash {
    public static func hexDigest(of bytes: [UInt8]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let digits = String(hash, radix: 16)
        return String(repeating: "0", count: max(0, 16 - digits.count)) + digits
    }

    public static func hexDigest(of data: Data) -> String {
        hexDigest(of: [UInt8](data))
    }

    /// The recovery entry id core assigns to `key`.
    public static func recoveryID(forKey key: String) -> String {
        hexDigest(of: [UInt8](key.utf8))
    }
}
