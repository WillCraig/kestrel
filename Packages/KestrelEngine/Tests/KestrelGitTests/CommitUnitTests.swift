import XCTest
@testable import KestrelGit
import KestrelTestSupport

final class CommitUnitTests: XCTestCase {
    // core/crates/git/src/commit.rs::clean_strips_comments_and_collapses_blanks
    func testCleanStripsCommentsAndCollapsesBlanks() {
        XCTAssertEqual(cleanCommitMessage("# c\nsubject\n"), "subject\n")
        XCTAssertEqual(cleanCommitMessage("\n\nsubject\n\n\n\nbody\n\n"), "subject\n\nbody\n")
        XCTAssertEqual(cleanCommitMessage("# only\n# comments\n"), "")
        XCTAssertEqual(cleanCommitMessage(""), "")
        XCTAssertEqual(cleanCommitMessage("  \n\t\n"), "")
        XCTAssertEqual(cleanCommitMessage("a  \nb\t\n"), "a\nb\n")
        XCTAssertEqual(cleanCommitMessage("  # not comment\n"), "  # not comment\n")
        XCTAssertEqual(cleanCommitMessage("subject\r\nbody\r\n"), "subject\nbody\n")
    }

    // core/crates/git/src/commit.rs::resolve_message_precedence
    func testResolveMessagePrecedence() throws {
        let opts = CommitOptions(message: "  explicit  ", template: "from template")
        XCTAssertEqual(try resolveCommitMessage(opts, fallback: "fallback"), "explicit\n")
        let templated = CommitOptions(template: "# comment\nfrom template\n")
        XCTAssertEqual(try resolveCommitMessage(templated, fallback: "fallback"), "from template\n")
        let defaults = CommitOptions()
        XCTAssertEqual(try resolveCommitMessage(defaults, fallback: "old message\n"), "old message\n")
        XCTAssertThrowsError(try resolveCommitMessage(defaults, fallback: nil)) { e in
            XCTAssertEqual(e as? GitError, .emptyCommitMessage)
        }
        let blank = CommitOptions(message: "   ")
        XCTAssertThrowsError(try resolveCommitMessage(blank, fallback: "old")) { e in
            XCTAssertEqual(e as? GitError, .emptyCommitMessage)
        }
    }

    // core/crates/git/src/commit.rs::identity_validation
    func testIdentityValidation() throws {
        let normalized = try normalizeIdentity(
            Identity("  Ada Lovelace  ", " ada@example.com "), role: .author)
        XCTAssertEqual(normalized.name, "Ada Lovelace")
        XCTAssertEqual(normalized.email, "ada@example.com")
        let badPairs: [(String, String)] = [
            ("", "a@b.c"),
            ("  ", "a@b.c"),
            ("Ada", ""),
            ("Ada <ada>", "a@b.c"),
            ("Ada", "a<@b.c"),
            ("Ada\nBob", "a@b.c"),
            ("Ada", "a@b\n@c"),
        ]
        for (name, email) in badPairs {
            XCTAssertThrowsError(
                try normalizeIdentity(Identity(name, email), role: .committer),
                "\(name.debugDescription)/\(email.debugDescription) must be invalid"
            ) { e in
                guard case GitError.invalidIdentity = e else {
                    return XCTFail("expected InvalidIdentity, got \(e)")
                }
            }
        }
        let trimmed = try normalizeIdentity(
            Identity("  Ada  ", " ada@example.com "), role: .author)
        XCTAssertEqual(trimmed.name, "Ada")
        XCTAssertEqual(trimmed.email, "ada@example.com")
    }

    // core/crates/git/src/commit.rs::default_template_is_all_comments
    func testDefaultTemplateIsAllComments() {
        XCTAssertEqual(cleanCommitMessage(defaultCommitTemplate()), "")
        XCTAssertTrue(defaultCommitTemplate().contains("Kestrel commit message"))
    }

    // core/crates/git/src/commit.rs::clean_is_idempotent_and_comment_free
    func testCleanIsIdempotentAndCommentFree() {
        let alphabet: [Character] = ["a", "b", " ", "\t", "#", "x", "\r", "\u{00a0}"]
        var rng = SplitMix64(seed: 0x44)
        for _ in 0..<256 {
            let len = rng.nextInt(upperBound: 129)
            var raw = ""
            for _ in 0..<len { raw.append(alphabet[rng.nextInt(upperBound: alphabet.count)]) }
            let once = cleanCommitMessage(raw)
            XCTAssertEqual(cleanCommitMessage(once), once)
            let lines = once.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            for line in lines {
                XCTAssertFalse(line.hasPrefix("#"))
                XCTAssertEqual(line, trimEndWhitespace(line))
            }
            if !once.isEmpty {
                XCTAssertTrue(once.hasSuffix("\n"))
                XCTAssertFalse(once.hasSuffix("\n\n"))
                XCTAssertFalse(once.hasPrefix("\n"))
            }
        }
    }

    // core/crates/git/src/commit.rs::visible_text_survives_cleaning
    func testVisibleTextSurvivesCleaning() {
        let alphabet: [Character] = ["a", "b", " ", "\t", "#", "x"]
        let lineAlphabet: [Character] = ["a", "b", " ", "\t", "#", "x", "\r"]
        var rng = SplitMix64(seed: 0x55)
        for _ in 0..<256 {
            let count = rng.nextInt(upperBound: 12)
            var lines: [String] = []
            for _ in 0..<count {
                let len = rng.nextInt(upperBound: 33)
                var line = ""
                for _ in 0..<len { line.append(lineAlphabet[rng.nextInt(upperBound: lineAlphabet.count)]) }
                lines.append(line)
            }
            _ = alphabet
            if let line = lines.first(where: {
                !$0.hasPrefix("#") && !trimWhitespace($0).isEmpty
            }) {
                let raw = lines.joined(separator: "\n")
                let cleaned = cleanCommitMessage(raw)
                XCTAssertFalse(cleaned.isEmpty)
                XCTAssertTrue(cleaned.contains(trimEndWhitespace(line)))
            }
        }
    }
}
