// Port of pure tests from core/crates/remote/src/fs.rs: root confinement
// with symlink-aware component walking, UTF-8 read-slice boundaries, watch
// event translation, error mapping and client lexical confinement.
// Daemon filesystem mutation/watch/search handlers are deferred to the
// daemon fs slice.
import XCTest
import KestrelProject
import KestrelRemoteProto
import KestrelTestSupport
@testable import KestrelRemote

final class FsPureTests: XCTestCase {
    private func resolver(_ root: TempRoot) -> DaemonFsResolver {
        try! DaemonFsResolver(roots: [root.path])
    }

    // core/crates/remote/src/fs.rs::resolve_accepts_paths_inside_the_root
    func testResolveAcceptsPathsInsideTheRoot() throws {
        let root = TempRoot(label: "fs-accept")
        root.write("src/main.rs", "fn main() {}\n")
        let fs = resolver(root)
        let base = root.path
        XCTAssertNoThrow(try fs.resolve("\(base)/src/main.rs"))
        XCTAssertNoThrow(try fs.resolve("\(base)/src/../src/main.rs"))
        XCTAssertNoThrow(try fs.resolve("\(base)/new/file.rs"))
        XCTAssertNoThrow(try fs.resolve(base))
        XCTAssertNoThrow(try fs.resolve("src/main.rs"))
        XCTAssertNoThrow(try fs.resolve("./src/main.rs"))
    }

    // core/crates/remote/src/fs.rs::resolve_rejects_escapes_and_sibling_prefixes
    func testResolveRejectsEscapesAndSiblingPrefixes() {
        let root = TempRoot(label: "fs-escape")
        let fs = resolver(root)
        let base = root.path
        let raws = [
            "\(base)-evil/main.rs",
            "\(base)/../outside.rs",
            "/etc/passwd",
            "../outside.rs",
            "src/../../outside.rs",
            "",
        ]
        for raw in raws {
            XCTAssertThrowsError(try fs.resolve(raw), "\(raw) resolved unexpectedly") { error in
                guard let fsError = error as? DaemonFsError else {
                    XCTFail("unexpected error \(error)")
                    return
                }
                XCTAssertTrue(
                    fsError.code == .forbidden || fsError.code == .invalidInput,
                    "\(raw) failed with \(fsError.code)")
            }
        }
    }

    // core/crates/remote/src/fs.rs::resolve_rejects_symlink_escapes_but_allows_alias_prefixes
    func testResolveRejectsSymlinkEscapesButAllowsAliasPrefixes() throws {
        let root = TempRoot(label: "fs-symlink")
        let outside = TempRoot(label: "fs-outside")
        outside.write("secret.txt", "secret\n")
        root.write("real/file.txt", "hi\n")
        root.symlink(outside.join("secret.txt"), at: "escape.txt")
        root.symlink(outside.path, at: "escape-dir")
        root.symlink(root.join("real"), at: "alias")

        let fs = resolver(root)
        let base = root.path
        XCTAssertThrowsError(try fs.resolve("\(base)/escape.txt")) { error in
            guard let fsError = error as? DaemonFsError else {
                XCTFail("unexpected error \(error)")
                return
            }
            XCTAssertEqual(fsError.code, .forbidden)
            XCTAssertTrue(fsError.message.contains("symlink"), fsError.message)
        }
        XCTAssertThrowsError(try fs.resolve("\(base)/escape-dir/secret.txt")) { error in
            XCTAssertEqual((error as? DaemonFsError)?.code, .forbidden)
        }
        XCTAssertEqual(
            try fs.resolve("\(base)/alias/file.txt"), root.join("alias/file.txt"))
    }

