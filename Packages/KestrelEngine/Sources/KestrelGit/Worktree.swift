import Darwin
// Worktree snapshot/restore used by conflict-aware branch checkout
// (core/crates/git/src/branch.rs).
import Foundation

enum WorktreeSnapshot: Equatable, Sendable {
    case missing
    case file(bytes: [UInt8], mode: UInt32)
    case symlink([UInt8])

    /// Capture the on-disk state at `abs`. Only a genuinely missing path
    /// snapshots as `.missing`; unreadable or non-regular paths are typed
    /// errors so callers abort before mutating anything.
    static func of(_ abs: String) throws -> WorktreeSnapshot {
        try ofBytes(Array(abs.utf8))
    }

    static func ofBytes(_ abs: [UInt8]) throws -> WorktreeSnapshot {
        guard let st = lstatBytes(abs) else {
            if errno == ENOENT { return .missing }
            throw GitError.io("cannot snapshot dirty path \(displayPath(abs)): \(errnoString())")
        }
        let mode = st.mode
        let kind = mode & 0o170000
        if kind == 0o120000 {
            do {
                return .symlink(try readLinkBytesRaw(abs))
            } catch {
                throw GitError.io("cannot snapshot dirty path \(displayPath(abs)): \(error)")
            }
        }
        if kind == 0o100000 {
            do {
                let bytes = try readFileBytesRaw(abs)
                return .file(bytes: bytes, mode: mode & 0o7777)
            } catch {
                throw GitError.io("cannot snapshot dirty path \(displayPath(abs)): \(error)")
            }
        }
        throw GitError.io(
            "cannot snapshot dirty path \(displayPath(abs)): not a regular file or symlink")
    }

    func restore(abs: String) throws {
        try restoreBytes(Array(abs.utf8))
    }

    func restoreBytes(_ abs: [UInt8]) throws {
        switch self {
        case .missing:
            if withByteCPath(abs, { Darwin.unlink($0) }) == 0 { return }
            if errno == ENOENT { return }
            throw GitError.io(
                "cannot restore dirty path \(displayPath(abs)): \(errnoString())")
        case .symlink(let target):
            let parent = parentPathBytes(abs)
            do {
                if !parent.isEmpty { try createDirectoryAllBytes(parent) }
                try removeFileIfExistsBytes(abs)
                try createSymlinkBytesRaw(target: target, at: abs)
            } catch {
                throw GitError.io("cannot restore dirty path \(displayPath(abs)): \(error)")
            }
        case .file(let bytes, let mode):
            let parent = parentPathBytes(abs)
            do {
                if !parent.isEmpty { try createDirectoryAllBytes(parent) }
                try writeAtomicBytes(abs, bytes: bytes, modeOverride: mode)
            } catch {
                throw GitError.io("cannot restore dirty path \(displayPath(abs)): \(error)")
            }
        }
    }
}
