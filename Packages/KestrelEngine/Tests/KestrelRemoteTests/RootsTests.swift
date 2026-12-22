// Port of core/crates/remote/src/roots.rs tests.
import XCTest
@testable import KestrelRemote

final class RootsTests: XCTestCase {
    private func fixture() -> (TempRoot, RootSet) {
        let base = TempRoot(label: "roots-fixture")
        let a = base.join("a")
        let b = base.join("b")
        let outside = base.join("outside")
        for dir in [a, b, outside] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        let set = try! RootSet(roots: [a, b])
        return (base, set)
    }

    // core/crates/remote/src/roots.rs::relative_paths_resolve_against_first_root
    func testRelativePathsResolveAgainstFirstRoot() {
        let (base, set) = fixture()
        defer { _ = base }
        let resolved = try! set.resolve("sub/dir").get()
        XCTAssertEqual(resolved, set.firstRoot + "/sub/dir")
    }

    // core/crates/remote/src/roots.rs::absolute_path_inside_second_root_is_allowed
    func testAbsolutePathInsideSecondRootIsAllowed() {
        let (base, set) = fixture()
        defer { _ = base }
        let second = set.roots[1]
        XCTAssertEqual(try! set.resolve(second).get(), second)
        let deep = second + "/x/y.rs"
        XCTAssertEqual(try! set.resolve(deep).get(), deep)
    }

    // core/crates/remote/src/roots.rs::the_root_itself_is_allowed
    func testTheRootItselfIsAllowed() {
        let (base, set) = fixture()
        defer { _ = base }
        XCTAssertEqual(try! set.resolve(set.firstRoot).get(), set.firstRoot)
        XCTAssertEqual(try! set.resolve(".").get(), set.firstRoot)
    }

    // core/crates/remote/src/roots.rs::outside_absolute_path_is_forbidden
    func testOutsideAbsolutePathIsForbidden() {
        let (base, set) = fixture()
        defer { _ = base }
        let outside = base.join("outside")
        guard case .failure(let error) = set.resolve(outside) else {
            XCTFail("expected ForbiddenPath")
            return
        }
        XCTAssertEqual(error.requested, outside)
        XCTAssertTrue(error.description.contains("outside the daemon roots"), error.description)
    }

    // core/crates/remote/src/roots.rs::dot_dot_escape_is_forbidden
    func testDotDotEscapeIsForbidden() {
        let (base, set) = fixture()
        defer { _ = base }
        if case .success = set.resolve("../outside") { XCTFail("expected forbidden") }
        if case .success = set.resolve("sub/../../outside") { XCTFail("expected forbidden") }
        let resolved = try! set.resolve("sub/../other").get()
        XCTAssertEqual(resolved, set.firstRoot + "/other")
    }

    // core/crates/remote/src/roots.rs::sibling_prefix_is_not_inside
    func testSiblingPrefixIsNotInside() {
        let (base, set) = fixture()
        defer { _ = base }
        let sibling = base.join("a2")
        try? FileManager.default.createDirectory(atPath: sibling, withIntermediateDirectories: true)
        if case .success = set.resolve(sibling) { XCTFail("expected forbidden") }
    }

    // core/crates/remote/src/roots.rs::nonexistent_tail_inside_root_is_allowed
    func testNonexistentTailInsideRootIsAllowed() {
        let (base, set) = fixture()
        defer { _ = base }
        let resolved = try! set.resolve("new/deep/file.rs").get()
        XCTAssertEqual(resolved, set.firstRoot + "/new/deep/file.rs")
    }

    // core/crates/remote/src/roots.rs::resolve_cwd_none_is_first_root
    func testResolveCwdNoneIsFirstRoot() {
        let (base, set) = fixture()
        defer { _ = base }
        XCTAssertEqual(try! set.resolveCwd(nil).get(), set.firstRoot)
        XCTAssertEqual(try! set.resolveCwd("sub").get(), set.firstRoot + "/sub")
        if case .success = set.resolveCwd("/etc") { XCTFail("expected forbidden") }
    }

    // core/crates/remote/src/roots.rs::tilde_expands_to_home
    func testTildeExpandsToHome() {
        let home = "/home/tester"
        XCTAssertEqual(expandTilde("~", home: home), home)
        XCTAssertEqual(expandTilde("~/work/x", home: home), "/home/tester/work/x")
        XCTAssertEqual(expandTilde("~other/x", home: home), "~other/x")
        XCTAssertEqual(expandTilde("a/~", home: home), "a/~")
        XCTAssertEqual(expandTilde("~/x", home: nil), "~/x")
    }

    // core/crates/remote/src/roots.rs::new_rejects_missing_and_file_roots
    func testNewRejectsMissingAndFileRoots() {
        let base = TempRoot(label: "roots-bad")
        defer { _ = base }
        let missing = base.join("nope")
        XCTAssertThrowsError(try RootSet(roots: [missing])) { error in
            guard case RootError.missing(let path) = error else {
                XCTFail("expected Missing, got \(error)")
                return
            }
            XCTAssertTrue(path.hasSuffix("nope"), path)
        }
        let file = base.write("a/file.txt", "x")
        XCTAssertThrowsError(try RootSet(roots: [file])) { error in
            guard case RootError.notADirectory(let path) = error else {
                XCTFail("expected NotADirectory, got \(error)")
                return
            }
            XCTAssertTrue(path.hasSuffix("file.txt"), path)
        }
        XCTAssertThrowsError(try RootSet(roots: [])) { error in
            XCTAssertEqual(error as? RootError, .empty)
        }
    }

    // core/crates/remote/src/roots.rs::new_canonicalizes_and_deduplicates
    func testNewCanonicalizesAndDeduplicates() {
        let (base, set) = fixture()
        defer { _ = base }
        let again = try! RootSet(roots: [
            set.firstRoot + "/.",
            set.firstRoot + "/",
            set.roots[1],
        ])
        XCTAssertEqual(again.roots.count, 2)
        XCTAssertEqual(again.firstRoot, set.firstRoot)
    }

    // core/crates/remote/src/roots.rs::symlink_escape_is_forbidden_but_internal_symlink_is_allowed
    func testSymlinkEscapeIsForbiddenButInternalSymlinkIsAllowed() {
        let (base, set) = fixture()
        defer { _ = base }
        let outside = base.join("outside")
        _ = base.write("outside/secret.txt", "s")
        _ = base.symlink(outside, at: "a/escape")
        if case .success = set.resolve("escape") { XCTFail("expected forbidden") }
        if case .success = set.resolve("escape/secret.txt") { XCTFail("expected forbidden") }

        let b = set.roots[1]
        _ = base.symlink(b, at: "a/to-b")
        XCTAssertEqual(try! set.resolve("to-b").get(), b)
        XCTAssertEqual(try! set.resolve("to-b/deep.rs").get(), b + "/deep.rs")
    }

    // core/crates/remote/src/roots.rs::lexical_normalize_clamps_at_root
    func testLexicalNormalizeClampsAtRoot() {
        XCTAssertEqual(lexicalNormalize("/a/b/../../c"), "/c")
        XCTAssertEqual(lexicalNormalize("/../x"), "/x")
        XCTAssertEqual(lexicalNormalize("/a/./b/"), "/a/b")
    }
}