    // core/crates/remote/src/fs.rs::resolve_dotdot_after_symlink_uses_os_semantics
    func testResolveDotDotAfterSymlinkUsesOSSemantics() throws {
        let root = TempRoot(label: "fs-dotdot")
        root.write("secret.txt", "ROOT-SECRET")
        root.write("sub/secret.txt", "SUB-SECRET")
        root.write("outside/keep.txt", "keep")
        root.symlink(root.join("outside"), at: "sub/linkout")

        let fs = resolver(root)
        let base = root.path
        let resolved = try fs.resolve("\(base)/sub/linkout/../secret.txt")
        XCTAssertEqual(root.contents(relativeTo: resolved, base: root), "ROOT-SECRET")
        let relative = try fs.resolve("sub/linkout/../secret.txt")
        XCTAssertEqual(root.contents(relativeTo: relative, base: root), "ROOT-SECRET")
        let newFile = try fs.resolve("sub/linkout/../new.txt")
        XCTAssertEqual(newFile, fs.roots[0] + "/new.txt")

        let holder = TempRoot(label: "fs-holder")
        holder.write("inner/secret.txt", "HOLDER-SECRET")
        root.symlink(holder.join("inner"), at: "sub/escapelink")
        XCTAssertThrowsError(try fs.resolve("\(base)/sub/escapelink/../secret.txt")) { error in
            XCTAssertEqual((error as? DaemonFsError)?.code, .forbidden)
        }
        // The decoy was never served or touched.
        XCTAssertEqual(root.contents("sub/secret.txt"), Array("SUB-SECRET".utf8))
    }

    // core/crates/remote/src/fs.rs::resolve_curdir_after_symlink_keeps_walk_flags
    func testResolveCurdirAfterSymlinkKeepsWalkFlags() throws {
        let root = TempRoot(label: "fs-curdir")
        root.write("secret.txt", "ROOT-SECRET")
        root.write("sub/secret.txt", "SUB-SECRET")
        root.write("outside/keep.txt", "keep")
        root.write("sub/real.txt", "real")
        root.symlink(root.join("outside"), at: "sub/linkout")
        root.symlink(root.join("sub/real.txt"), at: "link.txt")

        let fs = resolver(root)
        let base = root.path
        let resolved = try fs.resolve("\(base)/sub/linkout/./../secret.txt")
        XCTAssertEqual(root.contents(relativeTo: resolved, base: root), "ROOT-SECRET")
        for spelling in [
            "\(base)/link.txt/./../secret.txt",
            "\(base)/link.txt/./child.txt",
        ] {
            XCTAssertThrowsError(try fs.resolve(spelling)) { error in
                XCTAssertEqual((error as? DaemonFsError)?.code, .notFound, spelling)
            }
        }
        XCTAssertThrowsError(try fs.resolve("link.txt/./../secret.txt")) { error in
            XCTAssertEqual((error as? DaemonFsError)?.code, .notFound)
        }
        XCTAssertEqual(root.contents("sub/secret.txt"), Array("SUB-SECRET".utf8))
    }

    // core/crates/remote/src/fs.rs::resolve_curdir_after_symlink_traversal_write_and_escape
    func testResolveCurdirAfterSymlinkTraversalWriteAndEscape() throws {
        let root = TempRoot(label: "fs-curdir2")
        root.write("secret.txt", "ROOT-SECRET")
        root.write("sub/secret.txt", "SUB-SECRET")
        root.write("outside/keep.txt", "keep")
        root.symlink(root.join("outside"), at: "sub/dirlink")

        let fs = resolver(root)
        let base = root.path
        let keep = try fs.resolve("\(base)/sub/dirlink/./keep.txt")
        XCTAssertEqual(root.contents(relativeTo: keep, base: root), "keep")

        let rootSecret = try fs.resolve("sub/dirlink/./../secret.txt")
        XCTAssertEqual(root.contents(relativeTo: rootSecret, base: root), "ROOT-SECRET")
        let newPath = try fs.resolve("sub/dirlink/./../new.txt")
        XCTAssertEqual(newPath, fs.roots[0] + "/new.txt")
        XCTAssertNotEqual(newPath, fs.roots[0] + "/sub/new.txt")

        let holder = TempRoot(label: "fs-holder2")
        holder.write("inner/secret.txt", "HOLDER-SECRET")
        root.symlink(holder.join("inner"), at: "sub/escapelink")
        XCTAssertThrowsError(try fs.resolve("\(base)/sub/escapelink/./../secret.txt")) {
            error in
            XCTAssertEqual((error as? DaemonFsError)?.code, .forbidden)
        }
        XCTAssertEqual(root.contents("sub/secret.txt"), Array("SUB-SECRET".utf8))

        root.write("sub/real.txt", "real")
        root.symlink(root.join("sub/real.txt"), at: "sub/link.txt")
        XCTAssertThrowsError(try fs.resolve("sub/link.txt/./child.txt")) { error in
            XCTAssertEqual((error as? DaemonFsError)?.code, .notFound)
        }
        XCTAssertThrowsError(try fs.resolve("sub/link.txt/./../evil.txt")) { error in
            XCTAssertEqual((error as? DaemonFsError)?.code, .notFound)
        }
    }

