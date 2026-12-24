import XCTest
import Foundation
@testable import KestrelGit

private let traversalTestOid = String(repeating: "a", count: 40)

private func makeSmartHTTPAdvertisement(lines: [String]) throws -> [UInt8] {
    var bytes = try encodePktLine("# service=git-upload-pack\n") + flushPktLine
    for line in lines {
        bytes.append(contentsOf: try encodePktLine(line + "\n"))
    }
    bytes.append(contentsOf: flushPktLine)
    return bytes
}

/// Adversarial ref-name/path-traversal coverage for smart-HTTP fetch and
/// ref writing. Malicious advertisement names and refspec destinations must
/// fail closed before any pack request or out-of-`.git` filesystem write.
final class RefPathTraversalTests: XCTestCase {
    func testFullRefNameValidationMatchesGitCheckRefFormatRules() {
        let valid = [
            "refs/heads/main",
            "refs/remotes/origin/feature/day-1",
            "refs/tags/v1",
            "refs/heads/a.b",
            "refs/heads/feature@x",
            "refs/@",
        ]
        for name in valid {
            XCTAssertTrue(
                Repository.isValidRefFullName(name),
                "expected valid full ref name: \(name)")
        }

        let invalid = [
            "",
            "main",
            "refs",
            "refs/",
            "/refs/heads/main",
            "refs//heads/main",
            "refs/heads/../../../../outside",
            "refs/heads/..",
            "refs/heads/.",
            "refs/heads/.hidden",
            "refs/heads/foo.lock",
            "refs/heads/foo.lock/bar",
            "refs/heads/a..b",
            "refs/heads/a@@{b",
            "refs/heads/a@{b",
            "refs/heads/trailing/",
            "refs/heads/trailing.",
            "refs/heads/a b",
            "refs/heads/a~b",
            "refs/heads/a^b",
            "refs/heads/a:b",
            "refs/heads/a?b",
            "refs/heads/a*b",
            "refs/heads/a[b",
            "refs/heads/a\\b",
            "refs/heads/a\nb",
            "refs/heads/a\u{7f}b",
            "refs/heads/a\u{01}b",
        ]
        for name in invalid {
            XCTAssertFalse(
                Repository.isValidRefFullName(name),
                "expected invalid full ref name: \(name)")
        }
    }

