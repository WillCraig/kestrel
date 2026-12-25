import XCTest
import Foundation
@testable import KestrelGit

final class CloneConfigTests: XCTestCase {
    private var root: String!

    override func setUpWithError() throws {
        root = makeTempDir("clone-config")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    private func write(_ text: String, to path: String) throws {
        let parent = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    private func makeSeededRemote(
        label: String,
        branch: String = "main",
        extraBranch: String? = nil
    ) throws -> (barePath: String, tip: String, extraTip: String?) {
        let barePath = root + "/\(label).git"
        let sourcePath = root + "/\(label)-source"
        let bare = try Repository.initRepository(
            at: barePath,
            options: InitOptions(initialBranch: branch, bare: true),
            remoteTransport: RoutingRemoteTransport())
        let source = try Repository.initRepository(
            at: sourcePath,
            options: InitOptions(
                initialBranch: branch,
                identity: Identity("Clone Test", "clone@example.com")),
            remoteTransport: RoutingRemoteTransport())
        try write("hello\n", to: sourcePath + "/hello.txt")
        try source.stageFile("hello.txt")
        let tip = try source.commit(CommitOptions(message: "initial"))
        let push = try source.push(
            remote: .url(barePath),
            refspecs: ["refs/heads/\(branch):refs/heads/\(branch)"],
            options: RemoteOptions(cancel: CancelToken()))
        XCTAssertTrue(push.unpackOk)
        XCTAssertEqual(bare.resolveRef("refs/heads/\(branch)"), tip)

        var extraTip: String?
        if let extra = extraBranch {
            _ = try source.createBranch(extra)
            try source.checkoutBranch(extra)
            try write("feature\n", to: sourcePath + "/feature.txt")
            try source.stageFile("feature.txt")
            let oid = try source.commit(CommitOptions(message: "feature"))
            let featurePush = try source.push(
                remote: .url(barePath),
                refspecs: ["refs/heads/\(extra):refs/heads/\(extra)"],
                options: RemoteOptions(cancel: CancelToken()))
            XCTAssertTrue(featurePush.unpackOk)
            try source.checkoutBranch(branch)
            extraTip = oid
        }
        return (barePath, tip, extraTip)
    }

    // MARK: - Init + identity + config writing

    func testInitCreatesWorkingRepositoryAndIdentityCommits() throws {
        let path = root + "/fresh/nested/repo"
        let repo = try Repository.initRepository(
            at: path,
            options: InitOptions(
                initialBranch: "main",
                identity: Identity("Fresh User", "fresh@example.com")),
            remoteTransport: RoutingRemoteTransport())
        XCTAssertFalse(repo.isBare)
        XCTAssertEqual(repo.branchName, "main")
        XCTAssertEqual(repo.identity(), Identity("Fresh User", "fresh@example.com"))
        XCTAssertEqual(repo.configValues()["core.bare"], "false")
        XCTAssertEqual(repo.configValues()["core.repositoryformatversion"], "0")
        XCTAssertNil(repo.resolveRef("refs/heads/main"))

        // Initializing over the same path refuses to clobber the repo.
        XCTAssertThrowsError(
            try Repository.initRepository(at: path, options: InitOptions())
        ) { error in
            XCTAssertTrue("\(error)".contains("already exists"), "\(error)")
        }

        // Writing a file + committing works on the freshly created repo.
        try write("one\n", to: path + "/a.txt")
        try repo.stageFile("a.txt")
        let oid = try repo.commit(CommitOptions(message: "first"))
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), oid)
        XCTAssertEqual(try repo.status().count, 0)
    }

    func testBareInitHasNoWorktreeAndRoundTripsThroughOpen() throws {
        let path = root + "/bare.git"
        _ = try Repository.initRepository(
            at: path, options: InitOptions(initialBranch: "trunk", bare: true))
        let bare = try Repository.open(path)
        XCTAssertTrue(bare.isBare)
        XCTAssertNil(bare.workDirURL)
        XCTAssertEqual(bare.branchName, "trunk")
        XCTAssertEqual(bare.configValues()["core.bare"], "true")
    }

