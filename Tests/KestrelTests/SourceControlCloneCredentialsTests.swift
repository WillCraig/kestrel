import XCTest
import KestrelGit

@testable import Kestrel

/// Coverage for issue #185: clone UI/model, remote URL editor, git identity
/// prompt-once flow, HTTPS credential screen model, and SSH key selection.
final class SourceControlCloneCredentialsTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "KestrelCloneCredentials-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func makeLocalRemote(label: String) throws -> (bare: URL, tip: String) {
        let bareURL = tempRoot.appendingPathComponent("\(label).git", isDirectory: true)
        let sourceURL = tempRoot.appendingPathComponent("\(label)-source", isDirectory: true)
        let bare = try Repository.initRepository(
            at: bareURL.path,
            options: InitOptions(initialBranch: "main", bare: true),
            remoteTransport: RoutingRemoteTransport())
        let source = try Repository.initRepository(
            at: sourceURL.path,
            options: InitOptions(
                initialBranch: "main",
                identity: Identity("Seed User", "seed@example.com")),
            remoteTransport: RoutingRemoteTransport())
        try write("hello from remote\n", to: sourceURL.appendingPathComponent("README.md"))
        try source.stageFile("README.md")
        let tip = try source.commit(CommitOptions(message: "initial"))
        let outcome = try source.push(
            remote: .url(bareURL.path),
            refspecs: ["refs/heads/main:refs/heads/main"],
            options: RemoteOptions(cancel: CancelToken()))
        XCTAssertTrue(outcome.unpackOk)
        XCTAssertEqual(bare.resolveRef("refs/heads/main"), tip)
        return (bareURL, tip)
    }

    // MARK: - Identity prompt

    @MainActor
    func testCommitPromptsForIdentityOnceSavesToRepoConfigAndCommits() async throws {
        let root = tempRoot.appendingPathComponent("identity-repo", isDirectory: true)
        let repo = try Repository.initRepository(
            at: root.path, remoteTransport: RoutingRemoteTransport())
        try write("one\n", to: root.appendingPathComponent("a.txt"))
        try repo.stageFile("a.txt")

        let model = SourceControlModel()
        await model.load(root: root)
        XCTAssertEqual(model.loadState, .ready)
        XCTAssertNil(repo.identity())
        model.commitMessage = "first commit"
        XCTAssertTrue(model.canCommit)
        await model.commit()
        XCTAssertTrue(model.identityPrompt)
        XCTAssertNil(repo.resolveRef("refs/heads/main"))
        XCTAssertTrue(try repo.status().count > 0)

        // Invalid identity stays on the prompt with a clear error.
        let invalid = await model.submitIdentity(name: "", email: "bad")
        XCTAssertFalse(invalid)
        XCTAssertTrue(model.identityPrompt)
        XCTAssertNotNil(model.identityError)

        let saved = await model.submitIdentity(name: "Model User", email: "model@example.com")
        XCTAssertTrue(saved)
        XCTAssertFalse(model.identityPrompt)
        XCTAssertEqual(repo.identity(), Identity("Model User", "model@example.com"))
        XCTAssertEqual(repo.configValues()["user.name"], "Model User")
        XCTAssertEqual(repo.configValues()["user.email"], "model@example.com")
        XCTAssertNotNil(repo.resolveRef("refs/heads/main"))
        XCTAssertEqual(model.commitMessage, "")
        XCTAssertNil(model.errorMessage)

        // A second commit uses the saved identity without prompting.
        try write("two\n", to: root.appendingPathComponent("a.txt"))
        await model.stage(path: "a.txt")
        model.commitMessage = "second commit"
        await model.commit()
        XCTAssertFalse(model.identityPrompt)
        XCTAssertNil(model.errorMessage)
        let log = await model.log(limit: 5)
        XCTAssertEqual(log.first?.summary, "second commit")
        XCTAssertEqual(log.last?.summary, "first commit")
        XCTAssertEqual(log.last?.authorName, "Model User")
    }

    @MainActor
    func testCancelIdentityPromptLeavesCommitUnperformed() async throws {
        let root = tempRoot.appendingPathComponent("identity-cancel", isDirectory: true)
        let repo = try Repository.initRepository(
            at: root.path, remoteTransport: RoutingRemoteTransport())
        try write("one\n", to: root.appendingPathComponent("a.txt"))
        try repo.stageFile("a.txt")
        let model = SourceControlModel()
        await model.load(root: root)
        model.commitMessage = "not yet"
        await model.commit()
        XCTAssertTrue(model.identityPrompt)
        model.cancelIdentityPrompt()
        XCTAssertFalse(model.identityPrompt)
        XCTAssertNil(repo.resolveRef("refs/heads/main"))
        XCTAssertEqual(model.commitMessage, "not yet")
    }

    // MARK: - Remote URL editor

    @MainActor
    func testRemoteURLEditorValidatesAndSavesToGitConfig() async throws {
        let root = tempRoot.appendingPathComponent("remote-url-repo", isDirectory: true)
        let repo = try Repository.initRepository(
            at: root.path, remoteTransport: RoutingRemoteTransport())
        let model = SourceControlModel()
        await model.load(root: root)
        XCTAssertEqual(model.loadState, .ready)
        XCTAssertNil(model.remoteName)
        XCTAssertNil(model.remoteURL)

        // Validation errors surface clearly and do not write config.
        let bad = await model.updateRemoteURL("ftp://example.com/x.git")
        XCTAssertFalse(bad)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(repo.remoteURL(named: "origin"))

        let withPassword = await model.updateRemoteURL("https://user:token@example.com/x.git")
        XCTAssertFalse(withPassword)
        XCTAssertTrue(model.errorMessage?.contains("password") == true)
        XCTAssertNil(repo.remoteURL(named: "origin"))

        let saved = await model.updateRemoteURL("https://example.com/one.git")
        XCTAssertTrue(saved)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(repo.remoteURL(named: "origin"), "https://example.com/one.git")
        XCTAssertEqual(model.remoteName, "origin")
        XCTAssertEqual(model.remoteURL, "https://example.com/one.git")
        XCTAssertTrue(model.canSyncRemote)
        XCTAssertEqual(
            repo.configValues()["remote.origin.fetch"],
            "+refs/heads/*:refs/remotes/origin/*")

        // Editing again updates the same section in place.
        let edited = await model.updateRemoteURL("ssh://git@example.com/two.git")
        XCTAssertTrue(edited)
        XCTAssertEqual(repo.remoteURL(named: "origin"), "ssh://git@example.com/two.git")
        XCTAssertEqual(model.remoteURL, "ssh://git@example.com/two.git")
        let configText = try String(
            contentsOf: root.appendingPathComponent(".git/config"), encoding: .utf8)
        XCTAssertEqual(configText.components(separatedBy: "[remote \"origin\"]").count, 2)
    }

    @MainActor
    func testRemoteURLDisplayRedactsPasswordAndUnchangedSavePreservesIt() async throws {
        let root = tempRoot.appendingPathComponent("remote-redact", isDirectory: true)
        let repo = try Repository.initRepository(
            at: root.path, remoteTransport: RoutingRemoteTransport())
        try repo.setConfigValue(
            section: "remote", subsection: "origin", key: "url",
            value: "https://user:supersecret@example.com/secret.git")
        let model = SourceControlModel()
        await model.load(root: root)
        let displayed = try XCTUnwrap(model.remoteURL)
        XCTAssertFalse(displayed.contains("supersecret"))
        XCTAssertTrue(displayed.contains("***"))

        // Saving the redacted display unchanged keeps the raw stored URL.
        let saved = await model.updateRemoteURL(displayed)
        XCTAssertTrue(saved)
        XCTAssertEqual(
            repo.remoteURL(named: "origin"),
            "https://user:supersecret@example.com/secret.git")
        XCTAssertFalse((model.errorMessage ?? "").contains("supersecret"))
    }

    // MARK: - Clone model

    @MainActor
    func testCloneModelClonesLocalBareRemoteAndUpdatesDestination() async throws {
        let remote = try makeLocalRemote(label: "clone-model")
        let parent = tempRoot.appendingPathComponent("clones", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let model = RepositoryCloneModel(defaultParentDirectory: parent)
        model.updateURL(remote.bare.path)
        XCTAssertEqual(model.repoName, "clone-model")
        XCTAssertNil(model.validationMessage)
        XCTAssertTrue(model.canClone)
        XCTAssertEqual(
            model.destinationURL.standardizedFileURL.path,
            parent.appendingPathComponent("clone-model").path)

        let destination = await model.clone()
        let cloned = try XCTUnwrap(destination)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isCloning)
        XCTAssertNil(model.progressText)
        XCTAssertEqual(cloned.standardizedFileURL.path, model.destinationURL.path)
        let repo = try Repository.open(cloned.path, remoteTransport: RoutingRemoteTransport())
        XCTAssertEqual(repo.branchName, "main")
        XCTAssertEqual(repo.remoteURL(named: "origin"), remote.bare.path)
        XCTAssertEqual(
            try String(contentsOf: cloned.appendingPathComponent("README.md"), encoding: .utf8),
            "hello from remote\n")
        XCTAssertEqual(try repo.status().count, 0)
    }

    @MainActor
    func testCloneModelSuggestsNamesAndValidatesForm() {
        let model = RepositoryCloneModel(defaultParentDirectory: tempRoot)
        model.updateURL("https://github.com/owner/My-Repo.git")
        XCTAssertEqual(model.repoName, "My-Repo")
        XCTAssertNil(model.validationMessage)

        model.updateURL("git@github.com:owner/ssh-repo.git")
        XCTAssertEqual(model.repoName, "ssh-repo")

        model.updateURL("/local/path/to/bare.git")
        XCTAssertEqual(model.repoName, "bare")

        model.updateURL("https://github.com/owner/repo.git/")
        XCTAssertEqual(model.repoName, "repo")

        model.updateURL("")
        XCTAssertEqual(model.repoName, "")
        XCTAssertEqual(model.validationMessage, "Enter a repository URL.")

        model.updateURL("https://github.com/owner/repo.git")
        model.updateRepoName("bad/name")
        XCTAssertNotNil(model.validationMessage)
        XCTAssertFalse(model.canClone)

        model.updateRepoName("good-name")
        XCTAssertNil(model.validationMessage)
        model.updateURL("ftp://example.com/repo.git")
        XCTAssertNotNil(model.validationMessage)
    }

    private final class CloneBlockingTransport: GitRemoteTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var startedFlag = false
        private var cancelledFlag = false

        var isAvailable: Bool { true }
        var started: Bool {
            lock.lock()
            defer { lock.unlock() }
            return startedFlag
        }
        var sawCancellation: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelledFlag
        }

        private func block(_ options: RemoteOptions) throws -> Never {
            lock.lock()
            startedFlag = true
            lock.unlock()
            while true {
                if options.cancel.isCancelled {
                    lock.lock()
                    cancelledFlag = true
                    lock.unlock()
                    throw GitError.cancelled
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }

        func fetch(repository: Repository, remote: RemoteRef, options: RemoteOptions) throws
            -> FetchOutcome
        {
            try block(options)
        }

        func pull(repository: Repository, remote: RemoteRef, options: RemoteOptions) throws
            -> PullOutcome
        {
            try block(options)
        }

        func push(
            repository: Repository, remote: RemoteRef, refspecs: [String], options: RemoteOptions
        ) throws -> PushOutcome {
            try block(options)
        }
    }

    @MainActor
    func testCloneModelCancelAbortsInFlightAndCleansDestination() async throws {
        let parent = tempRoot.appendingPathComponent("clone-cancel", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let transport = CloneBlockingTransport()
        let model = RepositoryCloneModel(
            remoteEnvironment: SourceControlRemoteEnvironment(
                credentials: nil,
                ssh: nil,
                httpTransport: transport,
                sshTransport: nil,
                localTransport: nil),
            defaultParentDirectory: parent)
        model.updateURL("https://slow.example/repo.git")
        let destination = model.destinationURL
        let task = Task { await model.clone() }
        var waited = 0.0
        while !transport.started && waited < 5.0 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 0.01
        }
        XCTAssertTrue(transport.started)
        XCTAssertTrue(model.isCloning)
        model.cancel()
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertTrue(transport.sawCancellation)
        XCTAssertEqual(model.errorMessage, "Clone cancelled.")
        XCTAssertFalse(model.isCloning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    // MARK: - Credentials model

    private final class InMemoryCredentialStore: GitCredentialStoring {
        var storage: [String: (username: String, password: String)] = [:]
        var failSaveWith: Error?
        var failListWith: Error?
        var failRemoveWith: Error?

        func storeCredential(url: String, username: String, password: String) throws {
            if let failSaveWith { throw failSaveWith }
            let account =
                KeychainGitCredentialProvider.originKey(for: url)
                ?? url.trimmingCharacters(in: .whitespacesAndNewlines)
            storage[account] = (username, password)
        }

        func removeCredential(account: String) throws {
            if let failRemoveWith { throw failRemoveWith }
            storage.removeValue(forKey: account)
        }

        func credentialSummaries() throws -> [GitCredentialSummary] {
            if let failListWith { throw failListWith }
            return storage.map { GitCredentialSummary(account: $0.key, username: $0.value.username) }
                .sorted { $0.account < $1.account }
        }
    }

    @MainActor
    func testCredentialsModelSavesListsRemovesWithoutExposingSecret() {
        let store = InMemoryCredentialStore()
        let model = GitCredentialsModel(store: store)

        // Validation failures.
        model.url = "ftp://example.com/repo.git"
        model.username = "user"
        XCTAssertFalse(model.save(token: "tok"))
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(store.storage.isEmpty)

        model.url = "https://github.com/owner/repo.git"
        model.username = ""
        XCTAssertFalse(model.save(token: "tok"))
        XCTAssertTrue(store.storage.isEmpty)

        model.username = "user"
        XCTAssertFalse(model.save(token: ""))
        XCTAssertTrue(store.storage.isEmpty)

        // Save succeeds and exposes only origin + username.
        let secret = "ghp_supersecrettokenvalue"
        XCTAssertTrue(model.save(token: secret))
        XCTAssertNil(model.errorMessage)
        XCTAssertNotNil(model.statusMessage)
        XCTAssertEqual(model.url, "")
        XCTAssertEqual(model.username, "")
        XCTAssertEqual(model.saved.count, 1)
        XCTAssertEqual(model.saved.first?.account, "https://github.com:443")
        XCTAssertEqual(model.saved.first?.username, "user")
        XCTAssertEqual(store.storage["https://github.com:443"]?.password, secret)
        XCTAssertFalse((model.statusMessage ?? "").contains(secret))
        XCTAssertFalse((model.errorMessage ?? "").contains(secret))

        // Second save for another port lists both origins.
        model.url = "https://gitlab.example:8443/team/app.git"
        model.username = "bot"
        XCTAssertTrue(model.save(token: "token-2"))
        XCTAssertEqual(model.saved.count, 2)
        XCTAssertTrue(model.saved.contains { $0.account == "https://gitlab.example:8443" })

        // Remove deletes from the store and refreshes the list.
        let first = model.saved[0]
        XCTAssertTrue(model.remove(first))
        XCTAssertNil(store.storage[first.account])
        XCTAssertEqual(model.saved.count, 1)
        XCTAssertFalse((model.statusMessage ?? "").contains(secret))
    }

    @MainActor
    func testCredentialsModelSurfacesKeychainErrorsIncludingUnsignedSimulator() {
        let store = InMemoryCredentialStore()
        store.failSaveWith = GitCredentialStoreError.keychain(-34018)
        let model = GitCredentialsModel(store: store)
        model.url = "https://github.com/owner/repo.git"
        model.username = "user"
        let secret = "ghp_neverprint"
        XCTAssertFalse(model.save(token: secret))
        let message = model.errorMessage ?? ""
        XCTAssertTrue(message.contains("-34018"), "unexpected message: \(message)")
        XCTAssertFalse(message.contains(secret))
        XCTAssertTrue(model.saved.isEmpty)
    }

    // MARK: - SSH key selection for git

    @MainActor
    func testPreferredSSHKeyForGitOverridesHostMatchAndFallsBack() throws {
        let suiteName = "SourceControlCloneCredentials-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keyStore = InMemorySSHKeyStore()
        let tokenStore = InMemoryTokenStore()
        let store = RemoteHostStore(
            defaults: defaults, keyStore: keyStore, tokenStore: tokenStore)
        store.ensureLoaded()
        let first = try store.generateKey(label: "git key")
        let second = try store.generateKey(label: "host key")
        try store.saveHost(
            RemoteHost(
                name: "GitHub", host: "github.com", port: 22, username: "git", keyID: second.id))
        let firstPEM = try XCTUnwrap(keyStore.loadPrivateKey(id: first.id))
        let secondPEM = try XCTUnwrap(keyStore.loadPrivateKey(id: second.id))

        let knownHosts = RemoteKnownHostsStore(defaults: defaults)
        let provider = SourceControlSSHAuthProvider(knownHosts: knownHosts)
        let coordinator = RemoteHostKeyPromptCoordinator()

        // Explicit pick wins over the host-matched key.
        provider.attach(
            remoteStore: store,
            promptCoordinator: coordinator,
            preferredKeyID: first.id,
            defaults: defaults)
        XCTAssertEqual(
            provider.privateKey(user: "git", host: "github.com"),
            Data(firstPEM.utf8))

        // Picking the host's key uses that key.
        provider.attach(
            remoteStore: store,
            promptCoordinator: coordinator,
            preferredKeyID: second.id,
            defaults: defaults)
        XCTAssertEqual(
            provider.privateKey(user: "git", host: "github.com"),
            Data(secondPEM.utf8))

        // No explicit pick and no stored setting: falls back to host match.
        provider.attach(
            remoteStore: store,
            promptCoordinator: coordinator,
            preferredKeyID: nil,
            defaults: defaults)
        XCTAssertEqual(
            provider.privateKey(user: "git", host: "github.com"),
            Data(secondPEM.utf8))

        // Stored UserDefaults key is honored when no explicit pick is passed.
        defaults.set(first.id.uuidString, forKey: SourceControlSSHAuthProvider.gitSSHKeyDefaultsKey)
        provider.attach(
            remoteStore: store,
            promptCoordinator: coordinator,
            preferredKeyID: nil,
            defaults: defaults)
        XCTAssertEqual(
            provider.privateKey(user: "github.com", host: "github.com"),
            Data(firstPEM.utf8))
    }
}
