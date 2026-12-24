import XCTest
import Foundation
import KestrelSSH
@testable import KestrelGit

final class TransportHardeningTests: XCTestCase {
    func testUploadPackDecoderHandlesFlushThenSplitRawPackAndLargeChunks() throws {
        let pack = Array("PACK".utf8) + pseudoRandomBytes(count: 70_000)
        let response = try encodePktLine("NAK\n") + flushPktLine + pack
        let packStart = response.count - pack.count
        // Split after the flush and at every byte of the first raw PACK
        // magic bytes (the chunk-boundary case that used to finish early).
        for split in 0...4 {
            var decoder = UploadPackStreamDecoder()
            try decoder.feed(Array(response[..<(packStart + split)]))
            try decoder.feed(Array(response[(packStart + split)...]))
            let parsed = try decoder.finish()
            XCTAssertEqual(parsed.pack, pack, "split offset \\(split)")
            XCTAssertEqual(parsed.acknowledgements, ["NAK"])
        }

        // Flush immediately followed by raw PACK (no preceding ack line),
        // split across the first magic bytes.
        let flushThenPack = flushPktLine + pack
        for split in 0...4 {
            var decoder = UploadPackStreamDecoder()
            let boundary = flushPktLine.count + split
            try decoder.feed(Array(flushThenPack[..<boundary]))
            try decoder.feed(Array(flushThenPack[boundary...]))
            XCTAssertEqual(try decoder.finish().pack, pack, "flush+pack split \(split)")
        }

        // One-byte chunks across the whole response, including flush + PACK.
        var byteDecoder = UploadPackStreamDecoder()
        for byte in response {
            try byteDecoder.feed([byte])
        }
        XCTAssertEqual(try byteDecoder.finish().pack, pack)

        // A flush followed by only a partial magic prefix is truncated at EOF.
        var partial = UploadPackStreamDecoder()
        try partial.feed(try encodePktLine("NAK\n") + flushPktLine + Array("PA".utf8))
        XCTAssertThrowsError(try partial.finish()) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \\(error)")
            }
            XCTAssertTrue(message.contains("truncated"), message)
        }

        // Large direct raw pack and large sideband packet in a single feed.
        let direct = Array("PACK".utf8) + pseudoRandomBytes(count: 200_000, seed: 7)
        var directDecoder = UploadPackStreamDecoder()
        try directDecoder.feed(direct)
        XCTAssertEqual(try directDecoder.finish().pack, direct)

        let sidebandPack = pseudoRandomBytes(count: 30_000, seed: 9)
        var sidebandBody: [UInt8] = []
        var offset = 0
        while offset < sidebandPack.count {
            let end = min(offset + 4_000, sidebandPack.count)
            sidebandBody.append(contentsOf: try encodePktLine([1] + Array(sidebandPack[offset..<end])))
            offset = end
        }
        sidebandBody.append(contentsOf: flushPktLine)
        let side = try parseUploadPackResponse(sidebandBody)
        XCTAssertEqual(side.pack, sidebandPack)
    }

    func testUploadPackDecoderRejectsDrainedSidebandWithoutFlush() throws {
        let pack = Array("PACK-sideband-flush-check".utf8)
        let unflushed = try encodePktLine([1] + pack)
        var decoder = UploadPackStreamDecoder()
        try decoder.feed(unflushed)
        XCTAssertThrowsError(try decoder.finish()) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \\(error)")
            }
            XCTAssertTrue(message.contains("flush"), message)
        }

        var valid = UploadPackStreamDecoder()
        try valid.feed(unflushed + flushPktLine)
        let parsed = try valid.finish()
        XCTAssertEqual(parsed.pack, pack)

        // Raw pack after NAK without a terminating flush remains valid (EOF
        // terminates raw pack delivery).
        let raw = Array("PACK-raw-no-flush".utf8)
        let rawBody = try encodePktLine("NAK\n") + raw
        var rawDecoder = UploadPackStreamDecoder()
        try rawDecoder.feed(rawBody)
        XCTAssertEqual(try rawDecoder.finish().pack, raw)
    }

    func testSSHDurationClampsHugeFiniteValuesAndHandlesNonFiniteZero() {
        XCTAssertEqual(sshDuration(0), .zero)
        XCTAssertEqual(sshDuration(-1), .zero)
        XCTAssertEqual(sshDuration(-0.0), .zero)
        XCTAssertEqual(sshDuration(.infinity), .zero)
        XCTAssertEqual(sshDuration(-.infinity), .zero)
        XCTAssertEqual(sshDuration(.nan), .zero)
        XCTAssertEqual(sshDuration(1), .seconds(1))
        XCTAssertEqual(sshDuration(0.5), .milliseconds(500))
        XCTAssertEqual(sshDuration(1e-12), .nanoseconds(1))

        let huge = sshDuration(.greatestFiniteMagnitude)
        let big = sshDuration(1e30)
        let boundary = sshDuration(Double(Int64.max))
        for value in [huge, big, boundary] {
            XCTAssertGreaterThan(value, .seconds(1))
            XCTAssertLessThan(value, .seconds(Int64.max))
        }
    }

    func testHostKeyVerifierRejectsMismatchedHostOrPortWithoutProviderCall() throws {
        let hostKey = try SSHHostKey(ed25519PublicKey: [UInt8](repeating: 9, count: 32))
        let fingerprint = hostKey.fingerprint
        let provider = SSHTestAuthProvider(
            keyData: nil, acceptedFingerprints: [fingerprint])
        let verifier = SSHAuthHostKeyVerifier(
            provider: provider, expectedHost: "Example.COM", expectedPort: 2222)

        XCTAssertFalse(try verifier.verify(host: "evil.example", port: 2222, key: hostKey))
        XCTAssertFalse(try verifier.verify(host: "example.com", port: 22, key: hostKey))
        XCTAssertTrue(provider.hostKeyChecks.isEmpty, "mismatch must not consult provider")
        XCTAssertEqual(verifier.checks, 2)
        XCTAssertTrue(verifier.didReject)
        XCTAssertEqual(verifier.lastCheckedFingerprint, fingerprint)

        XCTAssertTrue(try verifier.verify(host: "example.com", port: 2222, key: hostKey))
        XCTAssertEqual(provider.hostKeyChecks, [
            SSHHostKeyCheckRecord(host: "example.com", port: 2222, fingerprint: fingerprint),
        ])
        XCTAssertEqual(verifier.checks, 3)
    }

    func testSSHExtendedDataTypesOtherThanStderrAreIgnored() throws {
        let local = makeLocalCommitRepo(label: "hardening-extdata")
        let ad = try sshUploadAdvertisement(
            headOid: local.head,
            refs: [("refs/heads/main", local.head)])
        XCTAssertEqual(Array(ad.suffix(4)), flushPktLine)
        let env = SSHTestTransport()
        env.channel.enqueue(.data(Array(ad.dropLast(4))))
        env.channel.enqueue(.extendedData(type: 2, data: Array("NOISE-TYPE-2".utf8)))
        env.channel.enqueue(.extendedData(type: 1, data: Array("REAL-STDERR".utf8)))
        env.channel.enqueue(.exitStatus(1))
        env.channel.enqueue(.closed)
        let repo = try Repository.open(local.repo.dir, remoteTransport: env.transport)
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .url("ssh://git@example.com:2222/srv/ext.git"),
                options: RemoteOptions(
                    ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken()))
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("REAL-STDERR"), message)
            XCTAssertFalse(message.contains("NOISE-TYPE-2"), message)
        }
    }
}
