import XCTest
import Foundation
@testable import KestrelGit

final class TransportUnitTests: XCTestCase {
    // core/crates/git/src/transport.rs::parses_ssh_urls
    func testParsesSshUrls() {
        let t = parseSshUrl("ssh://git@github.com/WillCraig/kestrel.git")
        XCTAssertEqual(t?.user, "git")
        XCTAssertEqual(t?.host, "github.com")
        XCTAssertEqual(t?.port, 22)
        XCTAssertEqual(t?.path, "/WillCraig/kestrel.git")
        let t2 = parseSshUrl("ssh://alice@example.com:2222/srv/repo.git")
        XCTAssertEqual(t2?.user, "alice")
        XCTAssertEqual(t2?.host, "example.com")
        XCTAssertEqual(t2?.port, 2222)
        XCTAssertEqual(t2?.path, "/srv/repo.git")
        let t3 = parseSshUrl("ssh://example.com/repo.git")
        XCTAssertEqual(t3?.user, "git")
        let t4 = parseSshUrl("git@github.com:WillCraig/kestrel.git")
        XCTAssertEqual(t4?.user, "git")
        XCTAssertEqual(t4?.host, "github.com")
        XCTAssertEqual(t4?.path, "WillCraig/kestrel.git")
        XCTAssertNil(parseSshUrl("https://github.com/x/y"))
        XCTAssertNil(parseSshUrl("/tmp/repo"))
        XCTAssertNil(parseSshUrl("git@github.com"))
    }

    // core/crates/git/src/transport.rs::pack_headers
    func testPackHeaders() {
        var out: [UInt8] = []
        writePackHeader(typeCode: 1, size: 0, into: &out)
        XCTAssertEqual(out, [0x10])
        out = []
        writePackHeader(typeCode: 3, size: 0x1234, into: &out)
        var size = UInt64(out[0] & 0x0f)
        var shift = 4
        var i = 1
        while true {
            size |= UInt64(out[i] & 0x7f) << shift
            let cont = out[i] & 0x80 != 0
            i += 1
            shift += 7
            if !cont { break }
        }
        XCTAssertEqual(size, 0x1234)
        XCTAssertEqual((out[0] >> 4) & 0x07, 3)
    }

    // core/crates/git/src/transport.rs::shell_quoting_is_safe
    func testShellQuotingIsSafe() {
        XCTAssertEqual(shellQuote("/srv/repo.git"), "'/srv/repo.git'")
        XCTAssertEqual(shellQuote("a'b"), "'a'\\''b'")
    }

    // core/crates/git/src/transport.rs::push_report_parsing
    func testPushReportParsing() {
        var (ok, messages) = parsePushReport(
            "unpack ok\nok refs/heads/main\nng refs/heads/dev rejected: bad\n")
        XCTAssertTrue(ok)
        XCTAssertEqual(messages["refs/heads/main"], "")
        XCTAssertEqual(messages["refs/heads/dev"], "rejected: bad")
        (ok, messages) = parsePushReport("unpack error index-pack failed\n")
        XCTAssertFalse(ok)
        XCTAssertNotNil(messages["*unpack*"])
    }

    private final class FixedProvider: CredentialProvider {
        var lastRequest: CredentialRequest?
        var stored: [(String, Credential)] = []
        func getCredentials(_ request: CredentialRequest) -> Credential? {
            lastRequest = request
            return Credential(username: "will", password: "secret-token")
        }
        func storeCredentials(_ url: String, _ credential: Credential) {
            stored.append((url, credential))
        }
    }

    // core/crates/git/src/transport.rs::credential_action_roundtrip
    func testCredentialActionRoundtrip() {
        let provider = FixedProvider()
        let action = CredentialAction.getForUrl("https://example.com/repo.git")
        let outcome = credentialAction(provider: provider, action: action)
        XCTAssertEqual(provider.lastRequest?.url, "https://example.com/repo.git")
        XCTAssertEqual(outcome?.identity.username, "will")
        XCTAssertEqual(outcome?.identity.password, "secret-token")
        let stored = Data("protocol=https\nhost=example.com\npath=repo.git\nusername=will\npassword=secret-token\nurl=https://example.com/repo.git\n".utf8)
        let parsed = parseStoredContext(stored)
        XCTAssertEqual(parsed?.url, "https://example.com/repo.git")
        XCTAssertEqual(parsed?.credential.password, "secret-token")
        XCTAssertNil(credentialAction(provider: provider, action: .store(stored)))
        XCTAssertEqual(provider.stored.first?.0, "https://example.com/repo.git")
        XCTAssertEqual(provider.stored.first?.1.password, "secret-token")
    }

    private func tempDir(_ label: String) -> String {
        let dir = NSTemporaryDirectory() + "kestrel-git-transport-\(label)-\(getpid())-\(nextTempNumber())"
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    // core/crates/git/src/transport.rs::write_blob_path_normalizes_exec_bit_both_ways
    func testWriteBlobPathNormalizesExecBitBothWays() throws {
        let dir = tempDir("exec")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = dir + "/script.sh"
        try Data("old".utf8).write(to: URL(fileURLWithPath: file))
        _ = chmodPath(file, 0o755)
        try writeBlobPath(abs: file, data: Array("new".utf8), modeBits: 0o100644)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data("new".utf8))
        var st = try XCTUnwrap(lstatPath(file))
        XCTAssertEqual(st.permissions & 0o111, 0, "100644 checkout must clear exec bits")
        try writeBlobPath(abs: file, data: Array("newer".utf8), modeBits: 0o100755)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data("newer".utf8))
        st = try XCTUnwrap(lstatPath(file))
        XCTAssertNotEqual(st.permissions & 0o111, 0, "100755 checkout must set exec bits")
    }

    // core/crates/git/src/transport.rs::write_blob_path_symlink_target_is_byte_exact
    func testWriteBlobPathSymlinkTargetIsByteExact() throws {
        let dir = tempDir("symlink")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let link = dir + "/link"
        let target: [UInt8] = [0xFF, 0x2D, 0x80, 0x78]
        try writeBlobPath(abs: link, data: target, modeBits: 0o120000)
        var got = try readLinkBytes(link)
        XCTAssertEqual(got, target)
        try FileManager.default.removeItem(atPath: link)
        try Data("plain".utf8).write(to: URL(fileURLWithPath: link))
        try writeBlobPath(abs: link, data: Array("other".utf8), modeBits: 0o120000)
        got = try readLinkBytes(link)
        XCTAssertEqual(got, Array("other".utf8))
    }
}
