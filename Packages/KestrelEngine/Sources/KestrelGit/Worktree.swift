// Worktree snapshot/restore used by conflict-aware branch checkout
// (core/crates/git/src/branch.rs).
import Foundation
import Darwin

enum WorktreeSnapshot: Equatable, Sendable {
    case missing
    case file(bytes: [UInt8], mode: UInt32)
    case symlink([UInt8])

    /// Capture the on-disk state at `abs`. Only a genuinely missing path
    /// snapshots as `.missing`; unreadable or non-regular paths are typed
    /// errors so callers abort before mutating anything.
    static func of(_ abs: String) throws -> WorktreeSnapshot {
        var info = stat()
        if lstat(abs, &info) != 0 {
            if errno == ENOENT { return .missing }
            throw GitError.io("cannot snapshot dirty path \(abs): \(errnoString())")
        }
        let mode = UInt32(info.st_mode)
        let kind = mode & 0o170000
        if kind == 0o120000 {
            do {
                return .symlink(try readLinkBytes(abs))
            } catch {
                throw GitError.io("cannot snapshot dirty path \(abs): \(error)")
            }
        }
        if kind == 0o100000 {
            do {
                let bytes = try readFileBytes(abs)
                return .file(bytes: bytes, mode: mode & 0o7777)
            } catch {
                throw GitError.io("cannot snapshot dirty path \(abs): \(error)")
            }
        }
        throw GitError.io("cannot snapshot dirty path \(abs): not a regular file or symlink")
    }

    func restore(abs: String) throws {
        switch self {
        case .missing:
            if Darwin.unlink(abs) == 0 { return }
            if errno == ENOENT { return }
            throw GitError.io("cannot restore dirty path \(abs): \(errnoString())")
        case .symlink(let target):
            let parent = (abs as NSString).deletingLastPathComponent
            do {
                if !parent.isEmpty { try createDirectoryAll(parent) }
                try removeFileIfExists(abs)
                try createSymlinkBytes(target: target, at: abs)
            } catch {
                throw GitError.io("cannot restore dirty path \(abs): \(error)")
            }
        case .file(let bytes, let mode):
            let parent = (abs as NSString).deletingLastPathComponent
            do {
                if !parent.isEmpty { try createDirectoryAll(parent) }
                try writeAtomicWithMode(abs, bytes: bytes, modeOverride: mode)
            } catch {
                throw GitError.io("cannot restore dirty path \(abs): \(error)")
            }
        }
    }
}