    // core/crates/remote/src/fs.rs::resolve_through_symlinked_file_refuses
    func testResolveThroughSymlinkedFileRefuses() throws {
        let root = TempRoot(label: "fs-filelink")
        root.write("secret.txt", "ROOT-SECRET")
        root.write("sub/real.txt", "real")
        root.symlink(root.join("sub/real.txt"), at: "link.txt")

        let fs = resolver(root)
        let base = root.path
        for spelling in [
            "\(base)/link.txt/../secret.txt",
            "\(base)/link.txt/child.txt",
        ] {
            XCTAssertThrowsError(try fs.resolve(spelling)) { error in
                XCTAssertEqual((error as? DaemonFsError)?.code, .notFound, spelling)
            }
        }
        XCTAssertThrowsError(try fs.resolve("link.txt/../secret.txt")) { error in
            XCTAssertEqual((error as? DaemonFsError)?.code, .notFound)
        }
        XCTAssertEqual(try fs.resolve("\(base)/link.txt"), root.join("link.txt"))
        // Client-side spelling reaches the daemon unnormalised and refuses.
        XCTAssertThrowsError(try fs.resolve("link.txt/../secret.txt"))
        XCTAssertEqual(root.contents("secret.txt"), Array("ROOT-SECRET".utf8))
    }

    // core/crates/remote/src/fs.rs::resolve_through_dangling_symlink_is_not_found
    func testResolveThroughDanglingSymlinkIsNotFound() throws {
        let root = TempRoot(label: "fs-dangling")
        root.write("secret.txt", "ROOT-SECRET")
        root.symlink("missing-target", at: "link")

        let fs = resolver(root)
        let base = root.path
        for raw in [
            "\(base)/link/../secret.txt",
            "\(base)/link/written.txt",
        ] {
            XCTAssertThrowsError(try fs.resolve(raw)) { error in
                guard let fsError = error as? DaemonFsError else {
                    XCTFail("unexpected error \(error)")
                    return
                }
                XCTAssertEqual(fsError.code, .notFound, "\(raw) (\(fsError.message))")
                XCTAssertTrue(fsError.message.contains("dangling"), "\(raw): \(fsError.message)")
            }
        }
        XCTAssertEqual(try fs.resolve("\(base)/link"), root.join("link"))
        XCTAssertThrowsError(try fs.resolve("link/../secret.txt")) { error in
            XCTAssertEqual((error as? DaemonFsError)?.code, .notFound)
        }
        XCTAssertThrowsError(try fs.resolve("link/written.txt")) { error in
            XCTAssertEqual((error as? DaemonFsError)?.code, .notFound)
        }
        XCTAssertEqual(root.contents("secret.txt"), Array("ROOT-SECRET".utf8))
    }

