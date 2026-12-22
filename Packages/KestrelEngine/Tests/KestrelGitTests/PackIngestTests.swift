import XCTest
import Foundation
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
}
