import XCTest

@testable import KestrelProject

final class ProjectFsTests: XCTestCase {
    // core/crates/project/src/fs.rs::fakefs_passes_suite + line ending helpers
    func testFakeFsBasics() throws {
        let fs = FakeFs()
        try fs.createDirAll("src/sub")
        try fs.writeAtomic("src/main.rs", Array("hello\n".utf8))
        XCTAssertEqual(try fs.read("src/main.rs"), Array("hello\n".utf8))
        XCTAssertEqual(try fs.readString("/src/main.rs"), "hello\n")
        let md = try fs.metadata("src/main.rs")
        XCTAssertFalse(md.isDir)
        XCTAssertTrue(md.isFile)
        XCTAssertEqual(md.len, 6)
        let entries = try fs.readDir("src")
        XCTAssertEqual(entries.map { $0.name }, ["main.rs", "sub"])
        XCTAssertTrue(entries[1].isDir)
        // Dotdot / escape rejection.
        XCTAssertThrowsError(try fs.read("../escape")) { e in
            XCTAssertEqual((e as? FsError)?.kind, .outsideRoot)
        }
        // Read-only refusal.
        try fs.setMode("src/main.rs", 0o444)
        XCTAssertThrowsError(try fs.writeAtomic("src/main.rs", [1])) { e in
            XCTAssertEqual((e as? FsError)?.kind, .permissionDenied)
        }
        try fs.setMode("src/main.rs", 0o644)
        // Rename and remove.
        try fs.rename("src/main.rs", "src/lib.rs")
        XCTAssertTrue(fs.exists("src/lib.rs"))
        XCTAssertFalse(fs.exists("src/main.rs"))
        XCTAssertThrowsError(try fs.remove("src")) { e in
            XCTAssertEqual((e as? FsError)?.kind, .directoryNotEmpty)
        }
        try fs.remove("src/lib.rs")
        XCTAssertThrowsError(try fs.read("src/lib.rs")) { e in
            XCTAssertEqual((e as? FsError)?.kind, .notFound)
        }
        // Determinism.
        let a = FakeFs()
        let b = FakeFs()
        try a.createDirAll("x")
        try b.createDirAll("x")
        try a.writeAtomic("x/f", [1, 2])
        try b.writeAtomic("x/f", [1, 2])
        XCTAssertEqual(try a.metadata("x/f").modified, try b.metadata("x/f").modified)
    }

    func testFakeFsWatchAndUnregister() throws {
        let fs = FakeFs()
        try fs.createDirAll("w")
        let stream = try fs.watch("w")
        try fs.writeAtomic("w/a", [1])
        XCTAssertEqual(stream.tryNext(), WatchEvent(kind: .created, path: "/w/a"))
        try fs.writeAtomic("w/a", [2])
        XCTAssertEqual(stream.tryNext()?.kind, .modified)
        try fs.remove("w/a")
        XCTAssertEqual(stream.tryNext()?.kind, .removed)
        stream.close()
        try fs.writeAtomic("w/b", [3])
        XCTAssertNil(stream.tryNext())
    }

