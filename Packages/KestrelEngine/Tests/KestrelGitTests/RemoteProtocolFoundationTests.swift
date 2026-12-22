import XCTest
import Foundation
@testable import KestrelGit

/// Pure smart-protocol/pkt-line foundation tests.
/// Ports the handshake and pack-receive contract that Rust delegated to
/// gix in core/crates/git/src/transport.rs (fetch handshake, ref
/// advertisement, sideband pack receipt) and core/crates/git/tests/transport.rs.
final class RemoteProtocolFoundationTests: XCTestCase {
    // core/crates/git/src/transport.rs (smart-protocol handshake/pack-receive)
    func testPktLineRoundTripAndSpecialPackets() throws {
        let dataLine = try encodePktLine("want abc\n")
        XCTAssertEqual(String(decoding: dataLine, as: UTF8.self), "000dwant abc\n")

        var parser = PktLineParser(dataLine + flushPktLine + delimPktLine + responseEndPktLine)
        XCTAssertEqual(try parser.next(), .data(Array("want abc\n".utf8)))
        XCTAssertEqual(try parser.next(), .flush)
        XCTAssertEqual(try parser.next(), .delim)
        XCTAssertEqual(try parser.next(), .responseEnd)
        XCTAssertNil(try parser.next())
        XCTAssertTrue(parser.remainingBytes.isEmpty)
    }

    func testPktLineParserHandlesIncrementalAppendAndTrailingRawBytes() throws {
        let first = try encodePktLine("ACK abc\n")
        let second = try encodePktLine("NAK\n")
        let rawPack = Array("PACK".utf8)
        var parser = PktLineParser()
        parser.append(Array(first.prefix(3)))
        XCTAssertNil(try parser.next())
        parser.append(Array(first.dropFirst(3)) + Array(second.prefix(2)))
        XCTAssertEqual(try parser.next(), .data(Array("ACK abc\n".utf8)))
        XCTAssertNil(try parser.next())
        parser.append(Array(second.dropFirst(2)) + rawPack)
        XCTAssertEqual(try parser.next(), .data(Array("NAK\n".utf8)))
        XCTAssertEqual(parser.remainingBytes, rawPack)
    }

    func testPktLineRejectsMalformedLengthsAndOversizePayload() throws {
        for bytes in [Array("zzzz".utf8), Array("0003".utf8)] {
            var parser = PktLineParser(bytes)
            XCTAssertThrowsError(try parser.next(), "expected malformed pkt-line error for \(bytes)")
        }
        XCTAssertThrowsError(try encodePktLine([UInt8](repeating: 0x61, count: 65_517)))
        var truncated = PktLineParser(Array("0005".utf8))
        XCTAssertNil(try truncated.next())
        var parser = PktLineParser(Array("0004".utf8))
        XCTAssertEqual(try parser.next(), .data([]))
    }

    // core/crates/git/src/transport.rs (gix protocol::handshake ref advertisement)
    func testParseSmartHTTPAdvertisementWithServiceHeaderCapabilitiesAndPeeledTags() throws {
        let body =
            try encodePktLine("# service=git-upload-pack\n")
            + flushPktLine
            + encodePktLine(
                "2dd7061abb741054a95af65aa5c92202001c455e HEAD\0multi_ack thin-pack side-band side-band-64k ofs-delta symref=HEAD:refs/heads/main object-format=sha1\n")
            + encodePktLine("2dd7061abb741054a95af65aa5c92202001c455e refs/heads/main\n")
            + encodePktLine("63ee45a4c99e7c510b41e495c7234abef538d106 refs/tags/v1\n")
            + encodePktLine("1111111111111111111111111111111111111111 refs/tags/v1^{}\n")
            + flushPktLine
        let ad = try parseSmartHTTPAdvertisement(body, expectedService: "git-upload-pack")
        XCTAssertEqual(ad.service, "git-upload-pack")
        XCTAssertEqual(ad.headOid, "2dd7061abb741054a95af65aa5c92202001c455e")
        XCTAssertEqual(ad.refs["refs/heads/main"], "2dd7061abb741054a95af65aa5c92202001c455e")
        XCTAssertEqual(ad.refs["refs/tags/v1"], "63ee45a4c99e7c510b41e495c7234abef538d106")
        XCTAssertNil(ad.refs["HEAD"])
        XCTAssertNil(ad.refs["refs/tags/v1^{}"])
        XCTAssertEqual(ad.peeledRefs["refs/tags/v1"], "1111111111111111111111111111111111111111")
        XCTAssertTrue(ad.capabilities.contains("side-band-64k"))
        XCTAssertTrue(ad.capabilities.contains("ofs-delta"))
        XCTAssertEqual(ad.symrefs["HEAD"], "refs/heads/main")
    }

