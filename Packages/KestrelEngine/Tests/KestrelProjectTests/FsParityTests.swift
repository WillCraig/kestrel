import Darwin
import Foundation
import KestrelTestSupport
import XCTest

@testable import KestrelProject

private func makeTempDir(_ tag: String) throws -> String {
    let path = NSTemporaryDirectory() + "kestrel-fs-parity-\(tag)-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
}

private func errKind<T>(_ body: @autoclosure () throws -> T) -> FsErrorKind? {
    do {
        _ = try body()
        return nil
    } catch let e as FsError { return e.kind } catch { return nil }
}

private func entryNames(_ fs: Fs, _ path: String) throws -> [String] {
    try fs.readDir(path).map { $0.name }
}

private func waitEvent(_ stream: WatchStream, timeout: TimeInterval = 3) -> WatchEvent? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let event = stream.tryNext() { return event }
        usleep(5_000)
    }
    return stream.tryNext()
}

final class FsParityTests: XCTestCase {
    private func runSuite(_ fs: Fs, setMode: (String, UInt32) -> Bool) throws {
        // Missing paths.
        XCTAssertEqual(errKind(try fs.metadata("nope")), .notFound)
        XCTAssertEqual(errKind(try fs.read("nope")), .notFound)
        XCTAssertFalse(fs.exists("nope"))

        // Writes require an existing parent; create_dir_all is idempotent.
        XCTAssertEqual(errKind(try fs.writeAtomic("a/b.txt", [0x78])), .notFound)
        try fs.createDirAll("a/b")
        try fs.createDirAll("a/b")
        XCTAssertTrue(try fs.metadata("a/b").isDir)

        // A file in the way of create_dir_all fails.
        try fs.writeAtomic("a/file.txt", Array("f".utf8))
        XCTAssertEqual(errKind(try fs.createDirAll("a/file.txt/sub")), .notADirectory)
        XCTAssertEqual(errKind(try fs.createDirAll("a/file.txt")), .alreadyExists)

        // Path traversing a regular file as an intermediate component.
        XCTAssertEqual(errKind(try fs.metadata("a/file.txt/sub")), .notADirectory)
        XCTAssertEqual(errKind(try fs.read("a/file.txt/sub")), .notADirectory)
        XCTAssertEqual(errKind(try fs.readDir("a/file.txt/sub")), .notADirectory)
        XCTAssertEqual(errKind(try fs.remove("a/file.txt/sub")), .notADirectory)
        XCTAssertEqual(errKind(try fs.rename("a/file.txt/sub", "a/b/moved")), .notADirectory)
        XCTAssertEqual(errKind(try fs.rename("a/file.txt", "a/file.txt/sub")), .notADirectory)
        XCTAssertEqual(errKind(try fs.writeAtomic("a/file.txt/sub", [0x78])), .notADirectory)
        XCTAssertEqual(errKind(try fs.read("a/nope/sub")), .notFound)

        // CRLF bytes survive a save byte-for-byte.
        let crlf = Array("one\r\ntwo\r\n".utf8)
        try fs.writeAtomic("a/b/hello.txt", crlf)
        XCTAssertEqual(try fs.read("a/b/hello.txt"), crlf)
        XCTAssertEqual(try fs.readString("a/b/hello.txt"), "one\r\ntwo\r\n")
        let md = try fs.metadata("a/b/hello.txt")
        XCTAssertTrue(md.isFile && !md.isDir && md.len == UInt64(crlf.count))
        XCTAssertTrue(fs.exists("a/b/hello.txt"))

        // A shorter overwrite replaces exactly.
        try fs.writeAtomic("a/b/hello.txt", Array("x".utf8))
        XCTAssertEqual(try fs.read("a/b/hello.txt"), Array("x".utf8))

        // Permissions survive an atomic save.
        var expected = Array("x".utf8)
        if setMode("a/b/hello.txt", 0o600) {
            try fs.writeAtomic("a/b/hello.txt", Array("yz".utf8))
            expected = Array("yz".utf8)
            let md = try fs.metadata("a/b/hello.txt")
            XCTAssertEqual(md.permissions & 0o777, 0o600)
        }

        // A read-only file refuses the save and keeps its bytes.
        if setMode("a/b/hello.txt", 0o444) {
            XCTAssertEqual(
                errKind(try fs.writeAtomic("a/b/hello.txt", Array("clobber".utf8))),
                .permissionDenied)
            XCTAssertEqual(try fs.read("a/b/hello.txt"), expected)
            XCTAssertTrue(setMode("a/b/hello.txt", 0o644))
        }

        // Binary data round-trips; invalid UTF-8 is InvalidData for readString.
        let allBytes = Array(UInt8(0)...UInt8(255))
        try fs.writeAtomic("a/b/bin.dat", allBytes)
        XCTAssertEqual(try fs.read("a/b/bin.dat"), allBytes)
        XCTAssertEqual(errKind(try fs.readString("a/b/bin.dat")), .invalidData)

        // Directory listings are sorted and kind-correct.
        XCTAssertEqual(try entryNames(fs, "a/b"), ["bin.dat", "hello.txt"])
        XCTAssertEqual(try entryNames(fs, "."), ["a"])
        XCTAssertEqual(errKind(try fs.readDir("missing")), .notFound)
        XCTAssertEqual(errKind(try fs.readDir("a/b/hello.txt")), .notADirectory)
        XCTAssertEqual(errKind(try fs.read("a/b")), .isDirectory)

        // Rename carries content and frees the source.
        try fs.rename("a/b/hello.txt", "a/b/renamed.txt")
        XCTAssertEqual(errKind(try fs.read("a/b/hello.txt")), .notFound)
        XCTAssertEqual(try fs.read("a/b/renamed.txt"), expected)

        // Rename onto an existing file replaces it.
        try fs.writeAtomic("a/b/other.txt", Array("other-data".utf8))
        try fs.rename("a/b/renamed.txt", "a/b/other.txt")
        XCTAssertEqual(try fs.read("a/b/other.txt"), expected)
        XCTAssertEqual(errKind(try fs.rename("a/b/nope.txt", "a/b/x.txt")), .notFound)

        // Rename onto the wrong kind fails.
        try fs.createDirAll("a/renamedir")
        XCTAssertEqual(errKind(try fs.rename("a/b/other.txt", "a/renamedir")), .isDirectory)
        XCTAssertEqual(errKind(try fs.rename("a/renamedir", "a/b/other.txt")), .notADirectory)

        // Writing over a directory fails and leaves it intact.
        try fs.createDirAll("d")
        XCTAssertEqual(errKind(try fs.writeAtomic("d", Array("x".utf8))), .isDirectory)
        XCTAssertTrue(try entryNames(fs, "d").isEmpty)

        // Remove: file yes, empty dir yes, non-empty dir no, root no.
        try fs.remove("a/file.txt")
        XCTAssertEqual(errKind(try fs.remove("a/file.txt")), .notFound)
        XCTAssertEqual(errKind(try fs.remove("a")), .directoryNotEmpty)
        XCTAssertEqual(errKind(try fs.remove(".")), .invalidPath)
        try fs.remove("d")

        // Root escapes are rejected; internal `..` is fine.
        XCTAssertEqual(errKind(try fs.writeAtomic("../escape.txt", Array("x".utf8))), .outsideRoot)
        XCTAssertEqual(errKind(try fs.metadata("../../etc/passwd")), .outsideRoot)
        try fs.createDirAll("x/../y")
        XCTAssertTrue(try fs.metadata("y").isDir)

        // Watching reports create / modify / remove / rename.
        try fs.createDirAll("watched")
        let stream = try fs.watch("watched")
        defer { stream.close() }
        try fs.writeAtomic("watched/one.txt", Array("1".utf8))
        var event = waitEvent(stream)
        XCTAssertEqual(event?.kind, .created)
        XCTAssertEqual((event?.path as NSString?)?.lastPathComponent, "one.txt")

        try fs.writeAtomic("watched/one.txt", Array("22".utf8))
        event = waitEvent(stream)
        XCTAssertEqual(event?.kind, .modified)
        XCTAssertEqual((event?.path as NSString?)?.lastPathComponent, "one.txt")

        try fs.createDirAll("watched/sub")
        event = waitEvent(stream)
        XCTAssertEqual(event?.kind, .created)
        XCTAssertEqual((event?.path as NSString?)?.lastPathComponent, "sub")

        try fs.remove("watched/one.txt")
        event = waitEvent(stream)
        XCTAssertEqual(event?.kind, .removed)
        XCTAssertEqual((event?.path as NSString?)?.lastPathComponent, "one.txt")

        try fs.rename("watched/sub", "watched/sub2")
        let first = waitEvent(stream)
        let second = waitEvent(stream)
        let names = [
            (first?.path as NSString?)?.lastPathComponent ?? "",
            (second?.path as NSString?)?.lastPathComponent ?? "",
        ].sorted()
        XCTAssertEqual(names, ["sub", "sub2"])
        let kinds = [first?.kind, second?.kind].sorted { rank($0) < rank($1) }
        XCTAssertEqual(kinds, [.created, .removed])
    }