    func testWriteRefFileRejectsTraversalAndStillWritesValidRefs() throws {
        let repo = TestRepo(label: "ref-write-traversal")
        let outside = repo.dir + "/escaped-ref"
        let handle = try repo.open()
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside))

        XCTAssertThrowsError(
            try handle.writeRefFile("refs/heads/../../../escaped-ref", hex: traversalTestOid)
        ) { error in
            guard case GitError.invalidRefName = error else {
                return XCTFail("expected GitError.invalidRefName, got \(error)")
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: outside),
            "writeRefFile must reject traversal before writing outside .git")

        try handle.writeRefFile("refs/heads/topic", hex: traversalTestOid)
        XCTAssertEqual(handle.resolveRef("refs/heads/topic"), traversalTestOid)
        try handle.writeRefFile("refs/remotes/origin/feature/day-1", hex: traversalTestOid)
        XCTAssertEqual(
            handle.resolveRef("refs/remotes/origin/feature/day-1"), traversalTestOid)
    }

    func testAdvertisementRejectsMaliciousRefNames() throws {
        let maliciousNames = [
            "refs/heads/../../../../outside",
            "refs/heads/../outside",
            "refs/heads/foo.lock",
            "refs/heads/.hidden",
            "refs/heads/a//b",
            "refs/heads/a..b",
            "refs/heads/a b",
            "refs/heads/a~b",
            "refs/heads/a^b",
            "refs/heads/a:b",
            "refs/heads/a?b",
            "refs/heads/a*b",
            "refs/heads/a[b",
            "refs/heads/a\\b",
            "refs/heads/a@{b",
            "refs/heads/trailing/",
            "refs/heads/trailing.",
        ]
        for name in maliciousNames {
            let body = try makeSmartHTTPAdvertisement(
                lines: ["\(traversalTestOid) \(name)"])
            XCTAssertThrowsError(
                try parseSmartHTTPAdvertisement(body, expectedService: "git-upload-pack"),
                "expected advertisement rejection for \(name)")
        }

        let peeled = try makeSmartHTTPAdvertisement(
            lines: ["\(traversalTestOid) refs/tags/../../outside^{}"])
        XCTAssertThrowsError(
            try parseSmartHTTPAdvertisement(peeled, expectedService: "git-upload-pack"))
    }

    func testFetchRejectsMaliciousAdvertisementBeforePackOrRefWrite() throws {
        let repo = TestRepo(label: "fetch-malicious-ad")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let handle = try Repository.open(
            repo.dir, remoteTransport: SmartHTTPRemoteTransport())
        let head = try XCTUnwrap(try handle.headCommitOid())
        let escaped = repo.dir + "/escaped-ref"
        XCTAssertFalse(FileManager.default.fileExists(atPath: escaped))

        let advertisement = try makeSmartHTTPAdvertisement(lines: [
            "\(head) refs/heads/../../../../escaped-ref",
            "\(head) refs/heads/main",
        ])
        let server = try TestHTTPServer { request in
            if request.method == "GET" {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: advertisement)
            }
            return TestHTTPServer.Response(
                status: 500, headers: ["Content-Type": "text/plain"], body: Array("unexpected POST".utf8))
        }
        defer { server.stop() }

        XCTAssertThrowsError(
            try handle.fetch(
                remote: .url("http://127.0.0.1:\(server.port)/origin.git"),
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.invalidRefName = error else {
                return XCTFail("expected GitError.invalidRefName, got \(error)")
            }
        }
        XCTAssertEqual(server.requests.map(\.method), ["GET"])
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: escaped),
            "malicious advertisement must never write outside .git")
    }

    func testFetchRejectsMaliciousConfiguredRefspecBeforeNetwork() throws {
        let repo = TestRepo(label: "fetch-malicious-refspec")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let server = try TestHTTPServer { _ in
            TestHTTPServer.Response(status: 500, headers: ["Content-Type": "text/plain"])
        }
        defer { server.stop() }
        let url = "http://127.0.0.1:\(server.port)/origin.git"
        repo.gitOk(["config", "remote.origin.url", url])
        repo.gitOk([
            "config", "remote.origin.fetch",
            "+refs/heads/*:refs/remotes/origin/../../../../escaped/*",
        ])
        let handle = try Repository.open(
            repo.dir, remoteTransport: SmartHTTPRemoteTransport())

        XCTAssertThrowsError(
            try handle.fetch(
                remote: .named("origin"),
                options: RemoteOptions(cancel: CancelToken()))
        )
        XCTAssertTrue(
            server.requests.isEmpty,
            "invalid configured refspec must be rejected before any HTTP request")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: repo.dir + "/escaped"))
    }

    func testFetchRejectsInvalidRemoteNameDerivedDefaultsBeforeNetwork() throws {
        let repo = TestRepo(label: "fetch-malicious-remote-name")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let server = try TestHTTPServer { _ in
            TestHTTPServer.Response(status: 500, headers: ["Content-Type": "text/plain"])
        }
        defer { server.stop() }
        let configPath = repo.dir + "/.git/config"
        var config = try String(contentsOfFile: configPath, encoding: .utf8)
        let url = "http://127.0.0.1:\(server.port)/origin.git"
        let badRemoteNames = ["../../outside", "bad.lock", ".hidden"]
        for name in badRemoteNames {
            config += "\n[remote \"\(name)\"]\n\turl = \(url)\n"
        }
        try config.write(toFile: configPath, atomically: true, encoding: .utf8)
        let handle = try Repository.open(
            repo.dir, remoteTransport: SmartHTTPRemoteTransport())

        for name in badRemoteNames {
            XCTAssertThrowsError(
                try handle.fetch(
                    remote: .named(name),
                    options: RemoteOptions(cancel: CancelToken())),
                "expected invalid remote-name default derivation to be rejected for \(name)")
        }
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.dir + "/outside"))
    }

    func testParseFetchRefspecsValidatesStructureAndWildcards() throws {
        let valid = [
            "+refs/heads/*:refs/remotes/origin/*",
            "refs/heads/main:refs/remotes/origin/main",
            "refs/tags/*:refs/tags/*",
            "+refs/heads/feature/*:refs/remotes/origin/feature/*",
            "refs/heads/foo*:refs/remotes/origin/foo*",
        ]
        XCTAssertEqual(try parseFetchRefspecs(valid).count, valid.count)
        let defaults = try parseFetchRefspecs(defaultFetchRefspecStrings)
        XCTAssertEqual(defaults.count, 2)
        XCTAssertEqual(
            mapFetchRefspec(defaults[0], remoteRef: "refs/heads/feature/day-1"),
            "refs/remotes/origin/feature/day-1")
        XCTAssertEqual(
            mapFetchRefspec(defaults[1], remoteRef: "refs/tags/v1"), "refs/tags/v1")

        let invalid = [
            "refs/heads/main",
            ":refs/heads/main",
            "refs/heads/main:",
            "main:refs/heads/main",
            "refs/heads/main:main",
            "refs/heads/*:refs/remotes/origin/main",
            "refs/heads/main:refs/remotes/origin/*",
            "refs/heads/*/*:refs/remotes/origin/*",
            "refs/heads/../../outside:refs/heads/main",
            "refs/heads/main:refs/heads/../../outside",
            "refs/heads/*:refs/remotes/origin/../../outside/*",
            "refs/heads/main:refs/heads/foo.lock",
            "refs/heads/main:refs/heads/.hidden",
            "refs/heads/main:refs/heads/a//b",
            "refs/heads/main:refs/heads/a b",
            "refs/heads/a..b:refs/heads/main",
            "refs/heads/main:refs/heads/a@{b",
            "refs/heads/*:refs/remotes/origin/*.lock",
            "refs/heads/*:refs/remotes/origin/.*",
            "refs/heads/*:refs/remotes/origin/trailing/",
            "refs/heads/*:refs/remotes/origin/trailing.",
        ]
        for raw in invalid {
            XCTAssertThrowsError(
                try parseFetchRefspecs([raw]),
                "expected invalid fetch refspec to be rejected: \(raw)")
        }
    }
}