    // core/crates/remote/src/fs.rs::daemon_read_slice_edges_land_on_char_boundaries
    func testDaemonReadSliceEdgesLandOnCharBoundaries() throws {
        let bytes = Array("aaaébbb".utf8)
        let path = "/u.txt"
        let first = try daemonReadSlice(fileBytes: bytes, rawPath: path, offset: 0, maxBytes: 4)
        XCTAssertEqual(first.data, "aaa")
        XCTAssertFalse(first.eof)
        let second = try daemonReadSlice(fileBytes: bytes, rawPath: path, offset: 3, maxBytes: 2)
        XCTAssertEqual(second.data, "é")
        XCTAssertFalse(second.eof)
        let third = try daemonReadSlice(fileBytes: bytes, rawPath: path, offset: 4, maxBytes: 4)
        XCTAssertEqual(third.data, "bbb")
        XCTAssertTrue(third.eof)
        let eof = try daemonReadSlice(fileBytes: bytes, rawPath: path, offset: 8, maxBytes: 4)
        XCTAssertEqual(eof.data, "")
        XCTAssertTrue(eof.eof)
    }

    // core/crates/remote/src/fs.rs::daemon_read_serves_offset_slice_of_large_file
    func testDaemonReadServesOffsetSliceOfLargeFile() throws {
        var content: [UInt8] = []
        content.reserveCapacity(2 * 1024 * 1024)
        let digits = Array("0123456789".utf8)
        while content.count < 2 * 1024 * 1024 {
            content.append(contentsOf: digits)
        }
        let offset = 1024 * 1024 + 3
        let result = try daemonReadSlice(
            fileBytes: content, rawPath: "/big.txt", offset: UInt64(offset), maxBytes: 10)
        XCTAssertEqual(Array(result.data.utf8), Array(content[offset..<offset + 10]))
        XCTAssertFalse(result.eof)
    }

    // core/crates/remote/src/fs.rs::io_error_parts_v2_maps_kinds_precisely
    func testIoErrorPartsV2MapsKindsPrecisely() {
        XCTAssertEqual(ioErrorPartsV2(kind: .notFound, message: "m").code, .notFound)
        XCTAssertEqual(ioErrorPartsV2(kind: .permissionDenied, message: "m").code, .permissionDenied)
        XCTAssertEqual(ioErrorPartsV2(kind: .alreadyExists, message: "m").code, .alreadyExists)
        let isDir = ioErrorPartsV2(kind: .isADirectory, message: "m")
        XCTAssertEqual(isDir.code, .invalidInput)
        XCTAssertEqual(isDir.message, "path is a directory")
        let notDir = ioErrorPartsV2(kind: .notADirectory, message: "m")
        XCTAssertEqual(notDir.code, .invalidInput)
        XCTAssertEqual(notDir.message, "path is not a directory")
        let notEmpty = ioErrorPartsV2(kind: .directoryNotEmpty, message: "m")
        XCTAssertEqual(notEmpty.code, .invalidInput)
        XCTAssertEqual(notEmpty.message, "directory is not empty")
    }

    // core/crates/remote/src/fs.rs::notify_translation_maps_kinds_and_filters_noise
    func testNotifyTranslationMapsKindsAndFiltersNoise() {
        let watch = RemoteWatchPaths.same("/work/src")
        func event(_ kind: RawWatchEventKind, _ paths: [String], recursive: Bool = true) -> [Response] {
            translateWatchEvent(
                RawWatchEvent(kind: kind, paths: paths), id: 7,
                watchPaths: watch, recursive: recursive)
        }
        XCTAssertEqual(
            event(.create, ["/work/src/new.rs"]),
            [.fsWatchEvent(id: 7, event: .created(path: "/work/src/new.rs"))])
        XCTAssertEqual(
            event(.modify, ["/work/src/new.rs"]),
            [.fsWatchEvent(id: 7, event: .modified(path: "/work/src/new.rs"))])
        XCTAssertEqual(
            event(.remove, ["/work/src/new.rs"]),
            [.fsWatchEvent(id: 7, event: .removed(path: "/work/src/new.rs"))])
        XCTAssertEqual(
            event(.renameBoth, ["/work/src/a.rs", "/work/src/b.rs"]),
            [.fsWatchEvent(id: 7, event: .renamed(from: "/work/src/a.rs", to: "/work/src/b.rs"))])
        XCTAssertEqual(
            event(.renameBoth, ["/work/src/a.rs", "/elsewhere/b.rs"]),
            [.fsWatchEvent(id: 7, event: .removed(path: "/work/src/a.rs"))])
        XCTAssertTrue(event(.access, ["/work/src/new.rs"]).isEmpty)
        XCTAssertTrue(event(.create, ["/work/src/.kestrel-tmp-1-2-new.rs"]).isEmpty)
        XCTAssertTrue(event(.create, ["/elsewhere/new.rs"]).isEmpty)
        XCTAssertTrue(event(.create, ["/work/src/sub/deep.rs"], recursive: false).isEmpty)
    }