    func testLocalFsRootConfinementAndAtomicSave() throws {
        let temp = NSTemporaryDirectory() + "kestrel-project-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: temp) }
        try FileManager.default.createDirectory(atPath: temp, withIntermediateDirectories: true)
        let fs = try LocalFs(root: temp)
        try fs.createDirAll("src")
        try fs.writeAtomic("src/main.rs", Array("hello\r\n".utf8))
        XCTAssertEqual(try fs.read("src/main.rs"), Array("hello\r\n".utf8))
        XCTAssertEqual(
            try fs.readString(URL(fileURLWithPath: temp).path + "/src/main.rs"), "hello\r\n")
        XCTAssertThrowsError(try fs.read("../../etc/passwd")) { e in
            XCTAssertEqual((e as? FsError)?.kind, .outsideRoot)
        }
        // Already-absolute path outside root rejected.
        XCTAssertThrowsError(try fs.read("/etc/hosts")) { e in
            XCTAssertEqual((e as? FsError)?.kind, .outsideRoot)
        }
        // Permissions survive atomic save.
        try fs.setModeForTest("src/main.rs", 0o600)
        try fs.writeAtomic("src/main.rs", Array("new".utf8))
        XCTAssertEqual(try fs.metadata("src/main.rs").permissions & 0o777, 0o600)
        // Read-only refuses.
        try fs.setModeForTest("src/main.rs", 0o444)
        XCTAssertThrowsError(try fs.writeAtomic("src/main.rs", Array("x".utf8))) { e in
            XCTAssertEqual((e as? FsError)?.kind, .permissionDenied)
        }
        // No temp leftovers.
        let names = try FileManager.default.contentsOfDirectory(atPath: temp + "/src")
        XCTAssertEqual(names, ["main.rs"])
        // Rename/remove act on symlink itself.
        let link = temp + "/src/link"
        try FileManager.default.createSymbolicLink(
            atPath: link, withDestinationPath: temp + "/src/main.rs")
        try fs.remove("src/link")
        XCTAssertFalse(fs.exists("src/link"))
        XCTAssertTrue(fs.exists("src/main.rs"))
    }

    // LocalFs rooted at "/" serves absolute paths (recovery C ABI parity).
    func testLocalFsRootSlashServesAbsolutePaths() throws {
        let temp = NSTemporaryDirectory() + "kestrel-rootfs-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let fs = try LocalFs(root: "/")
        let file = temp + "/nested/notes.txt"
        try fs.createDirAll(temp + "/nested")
        try fs.writeAtomic(file, Array("hello".utf8))
        XCTAssertEqual(try fs.readString(file), "hello")
        XCTAssertEqual(try fs.readDir(temp + "/nested").map(\.name), ["notes.txt"])
    }

    func testLineEndingHelpers() {
        XCTAssertEqual(detectLineEnding([]), FsLineEnding.none)
        XCTAssertEqual(detectLineEnding(Array("a\nb".utf8)), .lf)
        XCTAssertEqual(detectLineEnding(Array("a\r\nb".utf8)), .crlf)
        XCTAssertEqual(detectLineEnding(Array("a\rb".utf8)), .cr)
        XCTAssertEqual(detectLineEnding(Array("a\r\nb\nc".utf8)), .mixed)
        XCTAssertEqual(
            convertLineEndings(Array("a\r\nb\nc\rd".utf8), target: .lf), Array("a\nb\nc\nd".utf8))
        XCTAssertEqual(convertLineEndings(Array("a\nb".utf8), target: .crlf), Array("a\r\nb".utf8))
        XCTAssertEqual(convertLineEndings(Array("a\nb".utf8), target: .mixed), Array("a\nb".utf8))
    }
}

extension LocalFs {
    func setModeForTest(_ path: String, _ mode: mode_t) throws {
        let resolved = try resolve(path)
        chmod(resolved, mode)
    }
}

final class RecoveryTests: XCTestCase {
    private func fakeStore(_ config: RecoveryConfig = .default) -> (FakeFs, RecoveryStore) {
        let fs = FakeFs()
        let store = RecoveryStore(fs: fs, dir: "recovery", config: config)
        return (fs, store)
    }