    func testParseSmartHTTPAdvertisementEmptyRepositoryCapabilitiesLine() throws {
        let body =
            try encodePktLine("# service=git-upload-pack\n")
            + flushPktLine
            + encodePktLine(
                "0000000000000000000000000000000000000000 capabilities^{}\0side-band-64k ofs-delta\n")
            + flushPktLine
        let ad = try parseSmartHTTPAdvertisement(body, expectedService: "git-upload-pack")
        XCTAssertTrue(ad.refs.isEmpty)
        XCTAssertNil(ad.headOid)
        XCTAssertTrue(ad.capabilities.contains("side-band-64k"))
    }

    func testParseSmartHTTPAdvertisementRejectsWrongServiceAndMalformedRefs() throws {
        let wrongService = try encodePktLine("# service=git-receive-pack\n") + flushPktLine + flushPktLine
        XCTAssertThrowsError(try parseSmartHTTPAdvertisement(wrongService, expectedService: "git-upload-pack"))
        let malformed = try encodePktLine("not-an-oid refs/heads/main\n") + flushPktLine
        XCTAssertThrowsError(try parseSmartHTTPAdvertisement(malformed, expectedService: "git-upload-pack"))
        let missingFlush = try encodePktLine("2dd7061abb741054a95af65aa5c92202001c455e refs/heads/main\n")
        XCTAssertThrowsError(try parseRefAdvertisement(missingFlush))
    }

    // core/crates/git/src/transport.rs (fetch negotiation request)
    func testBuildUploadPackRequestNegotiatesCapabilitiesHavesAndDone() throws {
        let oidA = "2dd7061abb741054a95af65aa5c92202001c455e"
        let oidB = "63ee45a4c99e7c510b41e495c7234abef538d106"
        let have = "1111111111111111111111111111111111111111"
        let body = try buildUploadPackRequest(
            wants: [oidA, oidB],
            haves: [have],
            advertisedCapabilities: ["multi_ack", "thin-pack", "side-band-64k", "ofs-delta", "no-progress"])
        var parser = PktLineParser(body)
        var lines: [String] = []
        while let pkt = try parser.next() {
            switch pkt {
            case .data(let bytes):
                lines.append(String(decoding: bytes, as: UTF8.self))
            case .flush:
                lines.append("<flush>")
            case .delim:
                lines.append("<delim>")
            case .responseEnd:
                lines.append("<response-end>")
            }
        }
        XCTAssertEqual(lines, [
            "want \(oidA) side-band-64k thin-pack ofs-delta\n",
            "want \(oidB)\n",
            "<flush>",
            "have \(have)\n",
            "done\n",
        ])
        let noProgress = try buildUploadPackRequest(
            wants: [oidA],
            advertisedCapabilities: ["side-band", "no-progress"],
            includeProgress: false)
        XCTAssertTrue(String(decoding: noProgress, as: UTF8.self).contains("want \(oidA) side-band no-progress\n"))
        XCTAssertThrowsError(try buildUploadPackRequest(wants: [], advertisedCapabilities: []))
        XCTAssertThrowsError(try buildUploadPackRequest(wants: ["bad"], advertisedCapabilities: []))
    }

    // core/crates/git/src/transport.rs (gix receive of pack + sideband progress)
    func testParseUploadPackResponseDemuxesSidebandPackProgressAndAcks() throws {
        let pack = Array("PACK-fake-pack-bytes".utf8)
        let body =
            try encodePktLine("ACK 1111111111111111111111111111111111111111 common\n")
            + encodePktLine("NAK\n")
            + encodePktLine([2] + Array("Enumerating objects: 3, done.\n".utf8))
            + encodePktLine([2] + Array("Counting objects: 100% (3/3)\r".utf8))
            + encodePktLine([1] + Array(pack.prefix(5)))
            + encodePktLine([1] + Array(pack.dropFirst(5)))
            + flushPktLine
        var progress: [String] = []
        let response = try parseUploadPackResponse(body) { progress.append($0) }
        XCTAssertEqual(response.pack, pack)
        XCTAssertEqual(response.acknowledgements, [
            "ACK 1111111111111111111111111111111111111111 common", "NAK",
        ])
        XCTAssertEqual(progress, [
            "Enumerating objects: 3, done.", "Counting objects: 100% (3/3)",
        ])
        XCTAssertEqual(response.progress, progress)
    }