    // core/crates/remote/src/fs.rs::notify_translation_maps_canonical_alias_paths_to_lexical_watch_path
    func testNotifyTranslationMapsCanonicalAliasPathsToLexicalWatchPath() {
        let lexical = "/var/folders/zz/T/proj"
        let watch = RemoteWatchPaths(
            lexical: lexical, canonical: "/private/var/folders/zz/T/proj")
        func event(_ kind: RawWatchEventKind, _ paths: [String], recursive: Bool = true) -> [Response] {
            translateWatchEvent(
                RawWatchEvent(kind: kind, paths: paths), id: 9,
                watchPaths: watch, recursive: recursive)
        }
        let canonical = "/private/var/folders/zz/T/proj"
        XCTAssertEqual(
            event(.create, ["\(canonical)/new.rs"]),
            [.fsWatchEvent(id: 9, event: .created(path: "\(lexical)/new.rs"))])
        XCTAssertEqual(
            event(.modify, ["\(canonical)/sub/new.rs"]),
            [.fsWatchEvent(id: 9, event: .modified(path: "\(lexical)/sub/new.rs"))])
        XCTAssertEqual(
            event(.remove, ["\(canonical)/sub/new.rs"]),
            [.fsWatchEvent(id: 9, event: .removed(path: "\(lexical)/sub/new.rs"))])
        XCTAssertEqual(
            event(.renameBoth, ["\(canonical)/a.rs", "\(canonical)/b.rs"]),
            [.fsWatchEvent(id: 9, event: .renamed(from: "\(lexical)/a.rs", to: "\(lexical)/b.rs"))])
        XCTAssertEqual(
            event(.renameFrom, ["\(canonical)/a.rs"]),
            [.fsWatchEvent(id: 9, event: .removed(path: "\(lexical)/a.rs"))])
        XCTAssertEqual(
            event(.renameTo, ["\(canonical)/b.rs"]),
            [.fsWatchEvent(id: 9, event: .created(path: "\(lexical)/b.rs"))])
        XCTAssertEqual(
            event(.renameBoth, ["\(canonical)/a.rs", "/private/var/folders/zz/T/elsewhere/b.rs"]),
            [.fsWatchEvent(id: 9, event: .removed(path: "\(lexical)/a.rs"))])
        XCTAssertEqual(
            event(.create, ["\(lexical)/new.rs"]),
            [.fsWatchEvent(id: 9, event: .created(path: "\(lexical)/new.rs"))])
        XCTAssertTrue(event(.create, ["\(canonical)/.kestrel-tmp-1-2-new.rs"]).isEmpty)
        XCTAssertTrue(event(.create, ["/private/var/folders/zz/T/other/new.rs"]).isEmpty)
        XCTAssertEqual(
            event(.create, ["\(canonical)/new.rs"], recursive: false),
            [.fsWatchEvent(id: 9, event: .created(path: "\(lexical)/new.rs"))])
        XCTAssertTrue(event(.create, ["\(canonical)/sub/deep.rs"], recursive: false).isEmpty)
    }

