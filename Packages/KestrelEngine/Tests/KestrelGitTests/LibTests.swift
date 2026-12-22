import XCTest
@testable import KestrelGit

final class LibTests: XCTestCase {
    // core/crates/git/src/lib.rs::classifies_hunks_and_transports
    func testClassifiesHunksAndTransports() {
        XCTAssertEqual(gutterForHunk(oldLines: 0, newLines: 3), .added)
        XCTAssertEqual(gutterForHunk(oldLines: 2, newLines: 0), .deleted)
        XCTAssertEqual(gutterForHunk(oldLines: 2, newLines: 5), .modified)
        XCTAssertEqual(gutterForHunk(oldLines: 0, newLines: 0), .modified)
        XCTAssertEqual(transportForUrl("git@github.com:WillCraig/kestrel.git"), .ssh)
        XCTAssertEqual(transportForUrl("https://github.com/WillCraig/kestrel"), .https)
        XCTAssertEqual(transportForUrl("/tmp/repo"), .local)
        XCTAssertEqual(transportForUrl("HTTPS://github.com/x/y"), .https)
        XCTAssertEqual(transportForUrl("SSH://git@github.com/x/y"), .ssh)
        XCTAssertEqual(transportForUrl("/tmp/foo@bar:baz"), .local)
        XCTAssertEqual(transportForUrl("./foo@bar:baz"), .local)
        XCTAssertEqual(transportForUrl("~/foo@bar:baz"), .local)
        XCTAssertEqual(transportForUrl("C:\\repos\\@foo:bar"), .local)
        XCTAssertEqual(transportForUrl("git@github.com"), .local)
    }

    // core/crates/git/src/lib.rs::transport_and_gutter_property_sweep
    func testTransportAndGutterPropertySweep() {
        var state: UInt64 = 0x1234_5678_9abc_def1
        func next() -> UInt64 {
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            return state &* 0x2545_F491_4F6C_DD1D
        }
        let alphabet = Array("abcCHPS:@/.httpsgit-01239~\\".utf8)
        func specTransport(_ s: String) -> Transport {
            let lower = s.lowercased()
            if lower.hasPrefix("https://") || lower.hasPrefix("http://") { return .https }
            if lower.hasPrefix("ssh://") { return .ssh }
            if s.hasPrefix("/") || s.hasPrefix(".") || s.hasPrefix("~") { return .local }
            let b = Array(s.utf8)
            if b.count >= 2, (b[0] >= 65 && b[0] <= 90) || (b[0] >= 97 && b[0] <= 122),
               b[1] == UInt8(ascii: ":") {
                return .local
            }
            if let colon = s.firstIndex(of: ":") {
                let host = String(s[..<colon])
                return !host.contains("/") && host.contains("@") ? .ssh : .local
            }
            return .local
        }
        for _ in 0..<4096 {
            let len = Int(next() % 24)
            var bytes: [UInt8] = []
            for _ in 0..<len {
                bytes.append(alphabet[Int(next() % UInt64(alphabet.count))])
            }
            let s = String(decoding: bytes, as: UTF8.self)
            XCTAssertEqual(transportForUrl(s), specTransport(s), "url=\(s)")
            let old = UInt32(next() % 4)
            let new = UInt32(next() % 4)
            let expected: GutterMark
            switch (old, new) {
            case (0, 0): expected = .modified
            case (0, _): expected = .added
            case (_, 0): expected = .deleted
            default: expected = .modified
            }
            XCTAssertEqual(gutterForHunk(oldLines: old, newLines: new), expected,
                           "old=\(old) new=\(new)")
        }
    }
}