    // recovery.rs::save_list_restore_roundtrip_on_fakefs
    func testSaveListRestoreRoundtrip() throws {
        let (fs, store) = fakeStore()
        try fs.createDirAll("src")
        try fs.writeAtomic("src/main.rs", Array("saved".utf8))
        let id = try store.save(
            key: "src/main.rs", targetPath: "src/main.rs",
            payload: Array("saved + unsaved edit".utf8), savedFingerprint: nil)
        let entries = try store.list()
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries[0].differsFromTarget)
        XCTAssertEqual(entries[0].id, id)
        XCTAssertEqual(try store.restore(id), Array("saved + unsaved edit".utf8))
        try store.discard(id)
        XCTAssertTrue(try store.list().isEmpty)
    }

    // recovery.rs::list_reports_clean_when_target_matches_payload
    func testListCleanWhenTargetMatches() throws {
        let (fs, store) = fakeStore()
        try fs.createDirAll("src")
        try fs.writeAtomic("src/a", Array("same".utf8))
        _ = try store.save(
            key: "src/a", targetPath: "src/a", payload: Array("same".utf8), savedFingerprint: nil)
        XCTAssertFalse(try store.list()[0].differsFromTarget)
    }

    // recovery.rs::list_differs_when_target_missing_and_payload_nonempty
    func testListDiffersWhenMissing() throws {
        let (_fs, store) = fakeStore()
        _ = try store.save(key: "k", targetPath: "missing", payload: [1, 2], savedFingerprint: nil)
        XCTAssertTrue(try store.list()[0].differsFromTarget)
        _ = try store.save(key: "empty", targetPath: "", payload: [], savedFingerprint: nil)
        let entries = try store.list()
        XCTAssertFalse(entries.first { $0.key == "empty" }!.differsFromTarget)
    }

    // recovery.rs::resaving_same_key_overwrites_in_place
    func testResaveOverwrites() throws {
        let (_fs, store) = fakeStore()
        let id1 = try store.save(
            key: "k", targetPath: "t", payload: [1], savedFingerprint: nil, atMs: 100)
        let id2 = try store.save(
            key: "k", targetPath: "t", payload: [2], savedFingerprint: "fp", atMs: 200)
        XCTAssertEqual(id1, id2)
        XCTAssertEqual(try store.list().count, 1)
        XCTAssertEqual(try store.restore(id1), [2])
        XCTAssertEqual(try store.list()[0].savedFingerprint, "fp")
    }

    // recovery.rs::different_keys_get_different_ids_and_entries
    func testDifferentKeys() throws {
        let (_fs, store) = fakeStore()
        let a = try store.save(key: "a", targetPath: "a", payload: [1], savedFingerprint: nil)
        let b = try store.save(key: "b", targetPath: "b", payload: [2], savedFingerprint: nil)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(try store.list().count, 2)
    }

    // recovery.rs::binary_payload_with_nuls_and_newlines_roundtrips
    func testBinaryPayloadRoundtrip() throws {
        let (_fs, store) = fakeStore()
        let payload: [UInt8] = [0, 10, 13, 255, 0, 1, 10]
        let id = try store.save(key: "bin", targetPath: "", payload: payload, savedFingerprint: nil)
        XCTAssertEqual(try store.restore(id), payload)
    }

    // recovery.rs::discard_removes_entry_and_is_idempotent
    func testDiscardIdempotent() throws {
        let (_fs, store) = fakeStore()
        let id = try store.save(key: "k", targetPath: "", payload: [1], savedFingerprint: nil)
        try store.discard(id)
        try store.discard(id)
        XCTAssertTrue(try store.list().isEmpty)
    }

    // recovery.rs::empty_key_is_rejected
    func testEmptyKeyRejected() {
        let (_fs, store) = fakeStore()
        XCTAssertThrowsError(
            try store.save(key: "", targetPath: "", payload: [], savedFingerprint: nil)
        ) { e in
            XCTAssertEqual(e as? RecoveryError, .invalidInput("key must not be empty"))
        }
    }

    // recovery.rs::malformed_ids_are_rejected_before_any_path_use
    func testMalformedIdsRejected() {
        let (_fs, store) = fakeStore()
        for bad in ["../escape", "/etc/passwd", "short", "ABCDEF0123456789", "gggggggggggggggg"] {
            XCTAssertThrowsError(try store.restore(bad)) { e in
                XCTAssertEqual(e as? RecoveryError, .invalidId(bad))
            }
            XCTAssertThrowsError(try store.restoreEntry(bad)) { e in
                XCTAssertEqual(e as? RecoveryError, .invalidId(bad))
            }
            XCTAssertThrowsError(try store.discard(bad)) { e in
                XCTAssertEqual(e as? RecoveryError, .invalidId(bad))
            }
        }
    }

    // recovery.rs::prune_enforces_entry_cap_oldest_first
    func testPruneEntryCap() throws {
        let (_fs, store) = fakeStore(RecoveryConfig(maxEntries: 2, maxTotalBytes: 1 << 20))
        for i in 0..<5 {
            _ = try store.save(
                key: "k\(i)", targetPath: "", payload: [UInt8(i)], savedFingerprint: nil,
                atMs: UInt64(i))
        }
        let entries = try store.list()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.map { $0.key }, ["k3", "k4"])
    }

    // recovery.rs::prune_enforces_byte_cap_oldest_first
    func testPruneByteCap() throws {
        let (_fs, store) = fakeStore(RecoveryConfig(maxEntries: 10, maxTotalBytes: 10))
        _ = try store.save(
            key: "a", targetPath: "", payload: Array(repeating: 1, count: 6), savedFingerprint: nil,
            atMs: 1)
        _ = try store.save(
            key: "b", targetPath: "", payload: Array(repeating: 2, count: 6), savedFingerprint: nil,
            atMs: 2)
        let entries = try store.list()
        XCTAssertEqual(entries.map { $0.key }, ["b"])
    }

    // recovery.rs::save_never_prunes_the_entry_it_just_wrote
    func testSaveNeverPrunesJustSaved() throws {
        let (_fs, store) = fakeStore(RecoveryConfig(maxEntries: 0, maxTotalBytes: 0))
        let id = try store.save(key: "k", targetPath: "", payload: [1], savedFingerprint: nil)
        XCTAssertEqual(try store.list().map { $0.id }, [id])
    }

    // recovery.rs::prune_orders_by_save_sequence_not_wall_clock
    func testPruneOrdersBySequence() throws {
        let (_fs, store) = fakeStore(RecoveryConfig(maxEntries: 2, maxTotalBytes: 1 << 20))
        _ = try store.save(
            key: "old", targetPath: "", payload: [1], savedFingerprint: nil, atMs: 5_000)
        _ = try store.save(
            key: "mid", targetPath: "", payload: [2], savedFingerprint: nil, atMs: 1_000)
        _ = try store.save(
            key: "new", targetPath: "", payload: [3], savedFingerprint: nil, atMs: 500)
        XCTAssertEqual(try store.list().map { $0.key }, ["mid", "new"])
    }

    // recovery.rs::sequence_recovers_when_counter_file_is_lost
    func testSequenceRecovery() throws {
        let (fs, store) = fakeStore(RecoveryConfig(maxEntries: 2, maxTotalBytes: 1 << 20))
        _ = try store.save(key: "a", targetPath: "", payload: [1], savedFingerprint: nil, atMs: 1)
        _ = try store.save(key: "b", targetPath: "", payload: [2], savedFingerprint: nil, atMs: 2)
        try fs.remove("recovery/.kestrel-seq")
        _ = try store.save(key: "c", targetPath: "", payload: [3], savedFingerprint: nil, atMs: 3)
        XCTAssertEqual(try store.list().map { $0.key }, ["b", "c"])
    }

    // recovery.rs::prune_clean_only_removes_entries_matching_target_bytes
    func testPruneClean() throws {
        let (_fs, store) = fakeStore()
        _ = try store.save(key: "clean", targetPath: "t", payload: [1, 2], savedFingerprint: nil)
        _ = try store.save(key: "other", targetPath: "t", payload: [3], savedFingerprint: nil)
        let removed = try store.pruneClean(targetPath: "t", targetBytes: [1, 2])
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(try store.list().map { $0.key }, ["other"])
    }

    // recovery.rs::list_on_missing_directory_is_empty_not_error
    func testListMissingDir() throws {
        let (_fs, store) = fakeStore()
        XCTAssertTrue(try store.list().isEmpty)
    }

    // recovery.rs::corrupt_entries_restore_as_typed_errors_never_panics
    func testCorruptEntries() throws {
        let (fs, store) = fakeStore()
        let id = try store.save(
            key: "k", targetPath: "", payload: Array("payload".utf8), savedFingerprint: nil)
        let path = "recovery/\(id).kestrel-recovery"
        let bytes = try fs.read(path)
        // Truncate payload.
        try fs.writeAtomic(path, Array(bytes.dropLast()))
        XCTAssertThrowsError(try store.restore(id)) { e in
            guard case .corrupt = (e as? RecoveryError) else { return XCTFail("\(e)") }
        }
        // Every truncation yields typed corrupt or not found, never trap.
        for n in 0..<bytes.count {
            try fs.writeAtomic(path, Array(bytes.prefix(n)))
            XCTAssertThrowsError(try store.restore(id))
        }
        // Restore proper then corrupt checksum.
        try fs.writeAtomic(path, bytes)
        XCTAssertEqual(try store.restore(id), Array("payload".utf8))
        var tampered = bytes
        tampered[tampered.count - 1] ^= 0xFF
        try fs.writeAtomic(path, tampered)
        XCTAssertThrowsError(try store.restore(id))
        // list skips corrupt entries.
        XCTAssertTrue(try store.list().isEmpty)
    }

    // recovery.rs::tampered_header_fields_are_corrupt_never_trusted
    func testTamperedHeader() throws {
        let (fs, store) = fakeStore()
        let id = try store.save(key: "k", targetPath: "a", payload: [1], savedFingerprint: nil)
        let path = "recovery/\(id).kestrel-recovery"
        let bytes = try fs.read(path)
        let text = String(decoding: bytes, as: UTF8.self)
        let tampered = text.replacingOccurrences(
            of: "\"target_path\":\"a\"", with: "\"target_path\":\"b\"")
        try fs.writeAtomic(path, Array(tampered.utf8))
        XCTAssertThrowsError(try store.restore(id))
    }

    // recovery.rs::legacy_v1_entry_restores_only_with_matching_key_binding
    func testLegacyV1Entry() throws {
        let (fs, store) = fakeStore()
        let key = "old-key"
        let id = idForKey(key)
        let payload: [UInt8] = [1, 2, 3]
        let header =
            "{\"version\":1,\"id\":\"\(id)\",\"key\":\"\(key)\",\"target_path\":\"\",\"saved_at_ms\":5,\"payload_len\":3,\"payload_hash\":\"\(contentHash(payload))\",\"saved_fingerprint\":null}"
        try fs.createDirAll("recovery")
        try fs.writeAtomic("recovery/\(id).kestrel-recovery", Array(header.utf8) + [0x0A] + payload)
        XCTAssertEqual(try store.restore(id), payload)
        XCTAssertEqual(try store.list().count, 1)
        // Swapped key binding fails.
        try fs.writeAtomic(
            "recovery/\(id).kestrel-recovery",
            Array(header.replacingOccurrences(of: key, with: "other").utf8) + [0x0A] + payload)
        XCTAssertThrowsError(try store.restore(id))
    }

    // recovery.rs::unrelated_files_in_recovery_dir_are_ignored
    func testUnrelatedFilesIgnored() throws {
        let (fs, store) = fakeStore()
        try fs.createDirAll("recovery")
        try fs.writeAtomic("recovery/notes.txt", Array("hi".utf8))
        try fs.writeAtomic("recovery/notvalid.kestrel-recovery", [1, 2])
        XCTAssertTrue(try store.list().isEmpty)
    }

    // recovery.rs::localfs_roundtrip_survives_reopening_the_store
    func testLocalFsRoundtrip() throws {
        let temp = NSTemporaryDirectory() + "kestrel-recovery-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: temp) }
        try FileManager.default.createDirectory(atPath: temp, withIntermediateDirectories: true)
        let fs = try LocalFs(root: temp)
        let store = RecoveryStore(fs: fs, dir: "recovery")
        let id = try store.save(
            key: "k", targetPath: "", payload: Array("data".utf8), savedFingerprint: "fp")
        let reopened = RecoveryStore(fs: try LocalFs(root: temp), dir: "recovery")
        XCTAssertEqual(try reopened.restore(id), Array("data".utf8))
        XCTAssertEqual(try reopened.list()[0].savedFingerprint, "fp")
    }
}
