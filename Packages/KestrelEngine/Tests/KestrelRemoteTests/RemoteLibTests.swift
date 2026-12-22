// Port of core/crates/remote/src/lib.rs tests: token floor/constant-time
// compare, stateless Hello/Cancel and roots gating.
import XCTest
import KestrelRemoteProto
@testable import KestrelRemote

final class RemoteLibTests: XCTestCase {
    // core/crates/remote/src/lib.rs::token_matches_requires_exact_bytes
    func testTokenMatchesRequiresExactBytes() {
        let expected = "correct-horse-battery-staple"
        XCTAssertTrue(tokenMatches(provided: expected, expected: expected))
        XCTAssertFalse(tokenMatches(provided: nil, expected: expected))
        XCTAssertFalse(tokenMatches(provided: "", expected: expected))
        XCTAssertFalse(tokenMatches(provided: "correct-horse-battery-staplf", expected: expected))
        XCTAssertFalse(tokenMatches(provided: "correct-horse", expected: expected))
        XCTAssertFalse(tokenMatches(provided: "correct-horse-battery-staple!", expected: expected))
        XCTAssertFalse(tokenMatches(provided: "correct-horse-battery-staple\0", expected: expected))
        XCTAssertFalse(tokenMatches(provided: expected, expected: "correct-horse-battery-staplf"))
    }

    // core/crates/remote/src/lib.rs::check_required_token_validates_env_value
    func testCheckRequiredTokenValidatesEnvValue() {
        XCTAssertEqual(checkRequiredToken(requireToken: false, envToken: nil), .success(nil))
        XCTAssertEqual(checkRequiredToken(requireToken: false, envToken: "short"), .success(nil))
        let cases: [(String?, String)] = [
            (nil, "is not set"),
            ("", "is empty"),
            ("too-short", "at least 16"),
        ]
        for (value, needle) in cases {
            let result = checkRequiredToken(requireToken: true, envToken: value)
            guard case .failure(let failure) = result else {
                XCTFail("token-required startup must refuse this env value")
                continue
            }
            let message = failure.message
            XCTAssertTrue(message.contains(remoteTokenEnv), message)
            XCTAssertTrue(message.contains(needle), message)
            if let secret = value, !secret.isEmpty {
                XCTAssertFalse(message.contains(secret), "error echoes the secret: \(message)")
            }
        }
        let floor = String(repeating: "a", count: minTokenLen)
        XCTAssertEqual(checkRequiredToken(requireToken: true, envToken: floor), .success(floor))
        let long = String(repeating: "b", count: recommendedTokenLen)
        XCTAssertEqual(checkRequiredToken(requireToken: true, envToken: long), .success(long))
        XCTAssertEqual(tokenFromEnv([remoteTokenEnv: "abc"]), "abc")
        XCTAssertNil(tokenFromEnv([:]))
    }

    // core/crates/remote/src/lib.rs::hello_returns_pong_with_negotiated_capabilities
    func testHelloReturnsPongWithNegotiatedCapabilities() {
        let req = Request.hello(
            id: 3,
            protocol: 1,
            version: "client-0.1",
            capabilities: Capabilities(exec: true),
            authToken: nil)
        XCTAssertEqual(
            handle(req),
            [
                .pong(
                    id: 3,
                    protocol: 1,
                    version: remoteVersion,
                    capabilities: Capabilities(exec: true))
            ])
    }

    // core/crates/remote/src/lib.rs::hello_with_unsupported_protocol_is_rejected
    func testHelloWithUnsupportedProtocolIsRejected() {
        let req = Request.hello(
            id: 4,
            protocol: 99,
            version: "client-9",
            capabilities: Capabilities.all(),
            authToken: nil)
        let out = handle(req)
        XCTAssertEqual(out.count, 1)
        guard case .error(let id, let code, _) = out[0] else {
            XCTFail("expected Error, got \(out[0])")
            return
        }
        XCTAssertEqual(id, 4)
        XCTAssertEqual(code, .unsupportedProtocol)
    }

    // core/crates/remote/src/lib.rs::unimplemented_operations_answer_not_implemented
    func testUnimplementedOperationsAnswerNotImplemented() {
        let req = Request.exec(
            id: 7,
            program: "cargo",
            args: ["build"],
            cwd: nil,
            env: [],
            stdin: nil,
            timeoutMs: nil)
        let out = handle(req)
        XCTAssertEqual(out.count, 1)
        guard case .error(let id, let code, _) = out[0] else {
            XCTFail("expected Error, got \(out[0])")
            return
        }
        XCTAssertEqual(id, 7)
        XCTAssertEqual(code, .notImplemented)
        XCTAssertEqual(handle(Request.cancel(id: 8, target: 7)), [.ack(id: 8)])
    }

    private func fixtureRoots() -> (TempRoot, RootSet) {
        let base = TempRoot(label: "lib-roots")
        let root = base.join("proj")
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return (base, try! RootSet(roots: [root]))
    }