    // core/crates/remote/src/fs.rs::client_remote_path_never_escapes
    // (plus pure error mapping and watch-event vocabulary checks)
    func testClientRemotePathNeverEscapes() {
        var rng = SplitMix64(seed: 0xD001)
        let root = "/work/project"
        let rootComponents = splitRawComponents(root)
        for _ in 0..<256 {
            let raw = randomString(&rng, maxLen: 80)
            do {
                let wire = try remoteWirePath(root: root, path: raw)
                let comps = splitRawComponents(wire)
                XCTAssertGreaterThanOrEqual(comps.count, rootComponents.count)
                if comps.count >= rootComponents.count {
                    XCTAssertEqual(Array(comps.prefix(rootComponents.count)), rootComponents)
                }
            } catch let error as FsError {
                XCTAssertTrue(
                    error.kind == .outsideRoot || error.kind == .invalidPath,
                    "\(raw) failed with \(error.kind)")
            } catch {
                XCTFail("unexpected error: \(error)")
            }
        }
        let mappingCases: [(ErrorCode, String, FsErrorKind)] = [
            (.notFound, "missing", .notFound),
            (.forbidden, "path is a read-only file", .permissionDenied),
            (.forbidden, "outside roots", .outsideRoot),
            (.alreadyExists, "exists", .alreadyExists),
            (.permissionDenied, "denied", .permissionDenied),
            (.invalidInput, "directory is not empty", .directoryNotEmpty),
            (.invalidInput, "path is a directory", .isDirectory),
            (.invalidInput, "path is not a directory", .notADirectory),
            (.invalidInput, "not valid UTF-8", .invalidData),
            (.invalidInput, "other", .invalidPath),
            (.io, "boom", .other),
        ]
        for (code, message, expected) in mappingCases {
            XCTAssertEqual(mapDaemonError(code: code, message: message, path: "p").kind, expected)
        }
        let renamed = projectWatchEvents(event: .renamed(from: "a", to: "b"))
        XCTAssertEqual(renamed.map(\.kind), [.removed, .created])
        XCTAssertEqual(renamed.map(\.path), ["a", "b"])
    }

    // core/crates/remote/src/fs.rs::daemon_resolve_never_escapes_or_panics
    func testDaemonResolveNeverEscapesOrPanics() {
        let root = TempRoot(label: "fs-prop")
        let fs = resolver(root)
        let canonicalRoot = fs.roots[0]
        var rng = SplitMix64(seed: 0xD002)
        for _ in 0..<256 {
            let raw = randomString(&rng, maxLen: 64)
            do {
                let path = try fs.resolve(raw)
                guard let canonical = canonicalForm(path) else {
                    XCTFail("resolved path \(path) has no canonical form")
                    continue
                }
                XCTAssertTrue(
                    isPathWithin(canonical, root: canonicalRoot),
                    "\(raw) resolved to \(path) (canonical \(canonical))")
            } catch let error as DaemonFsError {
                XCTAssertTrue(
                    error.code == .forbidden || error.code == .invalidInput
                        || error.code == .notFound,
                    "\(raw) failed with unexpected code \(error.code)")
            } catch {
                XCTFail("unexpected error \(error)")
            }
        }
    }

    // core/crates/remote/src/fs.rs::write_atomic_long_filename_at_name_max
    // (pure temp-name truncation portion; the atomic write itself lands
    // with the daemon fs handler slice).
    func testAtomicTempNameStaysWithinNameMax() {
        let name = String(repeating: "a", count: 251) + ".txt"
        XCTAssertEqual(name.utf8.count, 255)
        let temp = atomicTempName(fileName: name, pid: 123, counter: 7)
        XCTAssertLessThanOrEqual(temp.utf8.count, 200)
        XCTAssertTrue(temp.hasPrefix(atomicTempPrefix))
        XCTAssertTrue(temp.hasPrefix(".kestrel-tmp-123-7-"))
        // Multibyte truncation lands on a valid UTF-8 boundary.
        let multibyte = String(repeating: "é", count: 200)
        let tempUtf8 = atomicTempName(fileName: multibyte, pid: 1, counter: 1)
        XCTAssertLessThanOrEqual(tempUtf8.utf8.count, 200)
        XCTAssertNotNil(tempUtf8.data(using: .utf8))
        XCTAssertTrue(isTempName("/a/.kestrel-tmp-1-2-file"))
        XCTAssertFalse(isTempName("/a/file"))
    }
}

private extension TempRoot {
    func contents(relativeTo path: String, base: TempRoot) -> String {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
