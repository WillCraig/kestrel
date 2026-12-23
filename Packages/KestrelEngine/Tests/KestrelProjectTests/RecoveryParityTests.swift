import Foundation
import XCTest

@testable import KestrelProject

private final class ClaimHookFs: Fs {
    let inner: FakeFs
    var hook: (() -> Void)?

    init(inner: FakeFs) { self.inner = inner }

    private func fireIfClaim(_ path: String) {
        let name = (path as NSString).lastPathComponent
        if name.hasPrefix(".kestrel-prune-"), let hook = hook {
            self.hook = nil
            hook()
        }
    }

    func read(_ path: String) throws -> [UInt8] { try inner.read(path) }
    func writeAtomic(_ path: String, _ data: [UInt8]) throws { try inner.writeAtomic(path, data) }
    func metadata(_ path: String) throws -> FsMetadata { try inner.metadata(path) }
    func readDir(_ path: String) throws -> [FsDirEntry] { try inner.readDir(path) }
    func createDirAll(_ path: String) throws { try inner.createDirAll(path) }
    func rename(_ from: String, _ to: String) throws {
        fireIfClaim(to)
        try inner.rename(from, to)
    }
    func remove(_ path: String) throws { try inner.remove(path) }
    func watch(_ path: String) throws -> WatchStream { try inner.watch(path) }
}

final class RecoveryParityTests: XCTestCase {
    private func fakeStore(_ config: RecoveryConfig = .default) -> (FakeFs, RecoveryStore) {
        let fs = FakeFs()
        let store = RecoveryStore(fs: fs, dir: "recovery", config: config)
        return (fs, store)
    }

    // core/crates/project/src/recovery.rs::discard_if_unchanged_spares_just_resaved_entry
    func testDiscardIfUnchangedSparesJustResavedEntry() throws {
        let (_fs, store) = fakeStore()
        let id = try store.save(
            key: "k", targetPath: "t.rs", payload: Array("payload-one".utf8), savedFingerprint: nil)
        let snapshot = try store.scan()[0]
        XCTAssertEqual(snapshot.header.id, id)
        _ = try store.save(
            key: "k", targetPath: "t.rs", payload: Array("payload-two".utf8), savedFingerprint: nil)
        XCTAssertFalse(try store.discardIfUnchanged(snapshot))
        XCTAssertEqual(try store.restore(id), Array("payload-two".utf8))
        let current = try store.scan()[0]
        XCTAssertTrue(try store.discardIfUnchanged(current))
        XCTAssertThrowsError(try store.restore(id)) { e in
            guard case .notFound = (e as? RecoveryError) else { return XCTFail("\(e)") }
        }
    }

    // core/crates/project/src/recovery.rs::prune_clean_does_not_delete_entry_resaved_mid_prune
    func testPruneCleanDoesNotDeleteEntryResavedMidPrune() throws {
        let inner = FakeFs()
        let id = try RecoveryStore(fs: inner, dir: "recovery")
            .save(
                key: "k", targetPath: "t.rs", payload: Array("on-disk".utf8), savedFingerprint: nil)
        let fs = ClaimHookFs(inner: inner)
        fs.hook = {
            _ = try? RecoveryStore(fs: inner, dir: "recovery")
                .save(
                    key: "k", targetPath: "t.rs", payload: Array("newer unsaved edit".utf8),
                    savedFingerprint: nil)
        }
        let store = RecoveryStore(fs: fs, dir: "recovery")
        XCTAssertEqual(
            try store.pruneClean(targetPath: "t.rs", targetBytes: Array("on-disk".utf8)), 0)
        XCTAssertEqual(try store.restore(id), Array("newer unsaved edit".utf8))
        let names = try RecoveryStore(fs: inner, dir: "recovery").fs.readDir("recovery")
            .map(\.name)
            .filter { $0 != ".kestrel-seq" }
        XCTAssertEqual(names, ["\(id)\(ENTRY_SUFFIX)"])
    }

