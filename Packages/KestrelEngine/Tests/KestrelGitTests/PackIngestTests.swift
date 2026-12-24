import XCTest
import Foundation
import Darwin
@testable import KestrelGit

/// Test-only packfile builder for delta-resolution and receive-pack tests.
/// Production transport never uses this builder; it only ingests packs.
private final class TestPackBuilder {
    private var bytes: [UInt8] = Array("PACK".utf8) + [0, 0, 0, 2, 0, 0, 0, 0]
    private var count: UInt32 = 0

    var currentOffset: UInt64 { UInt64(bytes.count) }

    @discardableResult
    func addBase(typeCode: UInt8, data: [UInt8]) -> (offset: UInt64, oid: String) {
        let offset = currentOffset
        writePackHeader(typeCode: typeCode, size: UInt64(data.count), into: &bytes)
        bytes.append(contentsOf: GitZlib.deflate(data))
        count += 1
        let typeName: String
        switch typeCode {
        case 1: typeName = "commit"
        case 2: typeName = "tree"
        case 3: typeName = "blob"
        case 4: typeName = "tag"
        default: fatalError("bad base type code")
        }
        return (offset, GitHash.objectID(type: typeName, bytes: data))
    }

    @discardableResult
    func addOfsDelta(baseOffset: UInt64, delta: [UInt8]) -> UInt64 {
        let offset = currentOffset
        writePackHeader(typeCode: 6, size: UInt64(delta.count), into: &bytes)
        let distance = offset - baseOffset
        var n = distance
        var encoded: [UInt8] = [UInt8(n & 0x7f)]
        n >>= 7
        while n > 0 {
            n -= 1
            encoded.insert(UInt8((n & 0x7f) | 0x80), at: 0)
            n >>= 7
        }
        bytes.append(contentsOf: encoded)
        bytes.append(contentsOf: GitZlib.deflate(delta))
        count += 1
        return offset
    }

    @discardableResult
    func addRawOfsDelta(encodedOffset: [UInt8], delta: [UInt8]) -> UInt64 {
        let offset = currentOffset
        writePackHeader(typeCode: 6, size: UInt64(delta.count), into: &bytes)
        bytes.append(contentsOf: encodedOffset)
        bytes.append(contentsOf: GitZlib.deflate(delta))
        count += 1
        return offset
    }

    @discardableResult
    func addRefDelta(baseOid: String, delta: [UInt8]) -> UInt64 {
        let offset = currentOffset
        writePackHeader(typeCode: 7, size: UInt64(delta.count), into: &bytes)
        bytes.append(contentsOf: GitHash.hexToBytes(baseOid)!)
        bytes.append(contentsOf: GitZlib.deflate(delta))
        count += 1
        return offset
    }

    func finish(corruptChecksum: Bool = false) -> [UInt8] {
        bytes[8] = UInt8((count >> 24) & 0xff)
        bytes[9] = UInt8((count >> 16) & 0xff)
        bytes[10] = UInt8((count >> 8) & 0xff)
        bytes[11] = UInt8(count & 0xff)
        var out = bytes
        var trailer = GitHash.sha1(bytes)
        if corruptChecksum { trailer[0] ^= 0xff }
        out.append(contentsOf: trailer)
        return out
    }
}

private func deltaVarint(_ value: Int) -> [UInt8] {
    var v = value
    var out: [UInt8] = []
    repeat {
        var byte = UInt8(v & 0x7f)
        v >>= 7
        if v > 0 { byte |= 0x80 }
        out.append(byte)
    } while v > 0
    return out
}

private func insertDelta(baseSize: Int, target: [UInt8]) -> [UInt8] {
    var out = deltaVarint(baseSize) + deltaVarint(target.count)
    var index = 0
    while index < target.count {
        let chunk = Array(target[index..<min(target.count, index + 127)])
        out.append(UInt8(chunk.count))
        out.append(contentsOf: chunk)
        index += chunk.count
    }
    return out
}

/// Copies the first `size` bytes of the base (size must be 1...255).
private func copyPrefixDelta(baseSize: Int, size: Int) -> [UInt8] {
    deltaVarint(baseSize) + deltaVarint(size) + [0x80 | 0x10, UInt8(size)]
}

private func makeStore(_ label: String) -> (GitObjectStore, String) {
    let dir = makeTempDir("pack-ingest-\(label)")
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return (GitObjectStore(objectsDir: dir), dir)
}

private func writePackWithIndexV2(
    pack: [UInt8],
    entries: [(oid: String, offset: UInt64)],
    storeDir: String,
    name: String
) throws {
    let packDir = storeDir + "/pack"
    try FileManager.default.createDirectory(atPath: packDir, withIntermediateDirectories: true)
    let sorted = entries.sorted { $0.oid < $1.oid }
    let oidBytes = sorted.map { GitHash.hexToBytes($0.oid)! }
    var index: [UInt8] = [0xff, 0x74, 0x4f, 0x63, 0, 0, 0, 2]
    func appendBE32(_ value: UInt32) {
        index.append(UInt8((value >> 24) & 0xff))
        index.append(UInt8((value >> 16) & 0xff))
        index.append(UInt8((value >> 8) & 0xff))
        index.append(UInt8(value & 0xff))
    }
    var cumulative = 0
    for bucket in 0..<256 {
        while cumulative < oidBytes.count, Int(oidBytes[cumulative][0]) <= bucket {
            cumulative += 1
        }
        appendBE32(UInt32(cumulative))
    }
    for bytes in oidBytes { index.append(contentsOf: bytes) }
    index.append(contentsOf: [UInt8](repeating: 0, count: sorted.count * 4))
    for entry in sorted {
        appendBE32(UInt32(truncatingIfNeeded: entry.offset))
    }
    index.append(contentsOf: pack.suffix(20))
    index.append(contentsOf: GitHash.sha1(index))
    try Data(pack).write(to: URL(fileURLWithPath: packDir + "/" + name + ".pack"))
    try Data(index).write(to: URL(fileURLWithPath: packDir + "/" + name + ".idx"))
}