    // core/crates/remote/src/lib.rs::roots_gate_fs_and_search_paths_before_not_implemented
    func testRootsGateFsAndSearchPathsBeforeNotImplemented() {
        let (base, roots) = fixtureRoots()
        defer { _ = base }

        let outside = Request.fsRead(id: 10, path: "/etc/passwd", offset: nil, maxBytes: nil)
        guard case .error(let oid, let ocode, _) = handleWithRoots(outside, roots: roots)[0] else {
            XCTFail("expected Error")
            return
        }
        XCTAssertEqual(oid, 10)
        XCTAssertEqual(ocode, .forbidden)

        let escape = Request.fsWrite(id: 11, path: "../evil.txt", data: "x", atomic: false)
        guard case .error(let eid, let ecode, _) = handleWithRoots(escape, roots: roots)[0] else {
            XCTFail("expected Error")
            return
        }
        XCTAssertEqual(eid, 11)
        XCTAssertEqual(ecode, .forbidden)

        let searchOutside = Request.search(
            id: 12, root: "/etc", pattern: "x", regex: false, caseSensitive: false,
            glob: nil, maxResults: nil)
        guard case .error(let sid, let scode, _) = handleWithRoots(searchOutside, roots: roots)[0]
        else {
            XCTFail("expected Error")
            return
        }
        XCTAssertEqual(sid, 12)
        XCTAssertEqual(scode, .forbidden)

        let insideAbs = Request.fsRead(
            id: 13, path: roots.firstRoot + "/a.rs", offset: nil, maxBytes: nil)
        guard case .error(let aid, let acode, _) = handleWithRoots(insideAbs, roots: roots)[0] else {
            XCTFail("expected Error")
            return
        }
        XCTAssertEqual(aid, 13)
        XCTAssertEqual(acode, .notImplemented)

        let insideRel = Request.fsStat(id: 14, path: "src/main.rs")
        guard case .error(let rid, let rcode, _) = handleWithRoots(insideRel, roots: roots)[0] else {
            XCTFail("expected Error")
            return
        }
        XCTAssertEqual(rid, 14)
        XCTAssertEqual(rcode, .notImplemented)

        guard case .error(let uid, let ucode, _) = handle(outside)[0] else {
            XCTFail("expected Error")
            return
        }
        XCTAssertEqual(uid, 10)
        XCTAssertEqual(ucode, .notImplemented)
    }

    // core/crates/remote/src/lib.rs::v2_mutations_gate_both_paths_and_fall_back_to_not_implemented
    func testV2MutationsGateBothPathsAndFallBackToNotImplemented() {
        let (base, roots) = fixtureRoots()
        defer { _ = base }
        func inside(_ rel: String) -> String { roots.firstRoot + "/" + rel }

        let copyInside = Request.fsCopy(
            id: 20, path: inside("src/Day14.java"), to: inside("src/Day15.java"),
            overwrite: false)
        guard case .error(let cid, let ccode, _) = handleWithRoots(copyInside, roots: roots)[0]
        else {
            XCTFail("expected Error")
            return
        }
        XCTAssertEqual(cid, 20)
        XCTAssertEqual(ccode, .notImplemented)

        let requests: [Request] = [
            .fsCopy(id: 21, path: inside("src/Day14.java"), to: "/etc/Day15.java", overwrite: false),
            .fsRename(id: 22, path: "/etc/passwd", to: inside("src/x.txt"), overwrite: false),
            .fsRename(id: 23, path: inside("src/x.txt"), to: "../escape.txt", overwrite: false),
            .fsCreateDir(id: 24, path: "/tmp/kestrel-escape-dir", all: true),
            .fsRemove(id: 25, path: "/etc/passwd"),
        ]
        for req in requests {
            let out = handleWithRoots(req, roots: roots)
            guard case .error(let id, let code, _) = out[0] else {
                XCTFail("expected Error for \(req)")
                continue
            }
            XCTAssertEqual(id, req.id)
            XCTAssertEqual(code, .forbidden)
        }
    }

    // core/crates/remote/src/lib.rs::hello_v1_client_negotiates_protocol_1_without_fs_mutate
    func testHelloV1ClientNegotiatesProtocol1WithoutFsMutate() {
        let req = Request.hello(
            id: 30, protocol: 1, version: "v1-client",
            capabilities: Capabilities.all(), authToken: nil)
        let out = handle(req)
        XCTAssertEqual(out.count, 1)
        guard case .pong(let id, let proto, _, let caps) = out[0] else {
            XCTFail("expected Pong, got \(out[0])")
            return
        }
        XCTAssertEqual(id, 30)
        XCTAssertEqual(proto, 1)
        XCTAssertTrue(caps.exec && caps.fsRead)
        XCTAssertFalse(caps.fsMutate)

        let req2 = Request.hello(
            id: 31, protocol: 2, version: "v2-client",
            capabilities: Capabilities.all(), authToken: nil)
        guard case .pong(_, let proto2, _, let caps2) = handle(req2)[0] else {
            XCTFail("expected Pong, got \(handle(req2))")
            return
        }
        XCTAssertEqual(proto2, 2)
        XCTAssertTrue(caps2.fsMutate)
    }
}