    private func rank(_ kind: WatchEventKind?) -> Int {
        switch kind {
        case .created: return 0
        case .modified: return 1
        case .removed: return 2
        case nil: return 3
        }
    }

    // core/crates/project/src/fs.rs::fakefs_passes_suite
    func testFakeFsPassesSuite() throws {
        let fs = FakeFs()
        try runSuite(fs) { path, mode in
            do {
                try fs.setMode(path, mode)
                return true
            } catch { return false }
        }
    }

    // core/crates/project/src/fs.rs::localfs_passes_suite
    func testLocalFsPassesSuite() throws {
        let temp = try makeTempDir("suite")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        try runSuite(fs) { path, mode in
            let resolved = try? fs.resolve(path)
            guard let resolved else { return false }
            return chmod(resolved, mode_t(mode)) == 0
        }
    }

    // core/crates/project/src/fs.rs::localfs_absolute_paths_must_stay_under_root
    func testLocalFsAbsolutePathsMustStayUnderRoot() throws {
        let temp = try makeTempDir("abs")
        let outside = try makeTempDir("outside")
        defer {
            try? FileManager.default.removeItem(atPath: temp)
            try? FileManager.default.removeItem(atPath: outside)
        }
        let fs = try LocalFs(root: temp)
        let inside = temp + "/abs.txt"
        try fs.writeAtomic(inside, Array("abs".utf8))
        XCTAssertEqual(try fs.read("abs.txt"), Array("abs".utf8))

        let outsideFile = outside + "/secret.txt"
        try Data("secret".utf8).write(to: URL(fileURLWithPath: outsideFile))
        XCTAssertEqual(errKind(try fs.read(outsideFile)), .outsideRoot)
        XCTAssertEqual(errKind(try fs.metadata("/etc")), .outsideRoot)
        XCTAssertThrowsError(try LocalFs(root: outsideFile)) { e in
            XCTAssertEqual((e as? FsError)?.kind, .notADirectory)
        }
    }