final class PackIngestTests: XCTestCase {
    // core/crates/git/src/transport.rs (gix pack receive/storage behavior)
    func testIngestPackStoresBaseObjectsAndRejectsBadChecksumAndTruncation() throws {
        let builder = TestPackBuilder()
        let blob = Array("hello pack\n".utf8)
        let blobResult = builder.addBase(typeCode: 3, data: blob)
        let commit = Array("tree 0000000000000000000000000000000000000000\n\nauthor T <t@example.com> 0 +0000\ncommitter T <t@example.com> 0 +0000\n\nmsg\n".utf8)
        let commitResult = builder.addBase(typeCode: 1, data: commit)
        let pack = builder.finish()

        let (store, dir) = makeStore("base")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let summary = try ingestPack(pack, into: store)
        XCTAssertEqual(summary.objectCount, 2)
        XCTAssertEqual(summary.resolvedCount, 2)
        XCTAssertEqual(summary.deltaCount, 0)
        XCTAssertEqual(summary.bytes, pack.count)

        let storedBlob = try store.readObject(blobResult.oid)
        XCTAssertEqual(storedBlob.type, "blob")
        XCTAssertEqual(Array(storedBlob.data), blob)
        let storedCommit = try store.readObject(commitResult.oid)
        XCTAssertEqual(storedCommit.type, "commit")
        XCTAssertEqual(Array(storedCommit.data), commit)

        let (cleanStore, cleanDir) = makeStore("corrupt")
        defer { try? FileManager.default.removeItem(atPath: cleanDir) }
        let badPack = builder.finish(corruptChecksum: true)
        XCTAssertThrowsError(try ingestPack(badPack, into: cleanStore)) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("checksum"), message)
        }
        XCTAssertFalse(cleanStore.hasObject(blobResult.oid))

        XCTAssertThrowsError(try ingestPack(Array(pack.dropLast(5)), into: cleanStore))
        XCTAssertThrowsError(try ingestPack(Array("NOPE".utf8) + Array(pack.dropFirst(4)), into: cleanStore))
        let trailingBody = Array(pack.dropLast(20)) + [0x00]
        let trailingPack = trailingBody + GitHash.sha1(trailingBody)
        XCTAssertThrowsError(try ingestPack(trailingPack, into: cleanStore))
    }

    // core/crates/git/src/transport.rs (gix pack-receive delta chain resolution)
    func testIngestPackResolvesOfsAndRefDeltasAndChains() throws {
        let base = Array("hello world\n".utf8)
        let builder = TestPackBuilder()
        let baseResult = builder.addBase(typeCode: 3, data: base)
        let copyDelta = copyPrefixDelta(baseSize: base.count, size: 5)
        let copyOffset = builder.addOfsDelta(baseOffset: baseResult.offset, delta: copyDelta)
        _ = copyOffset
        let copyOid = GitHash.objectID(type: "blob", bytes: Array("hello".utf8))
        let copyBase = Array("hello".utf8)
        let insertDeltaBytes = insertDelta(baseSize: copyBase.count, target: Array("hello, kestrel!\n".utf8))
        builder.addRefDelta(baseOid: copyOid, delta: insertDeltaBytes)
        let finalOid = GitHash.objectID(type: "blob", bytes: Array("hello, kestrel!\n".utf8))
        let pack = builder.finish()

        let (store, dir) = makeStore("deltas")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let summary = try ingestPack(pack, into: store)
        XCTAssertEqual(summary.objectCount, 3)
        XCTAssertEqual(summary.resolvedCount, 3)
        XCTAssertEqual(summary.deltaCount, 2)
        XCTAssertEqual(Array(try store.readObject(copyOid).data), Array("hello".utf8))
        XCTAssertEqual(Array(try store.readObject(finalOid).data), Array("hello, kestrel!\n".utf8))
    }

    // core/crates/git/src/transport.rs (thin-pack REF_DELTA base from local object store)
    func testIngestPackResolvesThinRefDeltaFromExistingStoreAndForwardBase() throws {
        let base = Array("shared base object contents\n".utf8)
        let baseOid = GitHash.objectID(type: "blob", bytes: base)
        let delta = insertDelta(baseSize: base.count, target: Array("thin pack result\n".utf8))
        let targetOid = GitHash.objectID(type: "blob", bytes: Array("thin pack result\n".utf8))

        // Thin pack: the REF_DELTA base is only in the local object store.
        let thinBuilder = TestPackBuilder()
        thinBuilder.addRefDelta(baseOid: baseOid, delta: delta)
        let thinPack = thinBuilder.finish()
        let (thinStore, thinDir) = makeStore("thin")
        defer { try? FileManager.default.removeItem(atPath: thinDir) }
        _ = try thinStore.writeBlob(base)
        let thinSummary = try ingestPack(thinPack, into: thinStore)
        XCTAssertEqual(thinSummary.deltaCount, 1)
        XCTAssertEqual(Array(try thinStore.readObject(targetOid).data), Array("thin pack result\n".utf8))

        // Forward reference: the REF_DELTA appears before its base in the pack.
        let forwardBuilder = TestPackBuilder()
        forwardBuilder.addRefDelta(baseOid: baseOid, delta: delta)
        forwardBuilder.addBase(typeCode: 3, data: base)
        let forwardPack = forwardBuilder.finish()
        let (forwardStore, forwardDir) = makeStore("forward")
        defer { try? FileManager.default.removeItem(atPath: forwardDir) }
        let forwardSummary = try ingestPack(forwardPack, into: forwardStore)
        XCTAssertEqual(forwardSummary.resolvedCount, 2)
        XCTAssertEqual(forwardSummary.deltaCount, 1)
        XCTAssertEqual(Array(try forwardStore.readObject(targetOid).data), Array("thin pack result\n".utf8))
    }

    // core/crates/git/src/transport.rs (malformed pack/delta rejection)
    func testIngestPackRejectsMissingDeltaBaseAndMalformedDeltas() throws {
        let missingBase = GitHash.objectID(type: "blob", bytes: Array("absent".utf8))
        let delta = insertDelta(baseSize: 6, target: Array("new".utf8))
        let builder = TestPackBuilder()
        builder.addRefDelta(baseOid: missingBase, delta: delta)
        let pack = builder.finish()
        let (store, dir) = makeStore("missing-base")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        XCTAssertThrowsError(try ingestPack(pack, into: store)) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("delta base") || message.contains("base"), message)
        }

        let badOfsBuilder = TestPackBuilder()
        let baseResult = badOfsBuilder.addBase(typeCode: 3, data: Array("base".utf8))
        _ = baseResult
        // 0x80 0x7f encodes a distance of 255, which is beyond the pack start.
        badOfsBuilder.addRawOfsDelta(encodedOffset: [0x80, 0x7f], delta: delta)
        let badOfsPack = badOfsBuilder.finish()
        let (badOfsStore, badOfsDir) = makeStore("bad-ofs")
        defer { try? FileManager.default.removeItem(atPath: badOfsDir) }
        XCTAssertThrowsError(try ingestPack(badOfsPack, into: badOfsStore))

        let badDeltaBuilder = TestPackBuilder()
        let base = badDeltaBuilder.addBase(typeCode: 3, data: Array("base".utf8))
        let malformedDelta: [UInt8] = [0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80]
        badDeltaBuilder.addOfsDelta(baseOffset: base.offset, delta: malformedDelta)
        let badDeltaPack = badDeltaBuilder.finish()
        let (badStore, badDir) = makeStore("malformed-delta")
        defer { try? FileManager.default.removeItem(atPath: badDir) }
        XCTAssertThrowsError(try ingestPack(badDeltaPack, into: badStore))

        // Truncated compressed stream: remove the last byte before the trailer
        // and recompute the trailer so checksum validation passes.
        let truncBuilder = TestPackBuilder()
        truncBuilder.addBase(typeCode: 3, data: Array("payload payload payload".utf8))
        var truncPack = truncBuilder.finish()
        var truncBody = Array(truncPack.dropLast(20))
        truncBody.removeLast()
        truncPack = truncBody + GitHash.sha1(truncBody)
        let (truncStore, truncDir) = makeStore("truncated-entry")
        defer { try? FileManager.default.removeItem(atPath: truncDir) }
        XCTAssertThrowsError(try ingestPack(truncPack, into: truncStore))
    }

    func testIngestPackQuarantineRollsBackPublishedObjectsOnPublishFailure() throws {
        let firstBytes = Array("first new quarantine blob\n".utf8)
        let existingBytes = Array("existing quarantine blob\n".utf8)
        let firstOid = GitHash.objectID(type: "blob", bytes: firstBytes)
        var blockedBytes: [UInt8] = []
        var attempt = 0
        repeat {
            blockedBytes = Array("blocked quarantine blob \(attempt)\n".utf8)
            attempt += 1
        } while GitHash.objectID(type: "blob", bytes: blockedBytes).prefix(2) == firstOid.prefix(2)
        let blockedOid = GitHash.objectID(type: "blob", bytes: blockedBytes)

        let builder = TestPackBuilder()
        builder.addBase(typeCode: 3, data: firstBytes)
        let existing = builder.addBase(typeCode: 3, data: existingBytes)
        builder.addBase(typeCode: 3, data: blockedBytes)
        let pack = builder.finish()

        let (store, dir) = makeStore("quarantine-rollback")
        let blockedParent = store.objectsDir
            .appendingPathComponent(String(blockedOid.prefix(2)), isDirectory: true)
        defer {
            _ = chmod(blockedParent.path, mode_t(0o755))
            try? FileManager.default.removeItem(atPath: dir)
        }
        _ = try store.writeObject(type: "blob", data: Data(existingBytes))
        let staleQuarantine = store.objectsDir.appendingPathComponent(
            ".kestrel-quarantine-999999-stale", isDirectory: true)
        try FileManager.default.createDirectory(
            at: staleQuarantine, withIntermediateDirectories: true)
        try Data("stale\n".utf8).write(
            to: staleQuarantine.appendingPathComponent("leftover"))
        try FileManager.default.createDirectory(
            at: blockedParent, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(blockedParent.path, mode_t(0o555)), 0)

        XCTAssertThrowsError(try ingestPack(pack, into: store))

        // The first new object was published before the blocked one failed;
        // rollback must remove it, preserve pre-existing objects, leave the
        // blocked path non-regular, and remove the quarantine directory.
        let firstDest = store.objectsDir
            .appendingPathComponent(String(firstOid.prefix(2)), isDirectory: true)
            .appendingPathComponent(String(firstOid.dropFirst(2)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstDest.path))
        XCTAssertFalse(store.hasObject(firstOid))
        XCTAssertEqual(Array(try store.readObject(existing.oid).data), existingBytes)
        let blockedDest = blockedParent.appendingPathComponent(
            String(blockedOid.dropFirst(2)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: blockedDest.path))
        let entries = try FileManager.default.contentsOfDirectory(
            atPath: store.objectsDir.path)
        XCTAssertFalse(entries.contains { $0.hasPrefix(".kestrel-quarantine-") })
    }

    func testIngestPackCancellationAfterResolutionLeavesNoObjects() throws {
        let baseBytes = Array("base for quarantine cancel\n".utf8)
        let builder = TestPackBuilder()
        let base = builder.addBase(typeCode: 3, data: baseBytes)
        builder.addRefDelta(
            baseOid: base.oid,
            delta: insertDelta(
                baseSize: baseBytes.count,
                target: Array("derived quarantine cancel\n".utf8)))
        let pack = builder.finish()
        let (store, dir) = makeStore("quarantine-cancel")
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let cancel = CancelToken()
        XCTAssertThrowsError(
            try ingestPack(pack, into: store, cancel: cancel) { event in
                if event.phase == "resolving deltas",
                   let current = event.current,
                   let maximum = event.maximum,
                   current == maximum
                {
                    cancel.cancel()
                }
            }
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertFalse(store.hasObject(base.oid))
        let entries = try FileManager.default.contentsOfDirectory(
            atPath: store.objectsDir.path)
        XCTAssertFalse(entries.contains { $0.hasPrefix(".kestrel-quarantine-") })
    }

    // core/crates/git/src/transport.rs (cancel/progress hooks during pack receipt)
    func testIngestPackHonoursCancellationAndReportsProgress() throws {
        let builder = TestPackBuilder()
        let base = builder.addBase(typeCode: 3, data: Array("base blob".utf8))
        builder.addRefDelta(
            baseOid: base.oid,
            delta: insertDelta(baseSize: 9, target: Array("derived blob".utf8)))
        let pack = builder.finish()

        let (store, dir) = makeStore("progress")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var events: [ProgressEvent] = []
        _ = try ingestPack(pack, into: store) { events.append($0) }
        XCTAssertTrue(events.contains { $0.phase == "receiving pack" && $0.maximum == 2 })
        XCTAssertTrue(events.contains { $0.phase == "resolving deltas" && $0.maximum == 1 })

        let cancelled = CancelToken()
        cancelled.cancel()
        let (cancelStore, cancelDir) = makeStore("cancelled")
        defer { try? FileManager.default.removeItem(atPath: cancelDir) }
        XCTAssertThrowsError(try ingestPack(pack, into: cancelStore, cancel: cancelled)) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }

        let midCancel = CancelToken()
        let (midStore, midDir) = makeStore("mid-cancel")
        defer { try? FileManager.default.removeItem(atPath: midDir) }
        XCTAssertThrowsError(
            try ingestPack(pack, into: midStore, cancel: midCancel) { event in
                if event.phase == "receiving pack" { midCancel.cancel() }
            }
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
    }

    // core/crates/git/src/transport.rs (adversarial delta output bounds)
    func testApplyDeltaRejectsOversizedTargetBeforeReserve() throws {
        let base = Array("abc".utf8)
        let oversizedTarget = (1 << 30) + 1
        let delta = deltaVarint(base.count) + deltaVarint(oversizedTarget)
        XCTAssertThrowsError(try GitObjectStore.applyDelta(base: Data(base), delta: Data(delta))) {
            error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("exceeds"), message)
            XCTAssertTrue(message.contains("limit"), message)
        }

        // Overflowing header varints must fail cleanly rather than trap or wrap.
        let overflowing = [UInt8](repeating: 0xff, count: 10) + [0x00]
        XCTAssertThrowsError(
            try GitObjectStore.applyDelta(base: Data(base), delta: Data(overflowing)))
    }

    func testApplyDeltaRejectsRepeatedCopyOrInsertBeyondDeclaredTarget() throws {
        let base = Array("0123456789".utf8)
        // Target says 8 bytes, but two 5-byte copies would produce 10.
        let copyDelta: [UInt8] = deltaVarint(base.count) + deltaVarint(8) + [
            0x80 | 0x10, 5,
            0x80 | 0x10, 5,
        ]
        XCTAssertThrowsError(
            try GitObjectStore.applyDelta(base: Data(base), delta: Data(copyDelta))
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("target"), message)
        }

        // Insert command would append past the declared target size.
        let insertOverTarget: [UInt8] = deltaVarint(3) + deltaVarint(2) + [3, 0x61, 0x62, 0x63]
        XCTAssertThrowsError(
            try GitObjectStore.applyDelta(
                base: Data(Array("abc".utf8)), delta: Data(insertOverTarget))
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("target"), message)
        }
    }

    func testApplyDeltaRejectsTruncatedCommandsAndHeaders() throws {
        let base = Data(Array("hello".utf8))
        let truncatedHeader: [UInt8] = [0x80]
        XCTAssertThrowsError(try GitObjectStore.applyDelta(base: base, delta: Data(truncatedHeader))) {
            error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("truncated"), message)
        }

        let truncatedCopy: [UInt8] = deltaVarint(5) + deltaVarint(5) + [0x80 | 0x10]
        XCTAssertThrowsError(try GitObjectStore.applyDelta(base: base, delta: Data(truncatedCopy))) {
            error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("truncated"), message)
        }

        let truncatedInsert: [UInt8] = deltaVarint(3) + deltaVarint(3) + [5, 0x61, 0x62]
        XCTAssertThrowsError(
            try GitObjectStore.applyDelta(
                base: Data(Array("abc".utf8)), delta: Data(truncatedInsert))
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("truncated"), message)
        }

        // Well-formed header whose commands end before reaching target size.
        let shortDelta: [UInt8] = deltaVarint(5) + deltaVarint(5)
        XCTAssertThrowsError(try GitObjectStore.applyDelta(base: base, delta: Data(shortDelta)))
    }

    func testApplyDeltaAcceptsValidExactBoundaryOutputs() throws {
        let baseBytes = Array("hello".utf8)
        let exactCopy = deltaVarint(baseBytes.count) + deltaVarint(baseBytes.count) + [
            0x80 | 0x10, UInt8(baseBytes.count),
        ]
        XCTAssertEqual(
            Array(try GitObjectStore.applyDelta(base: Data(baseBytes), delta: Data(exactCopy))),
            baseBytes)

        let inserted = insertDelta(baseSize: 3, target: Array("xyz".utf8))
        XCTAssertEqual(
            Array(try GitObjectStore.applyDelta(
                base: Data(Array("abc".utf8)), delta: Data(inserted))),
            Array("xyz".utf8))

        // Copy then insert exactly fills the declared target.
        let copyThenInsert: [UInt8] = deltaVarint(baseBytes.count) + deltaVarint(8) + [
            0x80 | 0x10, 5,
            3, 0x21, 0x21, 0x21,
        ]
        XCTAssertEqual(
            Array(try GitObjectStore.applyDelta(
                base: Data(baseBytes), delta: Data(copyThenInsert))),
            Array("hello!!!".utf8))

        // Empty base -> empty target is a valid boundary.
        let empty = deltaVarint(0) + deltaVarint(0)
        XCTAssertEqual(
            Array(try GitObjectStore.applyDelta(base: Data(), delta: Data(empty))), [])
    }

    func testApplyDeltaEnforcesExpansionLimit() throws {
        let base = [UInt8](repeating: 0x61, count: 255)
        // Four 2-byte copy commands each replicate the 255-byte base.
        var delta = deltaVarint(base.count) + deltaVarint(1020)
        for _ in 0..<4 {
            delta += [0x80 | 0x10, 0xff]
        }
        let expanded = try GitObjectStore.applyDelta(
            base: Data(base), delta: Data(delta), maxTargetSize: 4096, maxExpansion: 128)
        XCTAssertEqual(expanded.count, 1020)

        XCTAssertThrowsError(
            try GitObjectStore.applyDelta(
                base: Data(base), delta: Data(delta), maxTargetSize: 4096, maxExpansion: 1)
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("expansion"), message)
        }
    }

    func testIngestPackBoundsClaimedSizesTotalsDepthAndPackBytes() throws {
        // A huge claimed entry size with a tiny compressed stream must not
        // preallocate the claimed size and must still be rejected quickly.
        var raw = Array("PACK".utf8) + [0, 0, 0, 2, 0, 0, 0, 1]
        writePackHeader(typeCode: 3, size: UInt64(packMaxObjectSize), into: &raw)
        raw.append(contentsOf: GitZlib.deflate(Array("a".utf8)))
        let claimedPack = raw + GitHash.sha1(raw)
        let (claimedStore, claimedDir) = makeStore("claimed-size")
        defer { try? FileManager.default.removeItem(atPath: claimedDir) }
        let claimedStart = Date()
        XCTAssertThrowsError(try ingestPack(claimedPack, into: claimedStore)) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("inflate"), message)
        }
        XCTAssertLessThan(Date().timeIntervalSince(claimedStart), 1.0)

        let smallLimits = PackIngestLimits(
            maxPackBytes: 10_000,
            maxObjectSize: 100,
            maxTotalEntryBytes: 100,
            maxTotalResolvedBytes: 1_000,
            maxObjectCount: 10,
            maxDeltaDepth: 10,
            maxDeltaExpansion: 128)
        let entryBuilder = TestPackBuilder()
        entryBuilder.addBase(typeCode: 3, data: [UInt8](repeating: 0x61, count: 60))
        entryBuilder.addBase(typeCode: 3, data: [UInt8](repeating: 0x62, count: 60))
        let entryPack = entryBuilder.finish()
        let (entryStore, entryDir) = makeStore("total-entry")
        defer { try? FileManager.default.removeItem(atPath: entryDir) }
        XCTAssertThrowsError(
            try ingestPack(entryPack, into: entryStore, limits: smallLimits)
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("entry") || message.contains("total"), message)
        }

        let resolvedLimits = PackIngestLimits(
            maxPackBytes: 10_000,
            maxObjectSize: 100,
            maxTotalEntryBytes: 1_000,
            maxTotalResolvedBytes: 100,
            maxObjectCount: 10,
            maxDeltaDepth: 10,
            maxDeltaExpansion: 128)
        let resolvedBuilder = TestPackBuilder()
        let base = resolvedBuilder.addBase(
            typeCode: 3, data: [UInt8](repeating: 0x61, count: 60))
        resolvedBuilder.addRefDelta(
            baseOid: base.oid,
            delta: insertDelta(
                baseSize: 60, target: [UInt8](repeating: 0x62, count: 60)))
        let resolvedPack = resolvedBuilder.finish()
        let (resolvedStore, resolvedDir) = makeStore("total-resolved")
        defer { try? FileManager.default.removeItem(atPath: resolvedDir) }
        XCTAssertThrowsError(
            try ingestPack(resolvedPack, into: resolvedStore, limits: resolvedLimits)
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("resolved") || message.contains("total"), message)
        }

        let depthBuilder = TestPackBuilder()
        let depthBase = depthBuilder.addBase(typeCode: 3, data: Array("aaaa".utf8))
        let oid1 = GitHash.objectID(type: "blob", bytes: Array("bbbb".utf8))
        depthBuilder.addRefDelta(
            baseOid: depthBase.oid,
            delta: insertDelta(baseSize: 4, target: Array("bbbb".utf8)))
        let oid2 = GitHash.objectID(type: "blob", bytes: Array("cccc".utf8))
        depthBuilder.addRefDelta(
            baseOid: oid1,
            delta: insertDelta(baseSize: 4, target: Array("cccc".utf8)))
        let oid3 = GitHash.objectID(type: "blob", bytes: Array("dddd".utf8))
        depthBuilder.addRefDelta(
            baseOid: oid2,
            delta: insertDelta(baseSize: 4, target: Array("dddd".utf8)))
        let depthPack = depthBuilder.finish()
        let depthTwo = PackIngestLimits(
            maxPackBytes: 10_000,
            maxObjectSize: 100,
            maxTotalEntryBytes: 1_000,
            maxTotalResolvedBytes: 1_000,
            maxObjectCount: 10,
            maxDeltaDepth: 2,
            maxDeltaExpansion: 128)
        let (depthStore, depthDir) = makeStore("delta-depth")
        defer { try? FileManager.default.removeItem(atPath: depthDir) }
        XCTAssertThrowsError(
            try ingestPack(depthPack, into: depthStore, limits: depthTwo)
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("depth"), message)
        }

        let depthThree = PackIngestLimits(
            maxPackBytes: 10_000,
            maxObjectSize: 100,
            maxTotalEntryBytes: 1_000,
            maxTotalResolvedBytes: 1_000,
            maxObjectCount: 10,
            maxDeltaDepth: 3,
            maxDeltaExpansion: 128)
        let (depthOKStore, depthOKDir) = makeStore("delta-depth-ok")
        defer { try? FileManager.default.removeItem(atPath: depthOKDir) }
        _ = try ingestPack(depthPack, into: depthOKStore, limits: depthThree)
        XCTAssertEqual(Array(try depthOKStore.readObject(oid3).data), Array("dddd".utf8))

        let packLimit = PackIngestLimits(
            maxPackBytes: 20,
            maxObjectSize: 100,
            maxTotalEntryBytes: 100,
            maxTotalResolvedBytes: 100,
            maxObjectCount: 10,
            maxDeltaDepth: 10,
            maxDeltaExpansion: 128)
        let (packStore, packDir) = makeStore("pack-bytes")
        defer { try? FileManager.default.removeItem(atPath: packDir) }
        XCTAssertThrowsError(
            try ingestPack(entryPack, into: packStore, limits: packLimit)
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("packfile") || message.contains("exceeds"), message)
        }
    }

    func testThinRefDeltaExternalBaseRespectsLimitsAndBudgets() throws {
        // Tiny delta whose thin REF_DELTA base is a large local object.
        let oversizedBase = [UInt8](repeating: 0x61, count: 256)
        let oversizedBaseOid = GitHash.objectID(type: "blob", bytes: oversizedBase)
        let tinyDelta = copyPrefixDelta(baseSize: oversizedBase.count, size: 4)
        let targetOid = GitHash.objectID(type: "blob", bytes: Array(oversizedBase.prefix(4)))
        let oversizedBuilder = TestPackBuilder()
        oversizedBuilder.addRefDelta(baseOid: oversizedBaseOid, delta: tinyDelta)
        let oversizedPack = oversizedBuilder.finish()

        let objectLimit = PackIngestLimits(
            maxPackBytes: 10_000,
            maxObjectSize: 100,
            maxTotalEntryBytes: 1_000,
            maxTotalResolvedBytes: 1_000,
            maxObjectCount: 10,
            maxDeltaDepth: 10,
            maxDeltaExpansion: 128)
        let (objectStore, objectDir) = makeStore("thin-oversized-object")
        defer { try? FileManager.default.removeItem(atPath: objectDir) }
        _ = try objectStore.writeBlob(oversizedBase)
        XCTAssertThrowsError(
            try ingestPack(oversizedPack, into: objectStore, limits: objectLimit)
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("base"), message)
            XCTAssertTrue(message.contains("exceed") || message.contains("limit"), message)
        }
        XCTAssertFalse(objectStore.hasObject(targetOid))

        let totalLimit = PackIngestLimits(
            maxPackBytes: 10_000,
            maxObjectSize: 1_000,
            maxTotalEntryBytes: 1_000,
            maxTotalResolvedBytes: 100,
            maxObjectCount: 10,
            maxDeltaDepth: 10,
            maxDeltaExpansion: 128)
        let (totalStore, totalDir) = makeStore("thin-oversized-total")
        defer { try? FileManager.default.removeItem(atPath: totalDir) }
        _ = try totalStore.writeBlob(oversizedBase)
        XCTAssertThrowsError(
            try ingestPack(oversizedPack, into: totalStore, limits: totalLimit)
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(
                message.contains("base") || message.contains("total"), message)
        }
        XCTAssertFalse(totalStore.hasObject(targetOid))

        // Valid below-cap thin external base: 60-byte base + 20-byte delta output.
        let base60 = [UInt8](repeating: 0x62, count: 60)
        let base60Oid = GitHash.objectID(type: "blob", bytes: base60)
        let target20 = Array("12345678901234567890".utf8)
        let target20Oid = GitHash.objectID(type: "blob", bytes: target20)
        let validBuilder = TestPackBuilder()
        validBuilder.addRefDelta(
            baseOid: base60Oid, delta: insertDelta(baseSize: 60, target: target20))
        let validPack = validBuilder.finish()
        let validLimits = PackIngestLimits(
            maxPackBytes: 10_000,
            maxObjectSize: 100,
            maxTotalEntryBytes: 1_000,
            maxTotalResolvedBytes: 100,
            maxObjectCount: 10,
            maxDeltaDepth: 10,
            maxDeltaExpansion: 128)
        let (validStore, validDir) = makeStore("thin-valid")
        defer { try? FileManager.default.removeItem(atPath: validDir) }
        _ = try validStore.writeBlob(base60)
        let summary = try ingestPack(validPack, into: validStore, limits: validLimits)
        XCTAssertEqual(summary.deltaCount, 1)
        XCTAssertEqual(Array(try validStore.readObject(target20Oid).data), target20)

        // base60 + target60 exceeds the 100-byte total resolved budget.
        let target60 = [UInt8](repeating: 0x63, count: 60)
        let overBuilder = TestPackBuilder()
        overBuilder.addRefDelta(
            baseOid: base60Oid, delta: insertDelta(baseSize: 60, target: target60))
        let overPack = overBuilder.finish()
        let (overStore, overDir) = makeStore("thin-over-total")
        defer { try? FileManager.default.removeItem(atPath: overDir) }
        _ = try overStore.writeBlob(base60)
        XCTAssertThrowsError(
            try ingestPack(overPack, into: overStore, limits: validLimits)
        )
    }

    func testPackedDeltaExternalBaseUsesBoundedInspectionAndLimits() throws {
        // Local packed OFS_DELTA object as a thin-pack external base.
        let storeDir = makeTempDir("packed-delta-base")
        defer { try? FileManager.default.removeItem(atPath: storeDir) }
        let baseBytes = [UInt8](repeating: 0x61, count: 100)
        let baseTarget = Array(baseBytes.prefix(50))
        let builder = TestPackBuilder()
        let base = builder.addBase(typeCode: 3, data: baseBytes)
        let deltaOffset = builder.addOfsDelta(
            baseOffset: base.offset,
            delta: copyPrefixDelta(baseSize: baseBytes.count, size: baseTarget.count))
        let pack = builder.finish()
        let deltaBaseOid = GitHash.objectID(type: "blob", bytes: baseTarget)
        try writePackWithIndexV2(
            pack: pack,
            entries: [(base.oid, base.offset), (deltaBaseOid, deltaOffset)],
            storeDir: storeDir,
            name: "pack-packed-base")
        let store = GitObjectStore(objectsDir: storeDir)
        XCTAssertTrue(store.hasObject(deltaBaseOid))
        XCTAssertEqual(try store.objectSize(deltaBaseOid), baseTarget.count)
        XCTAssertEqual(try store.objectSize(base.oid), baseBytes.count)
        XCTAssertEqual(Array(try store.readObject(deltaBaseOid).data), baseTarget)

        let targetBytes = Array("0123456789".utf8)
        let targetOid = GitHash.objectID(type: "blob", bytes: targetBytes)
        let thinBuilder = TestPackBuilder()
        thinBuilder.addRefDelta(
            baseOid: deltaBaseOid,
            delta: insertDelta(baseSize: baseTarget.count, target: targetBytes))
        let thinPack = thinBuilder.finish()

        let tooSmall = PackIngestLimits(
            maxPackBytes: 10_000,
            maxObjectSize: 40,
            maxTotalEntryBytes: 1_000,
            maxTotalResolvedBytes: 1_000,
            maxObjectCount: 10,
            maxDeltaDepth: 10,
            maxDeltaExpansion: 128)
        XCTAssertThrowsError(
            try ingestPack(thinPack, into: store, limits: tooSmall)
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("external base"), message)
            XCTAssertTrue(message.contains("exceed") || message.contains("limit"), message)
        }
        XCTAssertFalse(store.hasObject(targetOid))

        let validLimits = PackIngestLimits(
            maxPackBytes: 10_000,
            maxObjectSize: 60,
            maxTotalEntryBytes: 1_000,
            maxTotalResolvedBytes: 100,
            maxObjectCount: 10,
            maxDeltaDepth: 10,
            maxDeltaExpansion: 128)
        let summary = try ingestPack(thinPack, into: store, limits: validLimits)
        XCTAssertEqual(summary.deltaCount, 1)
        XCTAssertEqual(Array(try store.readObject(targetOid).data), targetBytes)

        // A packed delta entry with a huge declared inflated size must only
        // stream the two header varints for size inspection, not preallocate
        // the declared size or hydrate the full delta stream.
        let hugeDir = makeTempDir("packed-delta-huge-declared")
        defer { try? FileManager.default.removeItem(atPath: hugeDir) }
        var raw = Array("PACK".utf8) + [0, 0, 0, 2, 0, 0, 0, 1]
        let entryOffset = UInt64(raw.count)
        writePackHeader(typeCode: 7, size: UInt64(packMaxObjectSize), into: &raw)
        raw.append(contentsOf: [UInt8](repeating: 0, count: 20))
        raw.append(contentsOf: GitZlib.deflate(deltaVarint(100) + deltaVarint(7)))
        let hugePack = raw + GitHash.sha1(raw)
        let hugeOid = GitHash.objectID(type: "blob", bytes: [0x7a])
        try writePackWithIndexV2(
            pack: hugePack,
            entries: [(hugeOid, entryOffset)],
            storeDir: hugeDir,
            name: "pack-huge-declared")
        let hugeStore = GitObjectStore(objectsDir: hugeDir)
        let inspectStart = Date()
        XCTAssertEqual(try hugeStore.objectSize(hugeOid), 7)
        XCTAssertLessThan(Date().timeIntervalSince(inspectStart), 1.0)
    }

    func testAlternateStoreThinExternalBaseEnforcesCapsAndWorks() throws {
        let primaryDir = makeTempDir("thin-alt-primary")
        let alternateDir = makeTempDir("thin-alt-objects")
        defer {
            try? FileManager.default.removeItem(atPath: primaryDir)
            try? FileManager.default.removeItem(atPath: alternateDir)
        }
        let alternateStore = GitObjectStore(objectsDir: alternateDir)
        let base60 = [UInt8](repeating: 0x62, count: 60)
        let base60Oid = try alternateStore.writeBlob(base60)
        let infoDir = primaryDir + "/info"
        try FileManager.default.createDirectory(atPath: infoDir, withIntermediateDirectories: true)
        try Data((alternateDir + "\n").utf8).write(
            to: URL(fileURLWithPath: infoDir + "/alternates"))
        let primaryStore = GitObjectStore(objectsDir: primaryDir)
        XCTAssertTrue(primaryStore.hasObject(base60Oid))

        let targetBytes = Array("alternate-thin".utf8)
        let targetOid = GitHash.objectID(type: "blob", bytes: targetBytes)
        let builder = TestPackBuilder()
        builder.addRefDelta(
            baseOid: base60Oid,
            delta: insertDelta(baseSize: base60.count, target: targetBytes))
        let thinPack = builder.finish()
        let validLimits = PackIngestLimits(
            maxPackBytes: 10_000,
            maxObjectSize: 100,
            maxTotalEntryBytes: 1_000,
            maxTotalResolvedBytes: 100,
            maxObjectCount: 10,
            maxDeltaDepth: 10,
            maxDeltaExpansion: 128)
        _ = try ingestPack(thinPack, into: primaryStore, limits: validLimits)
        XCTAssertEqual(Array(try primaryStore.readObject(targetOid).data), targetBytes)

        let oversized = [UInt8](repeating: 0x63, count: 256)
        let oversizedOid = try alternateStore.writeBlob(oversized)
        let largeBuilder = TestPackBuilder()
        largeBuilder.addRefDelta(
            baseOid: oversizedOid,
            delta: copyPrefixDelta(baseSize: oversized.count, size: 4))
        let largePack = largeBuilder.finish()
        let (rejectStore, rejectDir) = makeStore("thin-alt-reject")
        defer { try? FileManager.default.removeItem(atPath: rejectDir) }
        let rejectInfo = rejectDir + "/info"
        try FileManager.default.createDirectory(atPath: rejectInfo, withIntermediateDirectories: true)
        try Data((alternateDir + "\n").utf8).write(
            to: URL(fileURLWithPath: rejectInfo + "/alternates"))
        let rejectPrimary = GitObjectStore(objectsDir: rejectDir)
        let limits40 = PackIngestLimits(
            maxPackBytes: 10_000,
            maxObjectSize: 40,
            maxTotalEntryBytes: 1_000,
            maxTotalResolvedBytes: 1_000,
            maxObjectCount: 10,
            maxDeltaDepth: 10,
            maxDeltaExpansion: 128)
        XCTAssertThrowsError(
            try ingestPack(largePack, into: rejectPrimary, limits: limits40)
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("external base"), message)
        }
        _ = rejectStore
    }

    func testRepeatedExternalThinBaseIsChargedOnce() throws {
        let (store, dir) = makeStore("thin-repeat-base")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let base60 = [UInt8](repeating: 0x64, count: 60)
        _ = try store.writeBlob(base60)
        let baseOid = GitHash.objectID(type: "blob", bytes: base60)
        let targetA = Array("12345678901234567890".utf8)
        let targetB = Array("abcdefghijklmnopqrst".utf8)
        let builder = TestPackBuilder()
        builder.addRefDelta(
            baseOid: baseOid, delta: insertDelta(baseSize: 60, target: targetA))
        builder.addRefDelta(
            baseOid: baseOid, delta: insertDelta(baseSize: 60, target: targetB))
        let pack = builder.finish()
        let limits = PackIngestLimits(
            maxPackBytes: 10_000,
            maxObjectSize: 100,
            maxTotalEntryBytes: 1_000,
            maxTotalResolvedBytes: 100,
            maxObjectCount: 10,
            maxDeltaDepth: 10,
            maxDeltaExpansion: 128)
        let summary = try ingestPack(pack, into: store, limits: limits)
        XCTAssertEqual(summary.deltaCount, 2)
        XCTAssertEqual(
            Array(try store.readObject(GitHash.objectID(type: "blob", bytes: targetA)).data),
            targetA)
        XCTAssertEqual(
            Array(try store.readObject(GitHash.objectID(type: "blob", bytes: targetB)).data),
            targetB)
    }

    func testHexOidValidationUsesUTF8BytesNotGraphemeCount() {
        let combining = String(repeating: "a", count: 39) + "a\u{0301}"
        XCTAssertEqual(combining.count, 40)
        XCTAssertNotEqual(combining.utf8.count, 40)
        XCTAssertFalse(GitHash.isHexOid(combining))
        XCTAssertNil(GitHash.hexToBytes(combining))
        XCTAssertNil(GitHash.hexToData(combining))

        let (store, dir) = makeStore("hex-utf8")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        XCTAssertFalse(store.hasObject(combining))
        XCTAssertThrowsError(try store.readObject(combining))

        XCTAssertFalse(GitHash.isHexOid(String(repeating: "a", count: 39)))
        XCTAssertFalse(GitHash.isHexOid(String(repeating: "a", count: 41)))
        XCTAssertFalse(GitHash.isHexOid(String(repeating: "é", count: 40)))
        XCTAssertFalse(GitHash.isHexOid(String(repeating: "g", count: 40)))
        XCTAssertTrue(GitHash.isHexOid(String(repeating: "a", count: 40)))
        XCTAssertTrue(GitHash.isHexOid(String(repeating: "A", count: 40)))
    }
}