    func testConfigWriterPreservesCommentsAndUpdatesExistingSection() throws {
        let path = root + "/cfg"
        _ = try Repository.initRepository(at: path)
        let configPath = path + "/.git/config"
        try write(
            """
            # top comment
            [core]
            \trepositoryformatversion = 0
            \tfilemode = true
            \tbare = false
            [user]
            \tname = Old Name
            \tname = Duplicate
            \temail = old@example.com
            # trailing comment
            [alias]
            \tco = checkout
            """, to: configPath)

        let repo = try Repository.open(path)
        try repo.setIdentity(name: "New Name", email: "new@example.com")
        let text = try String(contentsOfFile: configPath, encoding: .utf8)
        XCTAssertTrue(text.contains("# top comment"))
        XCTAssertTrue(text.contains("# trailing comment"))
        XCTAssertTrue(text.contains("[alias]\n\tco = checkout"))
        XCTAssertFalse(text.contains("Old Name"))
        XCTAssertFalse(text.contains("Duplicate"))
        XCTAssertTrue(text.contains("\tname = New Name"))
        XCTAssertTrue(text.contains("\temail = new@example.com"))
        XCTAssertEqual(repo.identity(), Identity("New Name", "new@example.com"))

        // Quoted subsection round-trips and preserves other sections.
        try write(
            """
            [remote "origin"]
            \turl = https://example.com/a.git
            [branch "feature/x"]
            \tremote = origin
            """, to: configPath)
        try repo.setRemoteURL("origin", url: "https://example.com/b.git")
        let values = repo.configValues()
        XCTAssertEqual(values["remote.origin.url"], "https://example.com/b.git")
        XCTAssertEqual(values["branch.feature/x.remote"], "origin")
        let updated = try String(contentsOfFile: configPath, encoding: .utf8)
        XCTAssertEqual(updated.components(separatedBy: "[remote").count, 2)
        XCTAssertTrue(updated.contains("url = https://example.com/b.git"))

        // Removing a key leaves the rest intact.
        try repo.setConfigValue(section: "branch", subsection: "feature/x", key: "remote", value: nil)
        XCTAssertNil(repo.configValues()["branch.feature/x.remote"])
    }

    func testConfigWriterAddsSectionWhenMissingAndQuotesValues() throws {
        let path = root + "/cfg-add"
        _ = try Repository.initRepository(at: path)
        let repo = try Repository.open(path)
        try repo.setConfigValue(section: "user", key: "name", value: "Name With # Hash")
        try repo.setConfigValue(section: "user", key: "email", value: "quoted@example.com")
        let text = try String(contentsOfFile: path + "/.git/config", encoding: .utf8)
        XCTAssertTrue(text.contains("name = \"Name With # Hash\""))
        XCTAssertEqual(repo.configValues()["user.name"], "Name With # Hash")
        XCTAssertEqual(repo.configValues()["user.email"], "quoted@example.com")
    }