    // core/crates/project/src/fs.rs::localfs_absolute_paths_under_symlinked_root_alias
    func testLocalFsAbsolutePathsUnderSymlinkedRootAlias() throws {
        let temp = try makeTempDir("root")
        let holder = try makeTempDir("holder")
        defer {
            try? FileManager.default.removeItem(atPath: temp)
            try? FileManager.default.removeItem(atPath: holder)
        }
        let alias = holder + "/root-alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: temp)
        let fs = try LocalFs(root: temp)
        let aliased = alias + "/abs.txt"
        try fs.writeAtomic(aliased, Array("via-alias".utf8))
        XCTAssertEqual(try fs.read("abs.txt"), Array("via-alias".utf8))
        XCTAssertEqual(try fs.read(aliased), Array("via-alias".utf8))

        try fs.createDirAll("sub")
        let deep = alias + "/sub/deep.txt"
        try fs.writeAtomic(deep, Array("deep".utf8))
        XCTAssertEqual(try fs.read("sub/deep.txt"), Array("deep".utf8))
        XCTAssertEqual(errKind(try fs.read(alias + "/../escape.txt")), .outsideRoot)
    }

    // core/crates/project/src/fs.rs::localfs_symlink_escape_is_rejected
    func testLocalFsSymlinkEscapeRejected() throws {
        let temp = try makeTempDir("sym")
        let outside = try makeTempDir("sym-out")
        defer {
            try? FileManager.default.removeItem(atPath: temp)
            try? FileManager.default.removeItem(atPath: outside)
        }
        let secret = outside + "/secret.txt"
        try Data("secret".utf8).write(to: URL(fileURLWithPath: secret))
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/link.txt", withDestinationPath: secret)
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/linkdir", withDestinationPath: outside)
        let fs = try LocalFs(root: temp)
        XCTAssertEqual(errKind(try fs.read("link.txt")), .outsideRoot)
        XCTAssertEqual(errKind(try fs.read("linkdir/secret.txt")), .outsideRoot)
        XCTAssertEqual(errKind(try fs.writeAtomic("link.txt", Array("pwned".utf8))), .outsideRoot)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: secret)), Data("secret".utf8))
    }

    // core/crates/project/src/fs.rs::localfs_dotdot_after_symlink_uses_os_semantics
    func testLocalFsDotDotAfterSymlinkUsesOSSemantics() throws {
        let temp = try makeTempDir("dotdot")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        try fs.createDirAll("sub")
        try fs.createDirAll("outside")
        try Data("ROOT-SECRET".utf8).write(to: URL(fileURLWithPath: temp + "/secret.txt"))
        try Data("SUB-SECRET".utf8).write(to: URL(fileURLWithPath: temp + "/sub/secret.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/sub/linkout",
            withDestinationPath: temp + "/outside")
        XCTAssertEqual(try fs.read("sub/linkout/../secret.txt"), Array("ROOT-SECRET".utf8))
        try fs.writeAtomic("sub/linkout/../written.txt", Array("w".utf8))
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: temp + "/written.txt")), Data("w".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp + "/sub/written.txt"))
    }

    // core/crates/project/src/fs.rs::localfs_dotdot_after_escaping_symlink_is_outside_root
    func testLocalFsDotDotAfterEscapingSymlinkOutsideRoot() throws {
        let temp = try makeTempDir("dotdot-escape")
        let outside = try makeTempDir("dotdot-out")
        defer {
            try? FileManager.default.removeItem(atPath: temp)
            try? FileManager.default.removeItem(atPath: outside)
        }
        let fs = try LocalFs(root: temp)
        try fs.createDirAll("sub")
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/sub/linkout", withDestinationPath: outside)
        XCTAssertEqual(errKind(try fs.read("sub/linkout/../secret.txt")), .outsideRoot)
        XCTAssertEqual(
            errKind(try fs.writeAtomic("sub/linkout/../secret.txt", Array("x".utf8))), .outsideRoot)
    }

    // core/crates/project/src/fs.rs::localfs_dotdot_after_dangling_symlink_is_not_found
    func testLocalFsDotDotAfterDanglingSymlinkNotFound() throws {
        let temp = try makeTempDir("dangling")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        try Data("ROOT-SECRET".utf8).write(to: URL(fileURLWithPath: temp + "/secret.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/link", withDestinationPath: "missing-target")
        XCTAssertEqual(errKind(try fs.read("link/../secret.txt")), .notFound)
        XCTAssertEqual(errKind(try fs.metadata("link/../secret.txt")), .notFound)
        XCTAssertEqual(
            errKind(try fs.writeAtomic("link/../evil.txt", Array("pwned".utf8))), .notFound)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp + "/evil.txt"))
        XCTAssertEqual(errKind(try fs.createDirAll("link/../newdir")), .notFound)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp + "/newdir"))
        XCTAssertEqual(
            errKind(try fs.writeAtomic("link/written.txt", Array("pwned".utf8))), .notFound)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp + "/written.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp + "/missing-target"))
        XCTAssertEqual(errKind(try fs.remove("link/../secret.txt")), .notFound)
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: temp + "/secret.txt")),
            Data("ROOT-SECRET".utf8))

        XCTAssertEqual(errKind(try fs.writeAtomic("link", Array("data".utf8))), .invalidPath)
        var st = stat()
        XCTAssertEqual(lstat(temp + "/link", &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK)
        try fs.remove("link")
        XCTAssertNotEqual(lstat(temp + "/link", &st), 0)
    }

    // core/crates/project/src/fs.rs::localfs_save_long_filename_at_name_max
    func testLocalFsSaveLongFilenameAtNameMax() throws {
        let temp = try makeTempDir("longname")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        let name = String(repeating: "a", count: 251) + ".txt"
        XCTAssertEqual(name.utf8.count, 255)
        try fs.writeAtomic(name, Array("data".utf8))
        XCTAssertEqual(try fs.read(name), Array("data".utf8))
        try fs.writeAtomic(name, Array("x".utf8))
        XCTAssertEqual(try fs.read(name), Array("x".utf8))
        XCTAssertEqual(try entryNames(fs, "."), [name])
    }

    // core/crates/project/src/fs.rs::localfs_read_fifo_refuses_promptly_and_preserves_it
    func testLocalFsReadFifoRefusesAndPreservesIt() throws {
        let temp = try makeTempDir("fifo-read")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        let fifo = temp + "/pipe"
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/pipelink", withDestinationPath: "pipe")
        XCTAssertEqual(errKind(try fs.read("pipe")), .invalidPath)
        XCTAssertEqual(errKind(try fs.read("pipelink")), .invalidPath)
        var st = stat()
        XCTAssertEqual(lstat(fifo, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFIFO)
        XCTAssertEqual(errKind(try fs.read(".")), .isDirectory)
        XCTAssertEqual(errKind(try fs.read("missing.txt")), .notFound)
    }

    // core/crates/project/src/fs.rs::localfs_save_to_fifo_refuses_and_preserves_it
    func testLocalFsSaveToFifoRefusesAndPreservesIt() throws {
        let temp = try makeTempDir("fifo-save")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        let fifo = temp + "/pipe"
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        XCTAssertEqual(errKind(try fs.writeAtomic("pipe", Array("data".utf8))), .invalidPath)
        var st = stat()
        XCTAssertEqual(lstat(fifo, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFIFO)
        XCTAssertEqual(try entryNames(fs, "."), ["pipe"])
    }

    // core/crates/project/src/fs.rs::localfs_save_dangling_symlink_refuses_and_preserves_link
    func testLocalFsSaveDanglingSymlinkRefusesAndPreservesLink() throws {
        let temp = try makeTempDir("dangling-save")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/link.txt",
            withDestinationPath: "missing-target.txt")
        XCTAssertEqual(errKind(try fs.writeAtomic("link.txt", Array("data".utf8))), .invalidPath)
        var st = stat()
        XCTAssertEqual(lstat(temp + "/link.txt", &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp + "/missing-target.txt"))
        XCTAssertEqual(try entryNames(fs, "."), ["link.txt"])
    }

    // core/crates/project/src/fs.rs::localfs_namespace_ops_exact_after_dir_sync
    func testLocalFsNamespaceOpsExact() throws {
        let temp = try makeTempDir("namespace")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        try fs.createDirAll("a/b/c")
        try fs.createDirAll("a/b/c")
        var isDir: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: temp + "/a/b/c", isDirectory: &isDir)
                && isDir.boolValue)
        try fs.writeAtomic("a/b/f.txt", Array("data".utf8))
        try fs.rename("a/b/f.txt", "a/moved.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp + "/a/b/f.txt"))
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: temp + "/a/moved.txt")), Data("data".utf8))
        try fs.remove("a/moved.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp + "/a/moved.txt"))
        try fs.remove("a/b/c")
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp + "/a/b/c"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp + "/a/b"))
    }

    // core/crates/project/src/fs.rs::localfs_remove_and_rename_act_on_symlink_itself
    func testLocalFsRemoveAndRenameActOnSymlinkItself() throws {
        let temp = try makeTempDir("symlink-ops")
        let outside = try makeTempDir("symlink-out")
        defer {
            try? FileManager.default.removeItem(atPath: temp)
            try? FileManager.default.removeItem(atPath: outside)
        }
        let fs = try LocalFs(root: temp)
        try Data("real".utf8).write(to: URL(fileURLWithPath: temp + "/real.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/link.txt", withDestinationPath: temp + "/real.txt")
        try FileManager.default.createDirectory(
            atPath: temp + "/realdir", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/linkdir", withDestinationPath: temp + "/realdir")
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/dangling.txt", withDestinationPath: "missing.txt")

        try fs.rename("link.txt", "moved.txt")
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: temp + "/real.txt")), Data("real".utf8))
        var st = stat()
        XCTAssertEqual(lstat(temp + "/moved.txt", &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK)
        XCTAssertNotEqual(lstat(temp + "/link.txt", &st), 0)

        try Data("src-data".utf8).write(to: URL(fileURLWithPath: temp + "/src.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/dest.txt", withDestinationPath: temp + "/real.txt")
        try fs.rename("src.txt", "dest.txt")
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: temp + "/real.txt")), Data("real".utf8))
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: temp + "/dest.txt")), Data("src-data".utf8))
        XCTAssertEqual(lstat(temp + "/dest.txt", &st), 0)
        XCTAssertNotEqual(st.st_mode & S_IFMT, S_IFLNK)

        try fs.remove("linkdir")
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp + "/realdir"))
        XCTAssertNotEqual(lstat(temp + "/linkdir", &st), 0)
        try fs.remove("dangling.txt")
        XCTAssertNotEqual(lstat(temp + "/dangling.txt", &st), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp + "/missing.txt"))

        try FileManager.default.createSymbolicLink(
            atPath: temp + "/self.txt", withDestinationPath: "missing.txt")
        try fs.rename("self.txt", "self.txt")
        XCTAssertEqual(lstat(temp + "/self.txt", &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK)

        try Data("secret".utf8).write(to: URL(fileURLWithPath: outside + "/secret.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/outlink.txt",
            withDestinationPath: outside + "/secret.txt")
        try fs.remove("outlink.txt")
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: outside + "/secret.txt")), Data("secret".utf8)
        )
        XCTAssertNotEqual(lstat(temp + "/outlink.txt", &st), 0)
    }

    // core/crates/project/src/fs.rs::localfs_atomic_save_leaves_no_temp_files
    func testLocalFsAtomicSaveLeavesNoTempFiles() throws {
        let temp = try makeTempDir("notemp")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        try fs.writeAtomic("f.txt", Array("data".utf8))
        try fs.createDirAll("dir")
        XCTAssertThrowsError(try fs.writeAtomic("dir", Array("x".utf8)))
        let names = try entryNames(fs, ".")
        XCTAssertFalse(names.contains { $0.hasPrefix(".kestrel-tmp-") }, "temp leftovers: \(names)")
    }

    // core/crates/project/src/fs.rs::localfs_permissions_survive_atomic_save
    func testLocalFsPermissionsSurviveAtomicSave() throws {
        let temp = try makeTempDir("perms")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        try fs.writeAtomic("script.sh", Array("#!/bin/sh\n".utf8))
        chmod(try fs.resolve("script.sh"), 0o750)
        try fs.writeAtomic("script.sh", Array("#!/bin/sh\nexit 0\n".utf8))
        XCTAssertEqual(try fs.metadata("script.sh").permissions & 0o777, 0o750)
    }

    // core/crates/project/src/fs.rs::localfs_watch_never_reports_atomic_temp_files
    func testLocalFsWatchNeverReportsAtomicTempFiles() throws {
        let temp = try makeTempDir("watch-temp")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        let stream = try fs.watch(".")
        defer { stream.close() }
        for i in 0..<20 {
            try fs.writeAtomic("target.txt", Array(repeating: UInt8(i), count: 64))
            let event = waitEvent(stream)
            XCTAssertEqual(event.map { ($0.path as NSString).lastPathComponent }, "target.txt")
            XCTAssertEqual(event?.kind, i == 0 ? .created : .modified)
        }
    }

    // core/crates/project/src/fs.rs::localfs_save_skips_stale_temp_from_crashed_process
    func testLocalFsSaveSkipsStaleTempFromCrashedProcess() throws {
        let temp = try makeTempDir("stale-temp")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        try fs.writeAtomic("f.txt", Array("old".utf8))
        let next = LocalFs.tempCounterValue()
        var planted: [String] = []
        for c in next..<(next + 8) {
            let name = ".kestrel-tmp-\(getpid())-\(c)-f.txt"
            try Data("stale".utf8).write(to: URL(fileURLWithPath: temp + "/" + name))
            planted.append(name)
        }
        try fs.writeAtomic("f.txt", Array("new content".utf8))
        XCTAssertEqual(try fs.read("f.txt"), Array("new content".utf8))
        for name in planted {
            XCTAssertEqual(
                try Data(contentsOf: URL(fileURLWithPath: temp + "/" + name)), Data("stale".utf8),
                "stale temp \(name) must be left untouched")
        }
    }

    // core/crates/project/src/fs.rs::localfs_write_atomic_sweeps_stale_foreign_temps_in_parent_only
    func testLocalFsWriteAtomicSweepsStaleForeignTemps() throws {
        let temp = try makeTempDir("sweep-temp")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        let ownPid = getpid()
        let foreignPid = ownPid &+ 123_456
        XCTAssertNotEqual(foreignPid, ownPid)
        let old = Date(timeIntervalSinceNow: -3600)
        func backdatePath(_ path: String) throws {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
        }
        func make(_ name: String, _ data: String, backdateIt: Bool) throws -> String {
            let path = temp + "/" + name
            try Data(data.utf8).write(to: URL(fileURLWithPath: path))
            if backdateIt { try backdatePath(path) }
            return path
        }
        let stale = try make(
            ".kestrel-tmp-\(foreignPid)-0-f.txt", "crash leftover", backdateIt: true)
        let fresh = try make(".kestrel-tmp-\(foreignPid)-1-f.txt", "in flight", backdateIt: false)
        let ownStale = try make(".kestrel-tmp-\(ownPid)-0-f.txt", "own stale", backdateIt: true)
        let noCounter = try make(".kestrel-tmp-\(foreignPid)-f.txt", "not a temp", backdateIt: true)
        let badPid = try make(".kestrel-tmp-abc-0-f.txt", "not a temp", backdateIt: true)
        let keep = try make("keep.txt", "keep me", backdateIt: true)
        try fs.createDirAll("sub")
        let elsewhere = temp + "/sub/.kestrel-tmp-\(foreignPid)-0-g.txt"
        try Data("other dir".utf8).write(to: URL(fileURLWithPath: elsewhere))
        try backdatePath(elsewhere)

        try fs.writeAtomic("f.txt", Array("saved".utf8))
        XCTAssertEqual(try fs.read("f.txt"), Array("saved".utf8))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: stale), "stale foreign temp must be swept")
        for kept in [fresh, ownStale, noCounter, badPid, keep, elsewhere] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept), "\(kept) must be kept")
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: ownStale)), Data("own stale".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: keep)), Data("keep me".utf8))
    }

    // core/crates/project/src/fs.rs::localfs_large_file_roundtrip
    func testLocalFsLargeFileRoundtrip() throws {
        let temp = try makeTempDir("large")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        let data: [UInt8] = (0..<(1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31 % 251) }
        try fs.writeAtomic("big.bin", data)
        XCTAssertEqual(try fs.read("big.bin"), data)
        XCTAssertEqual(try fs.metadata("big.bin").len, UInt64(data.count))
    }

    // core/crates/project/src/fs.rs::fakefs_is_deterministic
    func testFakeFsIsDeterministic() throws {
        func drive(_ fs: FakeFs) throws -> FsMetadata {
            try fs.createDirAll("a/b")
            try fs.writeAtomic("a/b/f.txt", Array("one".utf8))
            try fs.writeAtomic("a/b/f.txt", Array("two!".utf8))
            try fs.rename("a/b/f.txt", "a/b/g.txt")
            return try fs.metadata("a/b/g.txt")
        }
        XCTAssertEqual(try drive(FakeFs()), try drive(FakeFs()))
    }

    // core/crates/project/src/fs.rs::fakefs_watch_try_next_and_unregistration
    func testFakeFsWatchUnrelatedAndUnregistration() throws {
        let fs = FakeFs()
        try fs.createDirAll("sub")
        let stream = try fs.watch("sub")
        XCTAssertNil(stream.tryNext())
        try fs.writeAtomic("unrelated.txt", Array("x".utf8))
        XCTAssertNil(stream.tryNext())
        try fs.writeAtomic("sub/f.txt", Array("x".utf8))
        let event = stream.tryNext()
        XCTAssertEqual(event?.kind, .created)
        XCTAssertEqual((event?.path as NSString?)?.lastPathComponent, "f.txt")
        XCTAssertEqual(stream.tryNext(), nil)
        stream.close()
        try fs.writeAtomic("sub/g.txt", Array("y".utf8))
        XCTAssertNil(stream.tryNext())
    }

    // core/crates/project/src/fs.rs::diff_snapshots_relative_keys_and_created_only_for_absent
    func testWatchDiffRelativeKeysAndCreatedOnlyForAbsent() throws {
        let temp = try makeTempDir("diff")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: temp)
        try fs.createDirAll("sub")
        try fs.writeAtomic("a.txt", Array("1".utf8))
        let stream = try fs.watch(".")
        defer { stream.close() }
        try fs.writeAtomic("a.txt", Array("22".utf8))
        try fs.createDirAll("sub/newdir")
        var events: [WatchEvent] = []
        let deadline = Date().addingTimeInterval(3)
        while events.count < 2 && Date() < deadline {
            if let event = stream.tryNext() { events.append(event) } else { usleep(5_000) }
        }
        if events.count < 2, let event = waitEvent(stream) { events.append(event) }
        let byName = Dictionary(
            uniqueKeysWithValues: events.map { (($0.path as NSString).lastPathComponent, $0) })
        XCTAssertEqual(byName["a.txt"]?.kind, .modified)
        XCTAssertEqual(byName["a.txt"]?.path, try fs.resolve("a.txt"))
        XCTAssertEqual(byName["newdir"]?.kind, .created)
        XCTAssertEqual(byName["newdir"]?.path, try fs.resolve("sub/newdir"))

        let fileStream = try fs.watch("a.txt")
        defer { fileStream.close() }
        try fs.writeAtomic("a.txt", Array("33".utf8))
        let rootEvent = waitEvent(fileStream)
        XCTAssertEqual(rootEvent?.kind, .modified)
        XCTAssertEqual(rootEvent?.path, try fs.resolve("a.txt"))
    }

    // core/crates/project/src/fs.rs::detect_line_ending_kinds
    func testDetectLineEndingKinds() {
        XCTAssertEqual(detectLineEnding([]), .none)
        XCTAssertEqual(detectLineEnding(Array("no newlines".utf8)), .none)
        XCTAssertEqual(detectLineEnding(Array("a\nb\n".utf8)), .lf)
        XCTAssertEqual(detectLineEnding(Array("a\r\nb\r\n".utf8)), .crlf)
        XCTAssertEqual(detectLineEnding(Array("a\rb\r".utf8)), .cr)
        XCTAssertEqual(detectLineEnding(Array("a\nb\r\n".utf8)), .mixed)
        XCTAssertEqual(detectLineEnding(Array("a\rb\n".utf8)), .mixed)
        XCTAssertEqual(detectLineEnding(Array("a\r".utf8)), .cr)
        XCTAssertEqual(detectLineEnding(Array("\r\n".utf8)), .crlf)
    }

    // core/crates/project/src/fs.rs::convert_line_endings_cases
    func testConvertLineEndingsCases() {
        let input = Array("a\r\nb\nc\rd".utf8)
        XCTAssertEqual(convertLineEndings(input, target: .lf), Array("a\nb\nc\nd".utf8))
        XCTAssertEqual(convertLineEndings(input, target: .crlf), Array("a\r\nb\r\nc\r\nd".utf8))
        XCTAssertEqual(convertLineEndings(Array("a\nb".utf8), target: .cr), Array("a\rb".utf8))
        XCTAssertEqual(
            convertLineEndings(Array("a\r\nb".utf8), target: .mixed), Array("a\r\nb".utf8))
        XCTAssertEqual(
            convertLineEndings(Array("a\r\nb".utf8), target: .none), Array("a\r\nb".utf8))
        XCTAssertEqual(convertLineEndings([], target: .lf), [])
    }

    // core/crates/project/src/fs.rs::crlf_detection_roundtrips_through_convert
    func testCrlfDetectionRoundtripsThroughConvert() {
        let data = Array("one\r\ntwo\r\nthree\r\n".utf8)
        XCTAssertEqual(detectLineEnding(data), .crlf)
        let lf = convertLineEndings(data, target: .lf)
        XCTAssertEqual(detectLineEnding(lf), .lf)
        XCTAssertEqual(convertLineEndings(lf, target: .crlf), data)
    }

    // core/crates/project/src/fs.rs::fs_error_maps_io_kinds_and_displays_path
    func testFsErrorMapsKindsAndDisplaysPath() {
        let outside = FsError(kind: .outsideRoot, path: "a/../..", message: "escapes")
        XCTAssertEqual(outside.kind, .outsideRoot)
        XCTAssertEqual(outside.path, "a/../..")
        XCTAssertTrue(outside.description.contains("escapes"))
        let notFound = FsError(kind: .notFound, message: "missing")
        XCTAssertEqual(notFound.kind, .notFound)
        XCTAssertNil(notFound.path)
    }

    // core/crates/project/src/fs.rs::trait_is_dyn_safe
    func testTraitIsDynSafe() {
        let boxed: any Fs = FakeFs()
        XCTAssertFalse(boxed.exists("anything"))
    }

    // core/crates/project/src/fs.rs::convert_line_endings_invariants
    func testConvertLineEndingsInvariantsProperty() {
        func strip(_ data: [UInt8]) -> [UInt8] { data.filter { $0 != 0x0D && $0 != 0x0A } }
        let harness = PropertyHarness(seed: 0xC0FFEE, runs: 128)
        let targets: [FsLineEnding] = [.lf, .crlf, .cr]
        harness.check(
            { rng in
                let len = rng.nextInt(upperBound: 256)
                let data = (0..<len).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
                return (data, targets[rng.nextInt(upperBound: targets.count)])
            },
            { (data, target) in
                let once = convertLineEndings(data, target: target)
                let twice = convertLineEndings(once, target: target)
                XCTAssertEqual(once, twice)
                XCTAssertEqual(strip(data), strip(once))
                if detectLineEnding(data) != .none {
                    XCTAssertEqual(detectLineEnding(once), target)
                }
            })
    }

    // core/crates/project/src/fs.rs::detect_and_convert_are_total
    func testDetectAndConvertAreTotalProperty() {
        func strip(_ data: [UInt8]) -> [UInt8] { data.filter { $0 != 0x0D && $0 != 0x0A } }
        let harness = PropertyHarness(seed: 0xBADF00D, runs: 128)
        harness.check(
            { rng in
                let len = rng.nextInt(upperBound: 256)
                return (0..<len).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
            },
            { data in
                let detected = detectLineEnding(data)
                XCTAssertEqual(detected, detectLineEnding(data))
                for target in [FsLineEnding.lf, .crlf, .cr] {
                    let converted = convertLineEndings(data, target: target)
                    XCTAssertEqual(strip(data), strip(converted))
                }
                XCTAssertEqual(convertLineEndings(data, target: .mixed), data)
            })
    }

    // core/crates/project/src/fs.rs::fakefs_matches_flat_file_model
    func testFakeFsMatchesFlatFileModelProperty() throws {
        let harness = PropertyHarness(seed: 0xF1A7, runs: 32)
        try harness.check(
            { rng in
                let count = rng.nextInt(upperBound: 25)
                return (0..<count).map { _ in
                    (
                        UInt8(rng.nextInt(upperBound: 3)),
                        (0..<rng.nextInt(upperBound: 33)).map { _ in
                            UInt8(truncatingIfNeeded: rng.next())
                        },
                        rng.bool()
                    )
                }
            },
            { ops in
                let fs = FakeFs()
                var model: [String: [UInt8]] = [:]
                for (idx, bytes, remove) in ops {
                    let name = "f\(idx).txt"
                    if remove {
                        let wasPresent = model.removeValue(forKey: name) != nil
                        do {
                            try fs.remove(name)
                            XCTAssertTrue(wasPresent)
                        } catch let e as FsError {
                            XCTAssertFalse(wasPresent)
                            XCTAssertEqual(e.kind, .notFound)
                        }
                    } else {
                        try fs.writeAtomic(name, bytes)
                        model[name] = bytes
                    }
                    if let expected = model[name] {
                        XCTAssertEqual(try? fs.read(name), expected)
                    } else {
                        XCTAssertEqual(errKind(try fs.read(name)), .notFound)
                    }
                }
                let listed = try fs.readDir(".").map { $0.name }
                XCTAssertEqual(listed, model.keys.sorted())
            })
    }
}
