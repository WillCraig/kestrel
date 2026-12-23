import KestrelGit
import XCTest

@testable import Kestrel

/// S9 source-control cutover coverage: the model runs on KestrelGit,
/// real local/HTTP transports move commits between repositories, SSH
/// host-key verification is fail-closed, HTTPS auth failures surface,
/// and in-flight sync can be cancelled.
final class SourceControlCutoverTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "KestrelSourceControlCutover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        URLProtocolStub.handler = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - KestrelGit-built fixture repositories (no git CLI)

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @discardableResult
    private func initRepo(
        at root: URL,
        bare: Bool = false,
        remoteURL: String? = nil,
        trackOriginMain: Bool = true
    ) throws -> URL {
        let gitDir = bare ? root : root.appendingPathComponent(".git", isDirectory: true)
        for dir in [
            gitDir.appendingPathComponent("objects/info", isDirectory: true),
            gitDir.appendingPathComponent("objects/pack", isDirectory: true),
            gitDir.appendingPathComponent("refs/heads", isDirectory: true),
            gitDir.appendingPathComponent("refs/tags", isDirectory: true),
        ] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try write("ref: refs/heads/main\n", to: gitDir.appendingPathComponent("HEAD"))
        var config = """
            [core]
            \trepositoryformatversion = 0
            \tfilemode = true
            \tbare = \(bare ? "true" : "false")
            [user]
            \tname = Cutover Test
            \temail = cutover@example.com

            """
        if let remoteURL {
            config += """
                [remote "origin"]
                \turl = \(remoteURL)
                \tfetch = +refs/heads/*:refs/remotes/origin/*

                """
            if trackOriginMain {
                config += """
                    [branch "main"]
                    \tremote = origin
                    \tmerge = refs/heads/main

                    """
            }
        }
        try write(config, to: gitDir.appendingPathComponent("config"))
        return root
    }

    private func open(_ root: URL) throws -> Repository {
        try Repository.discover(root.path, remoteTransport: RoutingRemoteTransport())
    }

    private func commit(
        repo: Repository,
        file: String,
        content: String,
        message: String,
        in root: URL
    ) throws -> String {
        try write(content, to: root.appendingPathComponent(file))
        try repo.stageFile(file)
        return try repo.commit(CommitOptions(message: message))
    }

    private func makeLocalRepoWithCommit(_ name: String) throws -> (root: URL, oid: String) {
        let root = tempRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try initRepo(at: root)
        let repo = try open(root)
        let oid = try commit(
            repo: repo, file: "a.txt", content: "one\n", message: "initial", in: root)
        return (root, oid)
    }

    // MARK: - Model operations on KestrelGit

    @MainActor
    func testModelOperationsCoverStageHunkDiscardBranchLogAmend() async throws {
        let (root, _) = try makeLocalRepoWithCommit("ops")
        let code = """
            one
            two
            three
            four
            five
            six
            seven
            eight
            nine
            ten

            """
        let repo = try open(root)
        _ = try commit(repo: repo, file: "code.txt", content: code, message: "add code", in: root)

        let modified =
            code
            .replacingOccurrences(of: "two\n", with: "TWO\n")
            .replacingOccurrences(of: "nine\n", with: "NINE\n")
        try write(modified, to: root.appendingPathComponent("code.txt"))

        let model = SourceControlModel()
        await model.load(root: root)
        XCTAssertEqual(model.loadState, .ready)
        XCTAssertEqual(model.changeCount, 1)
        let entry = try XCTUnwrap(model.report?.entries.first(where: { $0.path == "code.txt" }))
        let diffs = await model.diffs(for: entry)
        XCTAssertEqual(diffs.unstaged.count, 2)
        XCTAssertFalse(diffs.binary)

        // Hunk-level stage: first hunk only; second remains unstaged.
        await model.stageHunk(path: "code.txt", hunk: diffs.unstaged[0].core)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.stagedCount, 1)
        do {
            let stagedDiffs = await model.diffs(for: entry)
            XCTAssertEqual(stagedDiffs.staged.count, 1)
            XCTAssertEqual(stagedDiffs.unstaged.count, 1)
            await model.unstageHunk(path: "code.txt", hunk: stagedDiffs.staged[0].core)
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(model.stagedCount, 0)
        }

        // Discard one hunk then discard the whole file.
        let afterUnstage = await model.diffs(for: entry)
        XCTAssertEqual(afterUnstage.unstaged.count, 2)
        await model.discardHunk(path: "code.txt", hunk: afterUnstage.unstaged[1].core)
        XCTAssertNil(model.errorMessage)
        let content = try String(
            contentsOf: root.appendingPathComponent("code.txt"), encoding: .utf8)
        XCTAssertTrue(content.contains("TWO\n"))
        XCTAssertTrue(content.contains("nine\n"))
        XCTAssertEqual(model.changeCount, 1)

        await model.discardFile(path: "code.txt")
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.changeCount, 0)
        XCTAssertEqual(
            try String(contentsOf: root.appendingPathComponent("code.txt"), encoding: .utf8), code)

        // Stage/unstage file operations.
        try write(modified, to: root.appendingPathComponent("code.txt"))
        await model.stage(path: "code.txt")
        XCTAssertEqual(model.stagedCount, 1)
        await model.unstage(path: "code.txt")
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.stagedCount, 0)

        // Commit and amend.
        await model.stage(path: "code.txt")
        model.commitMessage = "model commit"
        XCTAssertTrue(model.canCommit)
        await model.commit()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.commitMessage, "")
        let afterCommit = try repo.status()
        XCTAssertTrue(afterCommit.isEmpty)

        model.amend = true
        model.commitMessage = "model commit reworded"
        await model.commit()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.amend)
        let log = await model.log(limit: 5)
        XCTAssertEqual(log.first?.summary, "model commit reworded")
        XCTAssertEqual(log.first?.parents.count, 1)

        // Branch create / checkout / delete through the model.
        await model.createBranch(name: "topic/one")
        XCTAssertNil(model.errorMessage)
        let topic = try XCTUnwrap(model.branches.first(where: { $0.name == "topic/one" }))
        await model.checkout(branch: topic)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.currentBranch?.name, "topic/one")
        let main = try XCTUnwrap(model.branches.first(where: { $0.name == "main" }))
        await model.checkout(branch: main)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.currentBranch?.name, "main")
        await model.deleteBranch(topic, force: false)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.branches.first(where: { $0.name == "topic/one" }))
    }

    // MARK: - Local bare remote round-trip

    @MainActor
    func testLocalBareRemotePushFetchPullRoundTripAndDivergedPull() async throws {
        let bareURL = tempRoot.appendingPathComponent("remote.git", isDirectory: true)
        try FileManager.default.createDirectory(at: bareURL, withIntermediateDirectories: true)
        try initRepo(at: bareURL, bare: true)

        let rootA = tempRoot.appendingPathComponent("repoA", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try initRepo(at: rootA, remoteURL: bareURL.path)
        let repoA = try open(rootA)
        _ = try commit(repo: repoA, file: "a.txt", content: "one\n", message: "A1", in: rootA)

        let modelA = SourceControlModel()
        await modelA.load(root: rootA)
        XCTAssertEqual(modelA.loadState, .ready)
        XCTAssertEqual(modelA.remoteName, "origin")
        XCTAssertTrue(modelA.canSyncRemote)
        XCTAssertNil(modelA.remoteUnavailableMessage)

        await modelA.push()
        XCTAssertNil(modelA.errorMessage)
        let bare = try open(bareURL)
        let pushedTip = try XCTUnwrap(bare.resolveRef("refs/heads/main"))
        XCTAssertEqual(pushedTip, try repoA.resolveRef("refs/heads/main"))

        // Second clone-like repo starts unborn, fetches and fast-forwards.
        let rootB = tempRoot.appendingPathComponent("repoB", isDirectory: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)
        try initRepo(at: rootB, remoteURL: bareURL.path)
        let modelB = SourceControlModel()
        await modelB.load(root: rootB)
        XCTAssertEqual(modelB.loadState, .ready)
        XCTAssertTrue(modelB.canSyncRemote)
        await modelB.fetch()
        XCTAssertNil(modelB.errorMessage)
        XCTAssertTrue(modelB.branches.contains(where: { $0.isRemote && $0.name == "origin/main" }))

        await modelB.pull()
        XCTAssertNil(modelB.errorMessage)
        XCTAssertEqual(
            try String(contentsOf: rootB.appendingPathComponent("a.txt"), encoding: .utf8),
            "one\n")
        XCTAssertEqual(modelB.currentBranch?.name, "main")

        // B commits and pushes; A fetches and pulls the fast-forward.
        let repoB = try open(rootB)
        _ = try commit(repo: repoB, file: "b.txt", content: "two\n", message: "B1", in: rootB)
        await modelB.stage(path: "b.txt")
        XCTAssertNil(modelB.errorMessage)
        // The direct KestrelGit commit above staged and committed; the
        // model stage is a no-op refresh check, then push from the model.
        await modelB.push()
        XCTAssertNil(modelB.errorMessage)
        let tipAfterB = try repoB.resolveRef("refs/heads/main")

        await modelA.fetch()
        XCTAssertNil(modelA.errorMessage)
        await modelA.pull()
        XCTAssertNil(modelA.errorMessage)
        XCTAssertEqual(
            try String(contentsOf: rootA.appendingPathComponent("b.txt"), encoding: .utf8),
            "two\n")
        XCTAssertEqual(try repoA.resolveRef("refs/heads/main"), tipAfterB)

        // Diverged pull surfaces a fast-forward-only refusal honestly.
        _ = try commit(
            repo: repoA, file: "a-local.txt", content: "local\n", message: "A-local", in: rootA)
        _ = try commit(
            repo: repoB, file: "b-remote.txt", content: "remote\n", message: "B-remote", in: rootB)
        await modelB.push()
        XCTAssertNil(modelB.errorMessage)
        await modelA.pull()
        let message = try XCTUnwrap(modelA.errorMessage)
        XCTAssertTrue(message.contains("diverged"), "unexpected message: \(message)")
        XCTAssertTrue(message.contains("fast-forward"), "unexpected message: \(message)")
        // Local worktree and branch were not mutated by the refused pull.
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: rootA.appendingPathComponent("a-local.txt").path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: rootA.appendingPathComponent("b-remote.txt").path))
    }

    // MARK: - Smart HTTP through URLProtocol stub

    private func pktLine(_ text: String) -> [UInt8] {
        let payload = Array(text.utf8)
        let hex = String(format: "%04x", payload.count + 4)
        return Array(hex.utf8) + payload
    }

    private func advertisement(service: String, refs: [(oid: String, name: String, caps: String?)])
        -> [UInt8]
    {
        var out = pktLine("# service=\(service)\n")
        out += [0x30, 0x30, 0x30, 0x30]
        for (index, ref) in refs.enumerated() {
            let line: String
            if index == 0, let caps = ref.caps {
                line = "\(ref.oid) \(ref.name)\0\(caps)\n"
            } else {
                line = "\(ref.oid) \(ref.name)\n"
            }
            out += pktLine(line)
        }
        out += [0x30, 0x30, 0x30, 0x30]
        return out
    }

    @MainActor
    func testSmartHTTPFetchPullPushWithURLProtocolStub() async throws {
        let root = tempRoot.appendingPathComponent("httpRepo", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try initRepo(at: root, remoteURL: "http://stub.example/repo.git")
        let repo = try open(root)
        let oidA = try commit(repo: repo, file: "file.txt", content: "A\n", message: "A", in: root)

        // Create commit B on a temporary branch, then return to main so B
        // exists in the object store but main/refs/remotes do not point at it.
        _ = try repo.createBranch("advance")
        try repo.checkoutBranch("advance")
        let oidB = try commit(repo: repo, file: "file.txt", content: "B\n", message: "B", in: root)
        try repo.checkoutBranch("main")
        try repo.deleteBranch("advance", force: true)
        XCTAssertEqual(try repo.resolveRef("refs/heads/main"), oidA)
        XCTAssertNotEqual(oidA, oidB)

        let lock = NSLock()
        var requests: [(method: String, path: String, query: String?, authorization: String?)] = []
        URLProtocolStub.handler = { request in
            let url = try XCTUnwrap(request.url)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            lock.lock()
            requests.append(
                (
                    method: request.httpMethod ?? "",
                    path: components.path,
                    query: components.query,
                    authorization: request.value(forHTTPHeaderField: "Authorization")
                ))
            lock.unlock()
            if components.path == "/repo.git/info/refs",
                components.query == "service=git-upload-pack"
            {
                return (
                    200,
                    ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    self.advertisement(
                        service: "git-upload-pack",
                        refs: [
                            (
                                oid: oidB, name: "refs/heads/main",
                                caps: "side-band-64k ofs-delta symref=HEAD:refs/heads/main"
                            ),
                            (oid: oidB, name: "HEAD", caps: nil),
                        ])
                )
            }
            if components.path == "/repo.git/info/refs",
                components.query == "service=git-receive-pack"
            {
                return (
                    200,
                    ["Content-Type": "application/x-git-receive-pack-advertisement"],
                    self.advertisement(
                        service: "git-receive-pack",
                        refs: [
                            (oid: oidB, name: "refs/heads/main", caps: "report-status")
                        ])
                )
            }
            if components.path == "/repo.git/git-receive-pack", request.httpMethod == "POST" {
                var body = self.pktLine("unpack ok\n")
                body += self.pktLine("ok refs/heads/main\n")
                body += [0x30, 0x30, 0x30, 0x30]
                return (200, ["Content-Type": "application/x-git-receive-pack-result"], body)
            }
            if components.path == "/repo.git/git-upload-pack", request.httpMethod == "POST" {
                return (500, ["Content-Type": "text/plain"], Array("unexpected pack request".utf8))
            }
            return (404, ["Content-Type": "text/plain"], Array("not found".utf8))
        }
        defer { URLProtocolStub.handler = nil }

        let httpTransport = SmartHTTPRemoteTransport(
            timeout: 5, urlProtocolClasses: [URLProtocolStub.self])
        let model = SourceControlModel(
            remoteEnvironment: SourceControlRemoteEnvironment(
                credentials: nil,
                ssh: nil,
                httpTransport: httpTransport,
                sshTransport: nil,
                localTransport: nil))
        await model.load(root: root)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.remoteName, "origin")
        XCTAssertNotEqual(model.remoteURL?.contains("password"), true)
        XCTAssertTrue(model.canSyncRemote)

        await model.fetch()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try repo.resolveRef("refs/remotes/origin/main"), oidB)

        await model.pull()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(
            try String(contentsOf: root.appendingPathComponent("file.txt"), encoding: .utf8),
            "B\n")
        XCTAssertEqual(try repo.resolveRef("refs/heads/main"), oidB)

        // New local commit C pushed over the stubbed smart-HTTP receive-pack.
        try write("C\n", to: root.appendingPathComponent("file.txt"))
        await model.stage(path: "file.txt")
        model.commitMessage = "C"
        await model.commit()
        XCTAssertNil(model.errorMessage)
        let oidC = try XCTUnwrap(try repo.resolveRef("refs/heads/main"))
        XCTAssertNotEqual(oidC, oidB)

        await model.push()
        XCTAssertNil(model.errorMessage)

        lock.lock()
        let recorded = requests
        lock.unlock()
        XCTAssertTrue(
            recorded.contains { $0.method == "GET" && $0.query == "service=git-upload-pack" })
        XCTAssertTrue(
            recorded.contains {
                $0.method == "GET" && $0.path == "/repo.git/info/refs"
                    && $0.query == "service=git-receive-pack"
            })
        XCTAssertTrue(
            recorded.contains {
                $0.method == "POST" && $0.path == "/repo.git/git-receive-pack"
            })
        // No credentials configured or leaked on the requests.
        XCTAssertTrue(recorded.allSatisfy { $0.authorization == nil })
    }

    @MainActor
    func testSmartHTTPAuthenticationFailureSurfacesInModel() async throws {
        let root = tempRoot.appendingPathComponent("privateRepo", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try initRepo(at: root, remoteURL: "http://stub.example/private.git")
        let repo = try open(root)
        _ = try commit(repo: repo, file: "a.txt", content: "a\n", message: "A", in: root)

        URLProtocolStub.handler = { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertFalse(url.absoluteString.contains("secret"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return (
                401,
                [
                    "Content-Type": "text/plain",
                    "WWW-Authenticate": "Basic realm=\"private\"",
                ],
                []
            )
        }
        defer { URLProtocolStub.handler = nil }

        let httpTransport = SmartHTTPRemoteTransport(
            timeout: 5, urlProtocolClasses: [URLProtocolStub.self])
        let model = SourceControlModel(
            remoteEnvironment: SourceControlRemoteEnvironment(
                credentials: nil,
                ssh: nil,
                httpTransport: httpTransport,
                sshTransport: nil,
                localTransport: nil))
        await model.load(root: root)
        XCTAssertTrue(model.canSyncRemote)
        await model.fetch()
        let message = try XCTUnwrap(model.errorMessage)
        XCTAssertTrue(message.contains("401"), "unexpected message: \(message)")
        XCTAssertTrue(message.contains("authentication"), "unexpected message: \(message)")
        XCTAssertFalse(message.contains("secret"))
        XCTAssertFalse(model.isWorking)
    }

    private final class InMemoryCredentialProvider: CredentialProvider, @unchecked Sendable {
        let credential: Credential
        private let lock = NSLock()
        private var queries = 0
        private var stored: [String: Credential] = [:]

        init(credential: Credential) {
            self.credential = credential
        }

        var queryCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return queries
        }

        var storedCredentials: [String: Credential] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func getCredentials(_ request: CredentialRequest) -> Credential? {
            lock.lock()
            queries += 1
            lock.unlock()
            return credential
        }

        func storeCredentials(_ url: String, _ credential: Credential) {
            lock.lock()
            stored[url] = credential
            lock.unlock()
        }
    }

    @MainActor
    func testHTTPSBasicCredentialProviderRetrySucceeds() async throws {
        let root = tempRoot.appendingPathComponent("basicRepo", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try initRepo(at: root, remoteURL: "http://stub.example/private.git")
        let repo = try open(root)
        let oid = try commit(repo: repo, file: "a.txt", content: "a\n", message: "A", in: root)
        let expectedAuth = "Basic " + Data("user:pass".utf8).base64EncodedString()
        let lock = NSLock()
        var sawAuthorizedRequest = false
        URLProtocolStub.handler = { request in
            let url = try XCTUnwrap(request.url)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            if request.value(forHTTPHeaderField: "Authorization") == expectedAuth {
                lock.lock()
                sawAuthorizedRequest = true
                lock.unlock()
                if components.query == "service=git-upload-pack" {
                    return (
                        200,
                        ["Content-Type": "application/x-git-upload-pack-advertisement"],
                        self.advertisement(
                            service: "git-upload-pack",
                            refs: [
                                (
                                    oid: oid, name: "refs/heads/main",
                                    caps: "symref=HEAD:refs/heads/main"
                                )
                            ])
                    )
                }
            }
            return (
                401,
                [
                    "Content-Type": "text/plain",
                    "WWW-Authenticate": "Basic realm=\"private\"",
                ],
                []
            )
        }
        defer { URLProtocolStub.handler = nil }

        let credentials = InMemoryCredentialProvider(
            credential: Credential(username: "user", password: "pass"))
        let httpTransport = SmartHTTPRemoteTransport(
            timeout: 5, urlProtocolClasses: [URLProtocolStub.self])
        let model = SourceControlModel(
            remoteEnvironment: SourceControlRemoteEnvironment(
                credentials: credentials,
                ssh: nil,
                httpTransport: httpTransport,
                sshTransport: nil,
                localTransport: nil))
        await model.load(root: root)
        XCTAssertTrue(model.canSyncRemote)
        await model.fetch()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(credentials.queryCount, 1)
        lock.lock()
        let sawAuthorized = sawAuthorizedRequest
        lock.unlock()
        XCTAssertTrue(sawAuthorized)
        XCTAssertEqual(
            credentials.storedCredentials["http://stub.example/private.git"]?.username, "user")
        XCTAssertFalse((model.errorMessage ?? "").contains("pass"))
    }

    // MARK: - Credential provider normalization

    func testKeychainCredentialOriginNormalization() {
        XCTAssertEqual(
            KeychainGitCredentialProvider.originKey(for: "https://user:pw@GitHub.com/repo.git"),
            "https://github.com:443")
        XCTAssertEqual(
            KeychainGitCredentialProvider.originKey(for: "http://example.com:8080/x"),
            "http://example.com:8080")
        XCTAssertNil(KeychainGitCredentialProvider.originKey(for: "not a url"))
    }

    // MARK: - SSH host-key policy (fail closed)

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T
        init(_ value: T) { stored = value }
        var value: T {
            get {
                lock.lock()
                defer { lock.unlock() }
                return stored
            }
            set {
                lock.lock()
                stored = newValue
                lock.unlock()
            }
        }
    }

    func testSSHHostKeyRejectsUnknownWithoutPromptAndChangedPinnedKey() {
        let suiteName = "SourceControlCutoverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = RemoteKnownHostsStore(defaults: defaults)

        // No prompt handler: unknown key is rejected fail-closed.
        let noPrompt = SourceControlSSHAuthProvider(knownHosts: store)
        XCTAssertFalse(
            noPrompt.checkHostKey(
                host: "github.com", port: 22, fingerprintSha256B64: "unknown-fp"))
        XCTAssertNil(store.pin(host: "github.com", port: 22))

        // Trust prompt answers true; pin is recorded for host:port.
        let calls = LockedBox<[(String, UInt16, String)]>([])
        let trusting = SourceControlSSHAuthProvider(
            knownHosts: store,
            promptHandler: { host, port, fingerprint, _, _ in
                var current = calls.value
                current.append((host, port, fingerprint))
                calls.value = current
                return true
            })
        XCTAssertTrue(
            trusting.checkHostKey(
                host: "github.com", port: 2222, fingerprintSha256B64: "SHA256:abc123="))
        XCTAssertEqual(store.pin(host: "github.com", port: 2222)?.fingerprint, "abc123")
        XCTAssertEqual(calls.value.count, 1)
        XCTAssertEqual(calls.value.first?.0, "github.com")
        XCTAssertEqual(calls.value.first?.1, 2222)
        XCTAssertEqual(calls.value.first?.2, "abc123")

        // Same host/port/fingerprint uses the pin; no second prompt.
        XCTAssertTrue(
            trusting.checkHostKey(
                host: "github.com", port: 2222, fingerprintSha256B64: "abc123"))
        XCTAssertEqual(calls.value.count, 1)

        // Changed key on the pinned endpoint is rejected and never re-pinned.
        XCTAssertFalse(
            trusting.checkHostKey(
                host: "github.com", port: 2222, fingerprintSha256B64: "different"))
        XCTAssertEqual(calls.value.count, 1)
        XCTAssertEqual(store.pin(host: "github.com", port: 2222)?.fingerprint, "abc123")

        // Different port is a different endpoint and prompts independently.
        XCTAssertTrue(
            trusting.checkHostKey(
                host: "github.com", port: 22, fingerprintSha256B64: "other"))
        XCTAssertEqual(calls.value.count, 2)
        XCTAssertEqual(store.pin(host: "github.com", port: 22)?.fingerprint, "other")
    }

    func testSSHHostKeyPromptRejectionAndTimeoutFailClosed() {
        let suiteName = "SourceControlCutoverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = RemoteKnownHostsStore(defaults: defaults)

        let rejecting = SourceControlSSHAuthProvider(
            knownHosts: store,
            promptHandler: { _, _, _, _, _ in false })
        XCTAssertFalse(
            rejecting.checkHostKey(
                host: "example.com", port: 22, fingerprintSha256B64: "fp"))
        XCTAssertNil(store.pin(host: "example.com", port: 22))

        let timingOut = SourceControlSSHAuthProvider(
            knownHosts: store,
            promptHandler: { _, _, _, _, _ in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return true
            },
            promptTimeout: 0.05)
        XCTAssertFalse(
            timingOut.checkHostKey(
                host: "slow.example.com", port: 22, fingerprintSha256B64: "fp"))
        XCTAssertNil(store.pin(host: "slow.example.com", port: 22))
    }

    @MainActor
    func testSSHHostKeyPromptDoesNotBlockMainActor() async {
        let suiteName = "SourceControlCutoverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = RemoteKnownHostsStore(defaults: defaults)
        let visited = LockedBox(false)
        let provider = SourceControlSSHAuthProvider(
            knownHosts: store,
            promptHandler: { host, port, fingerprint, _, _ in
                await MainActor.run {
                    XCTAssertEqual(host, "hang.example.com")
                    XCTAssertEqual(port, 2200)
                    XCTAssertEqual(fingerprint, "fp-main")
                    visited.value = true
                }
                return true
            })
        let accepted = await Task.detached {
            provider.checkHostKey(
                host: "hang.example.com", port: 2200, fingerprintSha256B64: "fp-main")
        }.value
        XCTAssertTrue(accepted)
        XCTAssertTrue(visited.value)
        XCTAssertEqual(store.pin(host: "hang.example.com", port: 2200)?.fingerprint, "fp-main")
    }

    func testSSHPrivateKeyComesFromInjectedPEMProvider() {
        let provider = SourceControlSSHAuthProvider(
            knownHosts: RemoteKnownHostsStore(
                defaults: UserDefaults(suiteName: UUID().uuidString)!),
            pemProvider: { user, host in
                user == "git" && host == "example.com" ? "PEM-DATA" : nil
            })
        XCTAssertEqual(
            provider.privateKey(user: "git", host: "example.com"),
            Data("PEM-DATA".utf8))
        XCTAssertNil(provider.privateKey(user: "git", host: "other.example.com"))
    }

    // MARK: - Cancellation

    private final class BlockingTransport: GitRemoteTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var startedFlag = false
        private var cancelledSeen = false

        var isAvailable: Bool { true }
        var started: Bool {
            lock.lock()
            defer { lock.unlock() }
            return startedFlag
        }
        var observedCancellation: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelledSeen
        }

        private func run(_ options: RemoteOptions) throws -> Never {
            lock.lock()
            startedFlag = true
            lock.unlock()
            while true {
                if options.cancel.isCancelled {
                    lock.lock()
                    cancelledSeen = true
                    lock.unlock()
                    throw GitError.cancelled
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }

        func fetch(repository: Repository, remote: RemoteRef, options: RemoteOptions) throws
            -> FetchOutcome
        {
            try run(options)
        }

        func pull(repository: Repository, remote: RemoteRef, options: RemoteOptions) throws
            -> PullOutcome
        {
            try run(options)
        }

        func push(
            repository: Repository, remote: RemoteRef, refspecs: [String], options: RemoteOptions
        ) throws -> PushOutcome {
            try run(options)
        }
    }

    @MainActor
    func testModelCancellationAbortsInFlightTransport() async throws {
        let root = tempRoot.appendingPathComponent("cancelRepo", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try initRepo(at: root, remoteURL: "https://cancel.example/repo.git")
        let repo = try open(root)
        _ = try commit(repo: repo, file: "a.txt", content: "a\n", message: "A", in: root)

        let transport = BlockingTransport()
        let model = SourceControlModel(
            remoteEnvironment: SourceControlRemoteEnvironment(
                credentials: nil,
                ssh: nil,
                httpTransport: transport,
                sshTransport: nil,
                localTransport: nil))
        await model.load(root: root)
        XCTAssertTrue(model.canSyncRemote)

        let fetchTask = Task { await model.fetch() }
        var waited = 0.0
        while !transport.started && waited < 5.0 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 0.01
        }
        XCTAssertTrue(transport.started)
        XCTAssertTrue(model.isSyncing)
        XCTAssertTrue(model.isWorking)
        model.cancelRemoteSync()
        await fetchTask.value
        XCTAssertTrue(transport.observedCancellation)
        XCTAssertEqual(model.errorMessage, "Operation cancelled.")
        XCTAssertFalse(model.isSyncing)
        XCTAssertFalse(model.isWorking)
        XCTAssertNil(model.progressText)
    }
}

// MARK: - URLProtocol stub

private final class URLProtocolStub: URLProtocol {
    typealias Handler = (URLRequest) throws -> (Int, [String: String], [UInt8])

    private static let lock = NSLock()
    private static var storedHandler: Handler?

    static var handler: Handler? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedHandler
        }
        set {
            lock.lock()
            storedHandler = newValue
            lock.unlock()
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, headers, body) = try handler(request)
            guard let url = request.url,
                let response = HTTPURLResponse(
                    url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: Data(body))
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