    // core/crates/project/src/recovery.rs::entry_copied_under_another_id_is_corrupt
    func testEntryCopiedUnderAnotherIdIsCorrupt() throws {
        let (fs, store) = fakeStore()
        let idA = try store.save(
            key: "a.rs", targetPath: "a.rs", payload: Array("payload-A".utf8), savedFingerprint: nil
        )
        let idB = try store.save(
            key: "b.rs", targetPath: "b.rs", payload: Array("payload-B".utf8), savedFingerprint: nil
        )
        let pathB = "recovery/\(idB)\(ENTRY_SUFFIX)"
        let textA = String(decoding: try fs.read("recovery/\(idA)\(ENTRY_SUFFIX)"), as: UTF8.self)
        let forged = textA.replacingOccurrences(
            of: "\"id\":\"\(idA)\"", with: "\"id\":\"\(idB)\"", options: [], range: nil)
        // Only replace the first occurrence (header id); key binding still names a.rs.
        if let range = textA.range(of: "\"id\":\"\(idA)\"") {
            var bytes = Array(textA.utf8)
            let prefixLen = textA[..<range.lowerBound].utf8.count
            let oldLen = textA[range].utf8.count
            let newBytes = Array("\"id\":\"\(idB)\"".utf8)
            bytes.replaceSubrange(prefixLen..<(prefixLen + oldLen), with: newBytes)
            try fs.writeAtomic(pathB, bytes)
        } else {
            XCTFail("id field shape changed")
        }
        _ = forged
        XCTAssertThrowsError(try store.restore(idB)) { e in
            guard case .corrupt = (e as? RecoveryError) else { return XCTFail("\(e)") }
        }
        XCTAssertEqual(try store.restore(idA), Array("payload-A".utf8))
        XCTAssertEqual(try store.list().map(\.id), [idA])
    }

    // core/crates/project/src/recovery.rs::every_truncation_of_an_entry_is_ok_or_typed_corrupt
    func testEveryTruncationOfAnEntryIsTypedCorrupt() throws {
        let (fs, store) = fakeStore()
        let id = try store.save(
            key: "victim", targetPath: "v.rs", payload: Array("payload-bytes".utf8),
            savedFingerprint: nil)
        let path = "recovery/\(id)\(ENTRY_SUFFIX)"
        let full = try fs.read(path)
        for len in 0..<full.count {
            try fs.writeAtomic(path, Array(full.prefix(len)))
            XCTAssertThrowsError(try store.restore(id), "truncation to \(len)") { e in
                guard case .corrupt = (e as? RecoveryError) else {
                    return XCTFail("truncation \(len): \(e)")
                }
            }
        }
        try fs.writeAtomic(path, full)
        XCTAssertEqual(try store.restore(id), Array("payload-bytes".utf8))
    }

    // core/crates/project/src/recovery.rs::scan_skips_unreadable_sibling_entries
    func testScanSkipsUnreadableSiblingEntries() throws {
        let temp = NSTemporaryDirectory() + "kestrel-recovery-unreadable-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: temp) }
        try FileManager.default.createDirectory(atPath: temp, withIntermediateDirectories: true)
        let fs = try LocalFs(root: temp)
        let store = RecoveryStore(fs: fs, dir: "recovery")
        let id = try store.save(
            key: "k1", targetPath: "a.rs", payload: Array("one".utf8), savedFingerprint: nil)
        try fs.createDirAll("recovery/subdir")
        try FileManager.default.createSymbolicLink(
            atPath: temp + "/recovery/0123456789abcdef.kestrel-recovery",
            withDestinationPath: temp + "/recovery/subdir")
        let entries = try store.list()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].id, id)
        _ = try store.save(
            key: "k2", targetPath: "b.rs", payload: Array("two".utf8), savedFingerprint: nil)
        XCTAssertEqual(try store.restore(id), Array("one".utf8))
    }
}