    func testConfigWriterRejectsInjectionAndSymlinkedConfig() throws {
        let path = root + "/cfg-bad"
        _ = try Repository.initRepository(at: path)
        let repo = try Repository.open(path)
        XCTAssertThrowsError(
            try repo.setConfigValue(section: "user", key: "name", value: "a\n[remote \"x\"]")
        )
        XCTAssertThrowsError(
            try repo.setConfigValue(section: "user", key: "bad key", value: "x")
        )
        XCTAssertThrowsError(try repo.setIdentity(name: "A <B>", email: "a@b.com"))
        XCTAssertThrowsError(try repo.setIdentity(name: "A", email: "not-an-email"))
        XCTAssertThrowsError(try repo.setRemoteURL("origin", url: "ftp://example.com/x"))

        let configPath = path + "/.git/config"
        let target = root + "/outside.txt"
        try write("do not touch\n", to: target)
        try FileManager.default.removeItem(atPath: configPath)
        try FileManager.default.createSymbolicLink(atPath: configPath, withDestinationPath: target)
        XCTAssertThrowsError(try repo.setIdentity(name: "A", email: "a@b.com"))
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "do not touch\n")
    }

    func testRemoteURLValidation() {
        XCTAssertNil(remoteURLValidationError("https://github.com/owner/repo.git"))
        XCTAssertNil(remoteURLValidationError("http://example.com:8080/repo.git"))
        XCTAssertNil(remoteURLValidationError("ssh://git@example.com:22/owner/repo.git"))
        XCTAssertNil(remoteURLValidationError("git@github.com:owner/repo.git"))
        XCTAssertNil(remoteURLValidationError("file:///tmp/remote.git"))
        XCTAssertNil(remoteURLValidationError("/tmp/local repo/.git"))
        XCTAssertNotNil(remoteURLValidationError(""))
        XCTAssertNotNil(remoteURLValidationError(" ftp://example.com/repo.git"))
        XCTAssertNotNil(remoteURLValidationError("https://user:secret@example.com/repo.git"))
        XCTAssertNotNil(remoteURLValidationError("https:///missing-host"))
        XCTAssertNotNil(remoteURLValidationError("file://remotehost/tmp/repo"))
        XCTAssertNotNil(remoteURLValidationError("https://example.com/repo.git\n[x]"))
    }

    // MARK: - Clone

    func testCloneLocalBareRemoteChecksOutDefaultBranchAndConfiguresOrigin() throws {
        let seeded = try makeSeededRemote(label: "local-bare")
        let dest = root + "/cloned-local"
        let progress = RecordingCloneProgress()
        let outcome = try Repository.clone(
            from: seeded.barePath,
            to: dest,
            options: CloneOptions(
                remoteOptions: RemoteOptions(progress: progress, cancel: CancelToken()),
                identity: Identity("Cloned User", "cloned@example.com")))

        XCTAssertEqual(outcome.branch, "main")
        XCTAssertEqual(outcome.headOid, seeded.tip)
        let repo = outcome.repository
        XCTAssertEqual(repo.branchName, "main")
        XCTAssertEqual(try String(contentsOfFile: dest + "/hello.txt", encoding: .utf8), "hello\n")
        XCTAssertEqual(repo.remoteURL(named: "origin"), seeded.barePath)
        let values = repo.configValues()
        XCTAssertEqual(values["remote.origin.fetch"], "+refs/heads/*:refs/remotes/origin/*")
        XCTAssertEqual(values["branch.main.remote"], "origin")
        XCTAssertEqual(values["branch.main.merge"], "refs/heads/main")
        XCTAssertEqual(repo.identity(), Identity("Cloned User", "cloned@example.com"))
        XCTAssertEqual(try repo.status().count, 0)
        XCTAssertTrue(progress.phases.contains("clone: initializing"))
        XCTAssertTrue(progress.phases.contains("clone: fetching"))
        XCTAssertTrue(progress.phases.contains("clone: checkout"))
        XCTAssertTrue(progress.phases.contains("clone: done"))

        // Committing immediately after clone works with the saved identity.
        try write("two\n", to: dest + "/hello.txt")
        try repo.stageFile("hello.txt")
        let second = try repo.commit(CommitOptions(message: "second"))
        XCTAssertNotEqual(second, seeded.tip)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), second)
    }

    func testCloneFileURLAndNonMainDefaultBranch() throws {
        let seeded = try makeSeededRemote(label: "master-bare", branch: "master")
        let dest = root + "/cloned-file-url"
        let fileURL = URL(fileURLWithPath: seeded.barePath).absoluteString
        XCTAssertTrue(fileURL.hasPrefix("file://"))
        let outcome = try Repository.clone(
            from: fileURL,
            to: dest,
            options: CloneOptions(remoteOptions: RemoteOptions(cancel: CancelToken())))
        XCTAssertEqual(outcome.branch, "master")
        XCTAssertEqual(outcome.headOid, seeded.tip)
        XCTAssertEqual(outcome.repository.remoteURL(named: "origin"), fileURL)
        XCTAssertEqual(outcome.repository.branchName, "master")
        XCTAssertEqual(
            try String(contentsOfFile: dest + "/hello.txt", encoding: .utf8), "hello\n")
    }

    func testCloneExplicitBranch() throws {
        let seeded = try makeSeededRemote(
            label: "branch-bare", branch: "main", extraBranch: "feature/x")
        let dest = root + "/cloned-feature"
        let outcome = try Repository.clone(
            from: seeded.barePath,
            to: dest,
            options: CloneOptions(
                remoteOptions: RemoteOptions(cancel: CancelToken()),
                branch: "feature/x"))
        XCTAssertEqual(outcome.branch, "feature/x")
        XCTAssertEqual(outcome.headOid, seeded.extraTip)
        XCTAssertEqual(
            try String(contentsOfFile: dest + "/feature.txt", encoding: .utf8), "feature\n")
        XCTAssertEqual(outcome.repository.branchName, "feature/x")

        // Missing branch fails cleanly and removes the failed clone.
        let missingDest = root + "/missing-branch"
        XCTAssertThrowsError(
            try Repository.clone(
                from: seeded.barePath,
                to: missingDest,
                options: CloneOptions(
                    remoteOptions: RemoteOptions(cancel: CancelToken()),
                    branch: "does-not-exist"))
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingDest))
    }

    func testCloneEmptyRemoteLeavesUnbornRepository() throws {
        let barePath = root + "/empty.git"
        _ = try Repository.initRepository(
            at: barePath,
            options: InitOptions(initialBranch: "main", bare: true),
            remoteTransport: RoutingRemoteTransport())
        let dest = root + "/cloned-empty"
        let outcome = try Repository.clone(
            from: barePath,
            to: dest,
            options: CloneOptions(remoteOptions: RemoteOptions(cancel: CancelToken())))
        XCTAssertNil(outcome.branch)
        XCTAssertNil(outcome.headOid)
        XCTAssertEqual(outcome.repository.branchName, "main")
        XCTAssertNil(outcome.repository.resolveRef("refs/heads/main"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest + "/.git/HEAD"))
    }

    func testCloneRejectsNonEmptyDestinationAndCleansUpOnFailure() throws {
        let seeded = try makeSeededRemote(label: "cleanup")
        let nonEmpty = root + "/non-empty"
        try write("keep\n", to: nonEmpty + "/existing.txt")
        XCTAssertThrowsError(
            try Repository.clone(
                from: seeded.barePath,
                to: nonEmpty,
                options: CloneOptions(remoteOptions: RemoteOptions(cancel: CancelToken())))
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: nonEmpty + "/.git"))
        XCTAssertEqual(
            try String(contentsOfFile: nonEmpty + "/existing.txt", encoding: .utf8), "keep\n")

        // Existing empty destination: failure leaves it empty.
        let emptyDest = root + "/empty-existing"
        try FileManager.default.createDirectory(atPath: emptyDest, withIntermediateDirectories: true)
        XCTAssertThrowsError(
            try Repository.clone(
                from: root + "/does-not-exist.git",
                to: emptyDest,
                options: CloneOptions(remoteOptions: RemoteOptions(cancel: CancelToken())))
        )
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: emptyDest), [])

        // New destination: failure removes it entirely.
        let freshDest = root + "/fresh-failed"
        XCTAssertThrowsError(
            try Repository.clone(
                from: root + "/does-not-exist.git",
                to: freshDest,
                options: CloneOptions(remoteOptions: RemoteOptions(cancel: CancelToken())))
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshDest))
    }

    func testCloneCancellationAbortsAndCleansUp() throws {
        let seeded = try makeSeededRemote(label: "cancel")
        let dest = root + "/cancelled"
        let token = CancelToken()
        token.cancel()
        XCTAssertThrowsError(
            try Repository.clone(
                from: seeded.barePath,
                to: dest,
                options: CloneOptions(remoteOptions: RemoteOptions(cancel: token)))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest))
    }

    func testCloneOverSmartHTTPUsesExistingTransport() throws {
        let seeded = try makeSeededRemote(label: "http-clone")
        let bareDir = seeded.barePath
        let server = try TestHTTPServer { request in
            if request.method == "GET", request.path.hasPrefix("/repo.git/info/refs"),
                request.path.contains("service=git-upload-pack")
            {
                do {
                    let ad = try uploadPackAdvertisement(bareDir: bareDir)
                    return TestHTTPServer.Response(
                        status: 200,
                        headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                        body: ad)
                } catch {
                    return TestHTTPServer.Response(status: 500, body: Array("\(error)".utf8))
                }
            }
            if request.method == "POST", request.path == "/repo.git/git-upload-pack" {
                do {
                    let body = try runUploadPack(bareDir: bareDir, body: request.body)
                    return TestHTTPServer.Response(
                        status: 200,
                        headers: ["Content-Type": "application/x-git-upload-pack-result"],
                        body: body)
                } catch {
                    return TestHTTPServer.Response(status: 500, body: Array("\(error)".utf8))
                }
            }
            return TestHTTPServer.Response(status: 404, body: Array("not found".utf8))
        }
        defer { server.stop() }
        let url = "http://127.0.0.1:\(server.port)/repo.git"
        let dest = root + "/cloned-http"
        let outcome = try Repository.clone(
            from: url,
            to: dest,
            options: CloneOptions(remoteOptions: RemoteOptions(cancel: CancelToken())))
        XCTAssertEqual(outcome.branch, "main")
        XCTAssertEqual(outcome.headOid, seeded.tip)
        XCTAssertEqual(outcome.repository.remoteURL(named: "origin"), url)
        XCTAssertEqual(
            try String(contentsOfFile: dest + "/hello.txt", encoding: .utf8), "hello\n")
    }
}

private final class RecordingCloneProgress: ProgressSink, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func progress(_ event: ProgressEvent) {
        lock.lock()
        stored.append(event.phase)
        lock.unlock()
    }

    var phases: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
