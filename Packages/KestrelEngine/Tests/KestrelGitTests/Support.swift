import XCTest
import Foundation
@testable import KestrelGit

private let tempCounter = NSLock()
private var tempCounterValue: Int = 0

func nextTempNumber() -> Int {
    tempCounter.lock()
    let value = tempCounterValue
    tempCounterValue += 1
    tempCounter.unlock()
    return value
}

func makeTempDir(_ label: String) -> String {
    let n = nextTempNumber()
    let dir = NSTemporaryDirectory() + "kestrel-git-test-\(getpid())-\(label)-\(n)"
    try? FileManager.default.removeItem(atPath: dir)
    try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

@discardableResult
func runGitTool(
    dir: String,
    args: [String],
    home: String? = nil
) -> (ok: Bool, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: dir)
    var env = ProcessInfo.processInfo.environment
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    if let home {
        env["HOME"] = home
        env["GIT_CONFIG_GLOBAL"] = home + "/.gitconfig"
    }
    for key in [
        "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_AUTHOR_DATE",
        "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_COMMITTER_DATE",
        "GIT_CONFIG_COUNT",
    ] {
        env.removeValue(forKey: key)
    }
    process.environment = env
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
    } catch {
        fatalError("failed to spawn `/usr/bin/git`: \(error)")
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let output = String(decoding: data, as: UTF8.self)
    return (process.terminationStatus == 0, output)
}

final class TestRepo {
    let dir: String
    let home: String

    init(
        label: String = "repo",
        bare: Bool = false,
        configureIdentity: Bool = true,
        initialize: Bool = true
    ) {
        self.dir = makeTempDir(label)
        self.home = dir + "-home"
        try? FileManager.default.removeItem(atPath: home)
        try! FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        if initialize {
            if bare {
                gitOk(["init", "--bare", "-b", "main"])
            } else {
                gitOk(["init", "-b", "main"])
            }
            if configureIdentity {
                configure()
            }
        }
    }

    func configure() {
        gitOk(["config", "user.email", "kestrel-test@example.com"])
        gitOk(["config", "user.name", "Kestrel Test"])
        gitOk(["config", "commit.gpgsign", "false"])
    }

    deinit {
        try? FileManager.default.removeItem(atPath: dir)
        try? FileManager.default.removeItem(atPath: home)
    }

    @discardableResult
    func git(_ args: [String]) -> (Bool, String) {
        runGitTool(dir: dir, args: args, home: home)
    }

    @discardableResult
    func gitIn(_ otherDir: String, _ args: [String]) -> (Bool, String) {
        runGitTool(dir: otherDir, args: args, home: home)
    }

    func gitOk(_ args: [String], file: StaticString = #filePath, line: UInt = #line) {
        let (ok, out) = git(args)
        XCTAssertTrue(ok, "git \(args) failed in \(dir):\n\(out)", file: file, line: line)
    }

    func gitOut(_ args: [String]) -> String {
        let (ok, out) = git(args)
        XCTAssertTrue(ok, "git \(args) failed:\n\(out)")
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
    }

    func write(_ rel: String, _ contents: String) {
        writeBytes(rel, Array(contents.utf8))
    }

    func writeBytes(_ rel: String, _ contents: [UInt8]) {
        let path = dir + "/" + rel
        let parent = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        do {
            try Data(contents).write(to: URL(fileURLWithPath: path))
        } catch {
            XCTFail("write \(path): \(error)")
        }
    }

    func read(_ rel: String) -> String {
        let data = try! Data(contentsOf: URL(fileURLWithPath: dir + "/" + rel))
        return String(decoding: data, as: UTF8.self)
    }

    func readBytes(_ rel: String) -> [UInt8] {
        [UInt8](try! Data(contentsOf: URL(fileURLWithPath: dir + "/" + rel)))
    }

    func exists(_ rel: String) -> Bool {
        FileManager.default.fileExists(atPath: dir + "/" + rel)
    }

    func commitAll(_ message: String) {
        gitOk(["add", "-A"])
        gitOk(["commit", "-m", message])
    }

    func open() throws -> Repository {
        try Repository.open(dir)
    }

    func status() throws -> [FileStatusEntry] {
        try open().status()
    }

    func statusFiles() throws -> [FileStatusEntry] {
        try open().statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false), cancel: CancelToken())
    }

    func entry(_ path: String) throws -> FileStatusEntry? {
        findEntry(try status(), path)
    }

    func indexContent(_ path: String) -> String {
        gitOut(["show", ":\(path)"]).trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
    }

    func indexBytes() -> [UInt8] {
        [UInt8](try! Data(contentsOf: URL(fileURLWithPath: dir + "/.git/index")))
    }
}

func findEntry(_ entries: [FileStatusEntry], _ path: String) -> FileStatusEntry? {
    entries.first { $0.path == path }
}

func hunk(_ old: Range<Int>, _ new: Range<Int>) -> Hunk {
    Hunk(oldRange: old, newRange: new)
}

func applyOK(
    old: [String],
    new: [String],
    hunks: [Hunk],
    file: StaticString = #filePath,
    line: UInt = #line
) {
    var out: [String] = []
    var oi = 0
    var ni = 0
    for hunk in hunks {
        XCTAssertGreaterThanOrEqual(hunk.oldRange.lowerBound, oi, "old ranges overlap: \(hunks)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(hunk.newRange.lowerBound, ni, "new ranges overlap: \(hunks)", file: file, line: line)
        XCTAssertLessThanOrEqual(hunk.oldRange.upperBound, old.count, file: file, line: line)
        XCTAssertLessThanOrEqual(hunk.newRange.upperBound, new.count, file: file, line: line)
        XCTAssertLessThanOrEqual(hunk.oldRange.lowerBound, hunk.oldRange.upperBound, file: file, line: line)
        XCTAssertLessThanOrEqual(hunk.newRange.lowerBound, hunk.newRange.upperBound, file: file, line: line)
        let gapOld = Array(old[oi..<hunk.oldRange.lowerBound])
        let gapNew = Array(new[ni..<hunk.newRange.lowerBound])
        XCTAssertEqual(gapOld, gapNew, "unaligned gap: \(hunks)", file: file, line: line)
        out.append(contentsOf: gapOld)
        out.append(contentsOf: new[hunk.newRange.lowerBound..<hunk.newRange.upperBound])
        oi = hunk.oldRange.upperBound
        ni = hunk.newRange.upperBound
    }
    XCTAssertEqual(Array(old[oi...]), Array(new[ni...]), "tail lines differ: \(hunks)", file: file, line: line)
    out.append(contentsOf: old[oi...])
    XCTAssertEqual(out, new, "applying hunks must reconstruct new", file: file, line: line)
}

/// Smallest window covering every difference between two texts.
func changedSpanForTest(old: [String], new: [String]) -> EditWindow {
    var prefix = 0
    while prefix < old.count && prefix < new.count && old[prefix] == new[prefix] { prefix += 1 }
    let maxSuffix = min(old.count - prefix, new.count - prefix)
    var suffix = 0
    while suffix < maxSuffix && old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
    return EditWindow(
        oldRange: prefix..<(old.count - suffix),
        newRange: prefix..<(new.count - suffix))
}