    func testParseUploadPackResponseSupportsRawPackFallbackAndRemoteErrors() throws {
        let pack = Array("PACKraw".utf8)
        let raw = try encodePktLine("NAK\n") + pack
        let parsed = try parseUploadPackResponse(raw)
        XCTAssertEqual(parsed.pack, pack)
        XCTAssertEqual(parsed.acknowledgements, ["NAK"])

        let direct = try parseUploadPackResponse(pack)
        XCTAssertEqual(direct.pack, pack)

        let sidebandError = try encodePktLine([3] + Array("fatal: bad object\n".utf8)) + flushPktLine
        XCTAssertThrowsError(try parseUploadPackResponse(sidebandError)) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("fatal: bad object"))
        }
        let errLine = try encodePktLine("ERR upload-pack: not our ref\n")
        XCTAssertThrowsError(try parseUploadPackResponse(errLine))
    }

    func testParseUploadPackResponseSupportsLargeMultiPacketSideband() throws {
        let packetCount = 20_000
        let chunk = [UInt8](repeating: 0x5a, count: 16)
        var body: [UInt8] = []
        var expectedPack: [UInt8] = []
        for _ in 0..<packetCount {
            body.append(contentsOf: try encodePktLine([1] + chunk))
            expectedPack.append(contentsOf: chunk)
        }
        body.append(contentsOf: flushPktLine)
        let start = Date()
        let response = try parseUploadPackResponse(body)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(response.pack, expectedPack)
        XCTAssertLessThan(elapsed, 2.0, "large sideband parse took \(elapsed)s")
    }

    func testParseUploadPackResponseEnforcesResponseAndPackCaps() throws {
        let sideband = try encodePktLine([1] + Array("PACK".utf8)) + flushPktLine
        XCTAssertThrowsError(
            try parseUploadPackResponse(
                sideband, maxResponseBytes: 4, maxPackBytes: 1024)
        )
        let rawPack = Array("PACK1234".utf8)
        XCTAssertThrowsError(
            try parseUploadPackResponse(
                rawPack, maxResponseBytes: 1024, maxPackBytes: 4)
        )
    }

    func testAdvertisementCapsAllCategoriesAndAccumulatesDerivedBytes() throws {
        let oid = String(repeating: "a", count: 40)
        let serviceHeader = try encodePktLine("# service=git-upload-pack\n") + flushPktLine

        let capsLine = try encodePktLine("\(oid) HEAD\0cap1 cap2 cap3\n")
        let capsBody = serviceHeader + capsLine + flushPktLine
        let capLimits = AdvertisementLimits(
            maxRefs: 10, maxDerivedBytes: 4096, maxCapabilities: 2, maxSymrefs: 8)
        XCTAssertThrowsError(
            try parseSmartHTTPAdvertisement(
                capsBody, expectedService: "git-upload-pack", limits: capLimits)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("capability"), "\(error)")
        }

        let symrefLine = try encodePktLine(
            "\(oid) HEAD\0symref=HEAD:refs/heads/a symref=refs/heads/a:refs/heads/b\n")
        let symrefBody = serviceHeader + symrefLine + flushPktLine
        let symrefLimits = AdvertisementLimits(
            maxRefs: 10, maxDerivedBytes: 4096, maxCapabilities: 8, maxSymrefs: 1)
        XCTAssertThrowsError(
            try parseSmartHTTPAdvertisement(
                symrefBody, expectedService: "git-upload-pack", limits: symrefLimits)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("symref"), "\(error)")
        }

        let peeledA = try encodePktLine("\(oid) refs/tags/a^{}\n")
        let peeledB = try encodePktLine("\(oid) refs/tags/b^{}\n")
        let peeledC = try encodePktLine("\(oid) refs/tags/c^{}\n")
        let peeledBody = serviceHeader + peeledA + peeledB + peeledC + flushPktLine
        let peeledLimits = AdvertisementLimits(
            maxRefs: 2, maxDerivedBytes: 4096, maxCapabilities: 8, maxSymrefs: 8)
        XCTAssertThrowsError(
            try parseSmartHTTPAdvertisement(
                peeledBody, expectedService: "git-upload-pack", limits: peeledLimits)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("peeled"), "\(error)")
        }

        let line = "\(oid) refs/heads/a\n"
        let lineByteCount = line.utf8.count + 4
        let lineA = try encodePktLine(line)
        let lineB = try encodePktLine(line.replacingOccurrences(of: "/a", with: "/b"))
        let accumulationBody = serviceHeader + lineA + lineB + flushPktLine
        let accumulationLimits = AdvertisementLimits(
            maxRefs: 10,
            maxDerivedBytes: lineByteCount + 4,
            maxCapabilities: 8,
            maxSymrefs: 8)
        XCTAssertThrowsError(
            try parseSmartHTTPAdvertisement(
                accumulationBody,
                expectedService: "git-upload-pack",
                limits: accumulationLimits)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("derived bytes"), "\(error)")
        }
    }

    func testParseUploadPackResponseEnforcesRetainedLineCapsAndBoundedCallbacks() throws {
        // More ack lines than the retained cap.
        var ackBody: [UInt8] = []
        for _ in 0..<5000 {
            ackBody.append(contentsOf: try encodePktLine("NAK\n"))
        }
        ackBody.append(contentsOf: try encodePktLine([1] + Array("PACK".utf8)))
        ackBody.append(contentsOf: flushPktLine)
        XCTAssertThrowsError(try parseUploadPackResponse(ackBody)) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(
                message.contains("acknowledg") || message.contains("limit"), message)
        }

        // More one-line progress entries than the count cap, and callbacks
        // must not run without bound.
        var progressCountBody: [UInt8] = []
        for _ in 0..<5000 {
            progressCountBody.append(contentsOf: try encodePktLine([2] + Array("x\n".utf8)))
        }
        progressCountBody.append(contentsOf: try encodePktLine([1] + Array("PACK".utf8)))
        progressCountBody.append(contentsOf: flushPktLine)
        var callbacks = 0
        XCTAssertThrowsError(
            try parseUploadPackResponse(progressCountBody) { _ in callbacks += 1 }
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("progress") || message.contains("limit"), message)
        }
        XCTAssertLessThanOrEqual(callbacks, 4096)

        // Fewer lines but too many retained bytes.
        let longLine = String(repeating: "y", count: 1024) + "\n"
        var progressBytesBody: [UInt8] = []
        for _ in 0..<1200 {
            progressBytesBody.append(contentsOf: try encodePktLine([2] + Array(longLine.utf8)))
        }
        progressBytesBody.append(contentsOf: try encodePktLine([1] + Array("PACK".utf8)))
        progressBytesBody.append(contentsOf: flushPktLine)
        XCTAssertThrowsError(try parseUploadPackResponse(progressBytesBody)) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(
                message.contains("byte") || message.contains("limit"), message)
        }
    }

    func testAdvertisementCapsRefCountDerivedBytesAndLowercasesOids() throws {
        let upper = "2DD7061ABB741054A95AF65AA5C92202001C455E"
        let lower = upper.lowercased()
        let normalizedBody = try encodePktLine("# service=git-upload-pack\n") + flushPktLine
            + encodePktLine("\(upper) refs/heads/main\n") + flushPktLine
        let normalized = try parseSmartHTTPAdvertisement(
            normalizedBody, expectedService: "git-upload-pack")
        XCTAssertEqual(normalized.refs["refs/heads/main"], lower)
        XCTAssertEqual(normalized.headOid, nil)

        let tooManyRefs = try encodePktLine("# service=git-upload-pack\n") + flushPktLine
            + encodePktLine("\(lower) refs/heads/a\n")
            + encodePktLine("\(lower) refs/heads/b\n")
            + encodePktLine("\(lower) refs/heads/c\n")
            + flushPktLine
        let refLimits = AdvertisementLimits(
            maxRefs: 2, maxDerivedBytes: 4096, maxCapabilities: 8, maxSymrefs: 8)
        XCTAssertThrowsError(
            try parseSmartHTTPAdvertisement(
                tooManyRefs, expectedService: "git-upload-pack", limits: refLimits)
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("refs") || message.contains("limit"), message)
        }

        let oneRef = try encodePktLine("# service=git-upload-pack\n") + flushPktLine
            + encodePktLine("\(lower) refs/heads/main\n") + flushPktLine
        let byteLimits = AdvertisementLimits(
            maxRefs: 100, maxDerivedBytes: 16, maxCapabilities: 8, maxSymrefs: 8)
        XCTAssertThrowsError(
            try parseSmartHTTPAdvertisement(
                oneRef, expectedService: "git-upload-pack", limits: byteLimits)
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(
                message.contains("byte") || message.contains("limit"), message)
        }
    }

    func testParseUploadPackResponseHonoursCancellation() throws {
        let cancel = CancelToken()
        cancel.cancel()
        let body = try encodePktLine([1] + Array("PACK".utf8)) + flushPktLine
        XCTAssertThrowsError(try parseUploadPackResponse(body, cancel: cancel)) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }

        let progressCancel = CancelToken()
        let progressBody =
            try encodePktLine([2] + Array("Counting objects: 1%\r".utf8))
            + encodePktLine([1] + Array("PACK".utf8))
            + flushPktLine
        XCTAssertThrowsError(
            try parseUploadPackResponse(progressBody, cancel: progressCancel) { _ in
                progressCancel.cancel()
            }
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
    }
}
