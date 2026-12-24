import XCTest
import Foundation
@testable import KestrelGit

private func basicAuthorization(_ username: String, _ password: String) -> String {
    let raw = "\(username):\(password)"
    return "Basic " + Data(raw.utf8).base64EncodedString()
}

final class HTTPAuthTransportTests: XCTestCase {
    func testFetchUsesBasicAuthProviderRetriesOnceStoresAndReusesAuthForPost() throws {
        let fixture = try HTTPGitFixture(label: "auth-fetch")
        let expected = basicAuthorization("will", "secret-token")
        let serving = fixture.makeUploadPackHandler(authorization: "will:secret-token")
        let server = try TestHTTPServer(handler: serving)
        defer { server.stop() }
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let provider = TestCredentialProvider(
            credential: Credential(username: "will", password: "secret-token"))
        let sink = HTTPTestProgressSink()
        let options = RemoteOptions(
            credentials: provider,
            progress: sink,
            cancel: CancelToken())

        let outcome = try repo.fetch(
            remote: .url(fixture.httpURL(port: server.port)), options: options)
        XCTAssertTrue(outcome.receivedPack)
        XCTAssertEqual(
            outcome.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid,
            fixture.second)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.second)

        XCTAssertEqual(provider.requests.count, 1)
        XCTAssertEqual(
            provider.requests.first?.url,
            "http://127.0.0.1:\(server.port)/origin.git")
        XCTAssertFalse(provider.requests.first?.url.contains("secret-token") ?? true)
        XCTAssertEqual(provider.stored.count, 1)
        XCTAssertEqual(
            provider.stored.first?.url,
            "http://127.0.0.1:\(server.port)/origin.git")
        XCTAssertEqual(
            provider.stored.first?.credential,
            Credential(username: "will", password: "secret-token"))

        let requests = server.requests
        XCTAssertEqual(requests.map(\.method), ["GET", "GET", "POST"])
        XCTAssertNil(requests[0].headers["authorization"])
        XCTAssertEqual(requests[1].headers["authorization"], expected)
        XCTAssertEqual(requests[2].headers["authorization"], expected)
        XCTAssertTrue(requests[1].path.contains("service=git-upload-pack"))
        XCTAssertEqual(requests[2].path, "/origin.git/git-upload-pack")
        XCTAssertTrue(sink.phases.contains("done"), "\(sink.phases)")
    }

    func testFetchAuthFailureMissingProviderAndProviderNilAreSafeAndBounded() throws {
        let fixture = try HTTPGitFixture(label: "auth-fetch-fail")
        let serving = fixture.makeUploadPackHandler(authorization: "will:secret-token")
        let server = try TestHTTPServer(handler: serving)
        defer { server.stop() }
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let url = fixture.httpURL(port: server.port)

        // Wrong password: one challenge + one retry, then a clean safe error.
        let wrong = TestCredentialProvider(
            credential: Credential(username: "will", password: "wrong-secret"))
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .url(url),
                options: RemoteOptions(credentials: wrong, cancel: CancelToken()))
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("401"), message)
            XCTAssertTrue(message.contains("authentication"), message)
            XCTAssertFalse(message.contains("wrong-secret"), message)
            XCTAssertFalse(message.contains("will:secret-token"), message)
        }
        XCTAssertEqual(wrong.requests.count, 1)
        XCTAssertTrue(wrong.stored.isEmpty)
        XCTAssertEqual(server.requests.map(\.method), ["GET", "GET"])
        XCTAssertNil(server.requests[0].headers["authorization"])
        XCTAssertEqual(
            server.requests[1].headers["authorization"],
            basicAuthorization("will", "wrong-secret"))

        // No provider at all still reports 401 cleanly and never retries.
        let beforeNoProvider = server.requests.count
        XCTAssertThrowsError(
            try repo.fetch(remote: .url(url), options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("401"), message)
            XCTAssertTrue(message.contains("authentication required"), message)
        }
        XCTAssertEqual(server.requests.count, beforeNoProvider + 1)
        XCTAssertNil(server.requests.last?.headers["authorization"])

        // A provider returning nil gives up without sending credentials.
        let empty = TestCredentialProvider(credential: nil)
        let beforeEmpty = server.requests.count
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .url(url),
                options: RemoteOptions(credentials: empty, cancel: CancelToken()))
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("401"), message)
            XCTAssertFalse(message.contains("secret-token"), message)
        }
        XCTAssertEqual(empty.requests.count, 1)
        XCTAssertEqual(server.requests.count, beforeEmpty + 1)
        XCTAssertFalse(server.requests.contains { $0.method == "POST" })
    }

    func testFetchHonorsURLUserinfoAndNeverLeaksItInErrors() throws {
        let fixture = try HTTPGitFixture(label: "auth-userinfo")
        let expected = basicAuthorization("will", "url-secret")
        let serving = fixture.makeUploadPackHandler(authorization: "will:url-secret")
        let server = try TestHTTPServer(handler: serving)
        defer { server.stop() }
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())

        let okURL =
            "http://will:url-secret@127.0.0.1:\(server.port)/origin.git"
        let outcome = try repo.fetch(
            remote: .url(okURL), options: RemoteOptions(cancel: CancelToken()))
        XCTAssertEqual(
            outcome.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid,
            fixture.second)
        XCTAssertEqual(server.requests.first?.headers["authorization"], expected)

        // Clear tracking ref so the failing fetch still reaches HTTP.
        let badURL =
            "http://will:wrong-secret@127.0.0.1:\(server.port)/origin.git"
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .url(badURL), options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            let message = String(describing: error)
            XCTAssertFalse(message.contains("wrong-secret"), message)
            XCTAssertFalse(message.contains("url-secret"), message)
            XCTAssertFalse(message.contains("will:"), message)
            XCTAssertTrue(message.contains("401"), message)
        }
        XCTAssertEqual(
            server.requests.last?.headers["authorization"],
            basicAuthorization("will", "wrong-secret"))
    }

    func testFetchSameOriginRedirectPreservesAuthAndCrossOriginRedirectNeverLeaks() throws {
        let fixture = try HTTPGitFixture(label: "auth-redirect")
        let expected = basicAuthorization("will", "redirect-secret")
        let portBox = TestPortBox()
        let server = try TestHTTPServer { request in
            let auth = request.headers["authorization"]
            if request.method == "GET", request.path.hasPrefix("/origin.git/info/refs") {
                guard auth == expected else {
                    return TestHTTPServer.Response(
                        status: 401,
                        headers: ["WWW-Authenticate": "Basic realm=\"test\""])
                }
                return TestHTTPServer.Response(
                    status: 302,
                    headers: [
                        "Location":
                            "http://127.0.0.1:\(portBox.get())/redirected/info/refs?service=git-upload-pack"
                    ])
            }
            if request.method == "GET", request.path.hasPrefix("/redirected/info/refs") {
                guard auth == expected else {
                    return TestHTTPServer.Response(
                        status: 401,
                        headers: ["WWW-Authenticate": "Basic realm=\"test\""])
                }
                guard let advertisement = try? uploadPackAdvertisement(bareDir: fixture.bareDir) else {
                    return TestHTTPServer.Response(status: 500)
                }
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: advertisement)
            }
            if request.method == "POST", request.path == "/origin.git/git-upload-pack" {
                guard auth == expected else {
                    return TestHTTPServer.Response(
                        status: 401,
                        headers: ["WWW-Authenticate": "Basic realm=\"test\""])
                }
                guard let response = try? runUploadPack(
                    bareDir: fixture.bareDir, body: request.body)
                else {
                    return TestHTTPServer.Response(status: 500)
                }
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-result"],
                    body: response)
            }
            return TestHTTPServer.Response(status: 404)
        }
        defer { server.stop() }
        portBox.set(server.port)
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let provider = TestCredentialProvider(
            credential: Credential(username: "will", password: "redirect-secret"))
        let outcome = try repo.fetch(
            remote: .url(fixture.httpURL(port: server.port)),
            options: RemoteOptions(credentials: provider, cancel: CancelToken()))
        XCTAssertEqual(
            outcome.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid,
            fixture.second)
        XCTAssertEqual(server.requests.count, 4)
        XCTAssertEqual(server.requests.map(\.method), ["GET", "GET", "GET", "POST"])
        XCTAssertNil(server.requests[0].headers["authorization"])
        for request in server.requests.dropFirst() {
            XCTAssertEqual(
                request.headers["authorization"], expected,
                "same-origin redirect/retry must keep auth: \(request.path)")
        }
        XCTAssertTrue(server.requests[2].path.hasPrefix("/redirected/info/refs"))
        XCTAssertEqual(provider.requests.count, 1)
        XCTAssertEqual(provider.stored.count, 1)

        // Cross-origin redirect with a provider credential must not be followed.
        let target = try TestHTTPServer { _ in
            TestHTTPServer.Response(
                status: 200,
                headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                body: try! uploadPackAdvertisement(bareDir: fixture.bareDir))
        }
        defer { target.stop() }
        let source = try TestHTTPServer { request in
            if request.method == "GET", request.path.hasPrefix("/origin.git/info/refs") {
                guard request.headers["authorization"] == expected else {
                    return TestHTTPServer.Response(
                        status: 401,
                        headers: ["WWW-Authenticate": "Basic realm=\"test\""])
                }
                return TestHTTPServer.Response(
                    status: 302,
                    headers: [
                        "Location":
                            "http://127.0.0.1:\(target.port)/stolen/info/refs?service=git-upload-pack"
                    ])
            }
            return TestHTTPServer.Response(status: 404)
        }
        defer { source.stop() }
        let crossProvider = TestCredentialProvider(
            credential: Credential(username: "will", password: "redirect-secret"))
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .url(fixture.httpURL(port: source.port)),
                options: RemoteOptions(credentials: crossProvider, cancel: CancelToken()))
        ) { error in
            let message = String(describing: error)
            XCTAssertFalse(message.contains("redirect-secret"), message)
            XCTAssertFalse(message.contains("will:"), message)
        }
        XCTAssertTrue(
            target.requests.isEmpty,
            "cross-origin redirect target must never receive a request/Authorization header")
        XCTAssertEqual(source.requests.count, 2)
        XCTAssertEqual(
            source.requests.last?.headers["authorization"], expected)
        XCTAssertTrue(crossProvider.stored.isEmpty)
    }

    func testPushUsesBasicAuthProviderOnDiscoveryAndReceivePackPost() throws {
        let fixture = try HTTPGitFixture(label: "auth-push", seedSecondCommit: false)
        try fixtureGitForTests(fixture.localDir, ["config", "user.email", "kestrel-test@example.com"])
        try fixtureGitForTests(fixture.localDir, ["config", "user.name", "Kestrel Test"])
        try Data("pushed\n".utf8).write(
            to: URL(fileURLWithPath: fixture.localDir + "/b.txt"))
        try fixtureGitForTests(fixture.localDir, ["add", "-A"])
        try fixtureGitForTests(fixture.localDir, ["commit", "-m", "second"])
        let tip = try fixtureGitOutputForTests(fixture.localDir, ["rev-parse", "HEAD"])
        let expected = basicAuthorization("will", "push-secret")
        let server = try TestHTTPServer(
            handler: fixture.makeReceivePackHandler(authorization: "will:push-secret"))
        defer { server.stop() }
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let provider = TestCredentialProvider(
            credential: Credential(username: "will", password: "push-secret"))
        let sink = HTTPTestProgressSink()
        let outcome = try repo.push(
            remote: .url(fixture.httpURL(port: server.port)),
            refspecs: ["main:main"],
            options: RemoteOptions(credentials: provider, progress: sink, cancel: CancelToken()))
        XCTAssertTrue(outcome.unpackOk)
        XCTAssertTrue(outcome.refs.first?.accepted ?? false)
        XCTAssertGreaterThan(outcome.packBytes, 0)
        XCTAssertEqual(
            try Repository.open(fixture.bareDir).resolveRef("refs/heads/main"), tip)
        XCTAssertEqual(provider.requests.count, 1)
        XCTAssertEqual(
            provider.requests.first?.url,
            "http://127.0.0.1:\(server.port)/origin.git")
        XCTAssertEqual(provider.stored.count, 1)
        let requests = server.requests
        XCTAssertEqual(requests.map(\.method), ["GET", "GET", "POST"])
        XCTAssertNil(requests[0].headers["authorization"])
        XCTAssertEqual(requests[1].headers["authorization"], expected)
        XCTAssertEqual(requests[2].headers["authorization"], expected)
        XCTAssertTrue(requests[1].path.contains("service=git-receive-pack"))
        XCTAssertEqual(requests[2].path, "/origin.git/git-receive-pack")
        XCTAssertTrue(sink.phases.contains("done"), "\(sink.phases)")

        // Invalid push credentials fail cleanly without a POST.
        try Data("third\n".utf8).write(
            to: URL(fileURLWithPath: fixture.localDir + "/c.txt"))
        try fixtureGitForTests(fixture.localDir, ["add", "-A"])
        try fixtureGitForTests(fixture.localDir, ["commit", "-m", "third"])
        let wrong = TestCredentialProvider(
            credential: Credential(username: "will", password: "wrong-push-secret"))
        let before = server.requests.count
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(fixture.httpURL(port: server.port)),
                refspecs: ["main:main"],
                options: RemoteOptions(credentials: wrong, cancel: CancelToken()))
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("401"), message)
            XCTAssertFalse(message.contains("wrong-push-secret"), message)
        }
        XCTAssertEqual(wrong.requests.count, 1)
        XCTAssertTrue(wrong.stored.isEmpty)
        let after = Array(server.requests.dropFirst(before))
        XCTAssertEqual(after.map(\.method), ["GET", "GET"])
        XCTAssertFalse(after.contains { $0.method == "POST" })

        // No provider / provider nil also fail cleanly before any POST.
        let beforeNoProvider = server.requests.count
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(fixture.httpURL(port: server.port)),
                refspecs: ["main:main"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            XCTAssertTrue(String(describing: error).contains("401"))
        }
        XCTAssertEqual(server.requests.count, beforeNoProvider + 1)
        XCTAssertEqual(server.requests.last?.method, "GET")
    }

    func testFetchPercentEncodedUserinfoDecodesExactlyOnce() throws {
        let fixture = try HTTPGitFixture(label: "auth-percent-userinfo")
        let username = "user%name"
        let password = "p%40ss"
        let expected = basicAuthorization(username, password)
        let server = try TestHTTPServer(
            handler: fixture.makeUploadPackHandler(
                authorization: "\(username):\(password)"))
        defer { server.stop() }
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let url =
            "http://user%25name:p%2540ss@127.0.0.1:\(server.port)/origin.git"
        let outcome = try repo.fetch(
            remote: .url(url), options: RemoteOptions(cancel: CancelToken()))
        XCTAssertEqual(
            outcome.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid,
            fixture.second)
        XCTAssertEqual(server.requests.first?.headers["authorization"], expected)
    }

    func testFetchDigestOrNTLMOnlyChallengeDoesNotCallProviderOrSendBasic() throws {
        let fixture = try HTTPGitFixture(label: "auth-nonbasic")
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        for (label, challenge) in [
            ("Digest", "Digest realm=\"test\", qop=\"auth\", nonce=\"abc\""),
            ("NTLM", "NTLM"),
        ] {
            let server = try TestHTTPServer { request in
                if request.method == "GET", request.path.hasPrefix("/origin.git/info/refs") {
                    return TestHTTPServer.Response(
                        status: 401,
                        headers: ["WWW-Authenticate": challenge])
                }
                return TestHTTPServer.Response(status: 404)
            }
            defer { server.stop() }
            let provider = TestCredentialProvider(
                credential: Credential(username: "will", password: "nonbasic-secret"))
            XCTAssertThrowsError(
                try repo.fetch(
                    remote: .url(fixture.httpURL(port: server.port)),
                    options: RemoteOptions(credentials: provider, cancel: CancelToken())),
                label
            ) { error in
                let message = String(describing: error)
                XCTAssertTrue(message.contains("401"), "\(label): \(message)")
                XCTAssertFalse(message.contains("nonbasic-secret"), "\(label): \(message)")
            }
            XCTAssertTrue(provider.requests.isEmpty, label)
            XCTAssertTrue(provider.stored.isEmpty, label)
            XCTAssertEqual(server.requests.map(\.method), ["GET"], label)
            XCTAssertNil(server.requests.first?.headers["authorization"], label)
        }
    }

    func testFetchPostAuthChallengeAndSameOriginPostRedirectPreserveAuth() throws {
        let fixture = try HTTPGitFixture(label: "auth-post-redirect")
        let expected = basicAuthorization("will", "post-secret")
        let portBox = TestPortBox()
        let server = try TestHTTPServer { request in
            let auth = request.headers["authorization"]
            if request.method == "GET",
               request.path.hasPrefix("/origin.git/info/refs"),
               request.path.contains("service=git-upload-pack")
            {
                guard let advertisement = try? uploadPackAdvertisement(
                    bareDir: fixture.bareDir)
                else { return TestHTTPServer.Response(status: 500) }
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: advertisement)
            }
            if request.method == "POST", request.path == "/origin.git/git-upload-pack" {
                guard auth == expected else {
                    return TestHTTPServer.Response(
                        status: 401,
                        headers: ["WWW-Authenticate": "Basic realm=\"test\""])
                }
                return TestHTTPServer.Response(
                    status: 307,
                    headers: [
                        "Location":
                            "http://127.0.0.1:\(portBox.get())/redirected/git-upload-pack"
                    ])
            }
            if request.method == "POST", request.path == "/redirected/git-upload-pack" {
                guard auth == expected else {
                    return TestHTTPServer.Response(
                        status: 401,
                        headers: ["WWW-Authenticate": "Basic realm=\"test\""])
                }
                guard let response = try? runUploadPack(
                    bareDir: fixture.bareDir, body: request.body)
                else { return TestHTTPServer.Response(status: 500) }
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-result"],
                    body: response)
            }
            return TestHTTPServer.Response(status: 404)
        }
        defer { server.stop() }
        portBox.set(server.port)
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let provider = TestCredentialProvider(
            credential: Credential(username: "will", password: "post-secret"))
        let outcome = try repo.fetch(
            remote: .url(fixture.httpURL(port: server.port)),
            options: RemoteOptions(credentials: provider, cancel: CancelToken()))
        XCTAssertEqual(
            outcome.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid,
            fixture.second)
        XCTAssertEqual(provider.requests.count, 1)
        XCTAssertEqual(provider.stored.count, 1)
        let requests = server.requests
        XCTAssertEqual(requests.map(\.method), ["GET", "POST", "POST", "POST"])
        XCTAssertNil(requests[0].headers["authorization"])
        XCTAssertNil(requests[1].headers["authorization"])
        XCTAssertEqual(requests[2].headers["authorization"], expected)
        XCTAssertEqual(requests[3].headers["authorization"], expected)
        XCTAssertEqual(requests[2].path, "/origin.git/git-upload-pack")
        XCTAssertEqual(requests[3].path, "/redirected/git-upload-pack")
        XCTAssertEqual(requests[2].body, requests[3].body)
    }

    func testFetchStaleCachedCredentialIsRechallengedAndRefreshed() throws {
        let fixture = try HTTPGitFixture(label: "auth-stale-cache")
        let stale = Credential(username: "will", password: "stale-secret")
        let fresh = Credential(username: "will", password: "fresh-secret")
        let expectedStale = basicAuthorization("will", "stale-secret")
        let expectedFresh = basicAuthorization("will", "fresh-secret")
        let server = try TestHTTPServer { request in
            let auth = request.headers["authorization"]
            if request.method == "GET",
               request.path.hasPrefix("/origin.git/info/refs"),
               request.path.contains("service=git-upload-pack")
            {
                guard auth == expectedStale else {
                    return TestHTTPServer.Response(
                        status: 401,
                        headers: ["WWW-Authenticate": "Basic realm=\"test\""])
                }
                guard let advertisement = try? uploadPackAdvertisement(
                    bareDir: fixture.bareDir)
                else { return TestHTTPServer.Response(status: 500) }
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: advertisement)
            }
            if request.method == "POST", request.path == "/origin.git/git-upload-pack" {
                guard auth == expectedFresh else {
                    return TestHTTPServer.Response(
                        status: 401,
                        headers: ["WWW-Authenticate": "Basic realm=\"test\""])
                }
                guard let response = try? runUploadPack(
                    bareDir: fixture.bareDir, body: request.body)
                else { return TestHTTPServer.Response(status: 500) }
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-result"],
                    body: response)
            }
            return TestHTTPServer.Response(status: 404)
        }
        defer { server.stop() }
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let provider = TestCredentialProvider(credentials: [stale, fresh])
        let outcome = try repo.fetch(
            remote: .url(fixture.httpURL(port: server.port)),
            options: RemoteOptions(credentials: provider, cancel: CancelToken()))
        XCTAssertEqual(
            outcome.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid,
            fixture.second)
        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertEqual(provider.stored.map(\.credential), [stale, fresh])
        let requests = server.requests
        XCTAssertEqual(requests.map(\.method), ["GET", "GET", "POST", "POST"])
        XCTAssertNil(requests[0].headers["authorization"])
        XCTAssertEqual(requests[1].headers["authorization"], expectedStale)
        XCTAssertEqual(requests[2].headers["authorization"], expectedStale)
        XCTAssertEqual(requests[3].headers["authorization"], expectedFresh)
    }

    func testFetchSupportsEmptyUsernameAndPasswordCredentials() throws {
        let cases: [(String, String, String)] = [
            ("both-empty", "", ""),
            ("empty-password", "user", ""),
            ("empty-username", "", "token"),
        ]
        for (label, username, password) in cases {
            let fixture = try HTTPGitFixture(label: "auth-empty-\(label)")
            let expected = basicAuthorization(username, password)
            let server = try TestHTTPServer(
                handler: fixture.makeUploadPackHandler(
                    authorization: "\(username):\(password)"))
            defer { server.stop() }
            let repo = try Repository.open(
                fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
            let provider = TestCredentialProvider(
                credential: Credential(username: username, password: password))
            let outcome = try repo.fetch(
                remote: .url(fixture.httpURL(port: server.port)),
                options: RemoteOptions(credentials: provider, cancel: CancelToken()))
            XCTAssertEqual(
                outcome.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid,
                fixture.second, label)
            XCTAssertEqual(
                provider.stored.first?.credential,
                Credential(username: username, password: password), label)
            XCTAssertEqual(server.requests.last?.headers["authorization"], expected, label)
        }

        // Empty URL userinfo credentials are honored without provider.
        let emptyFixture = try HTTPGitFixture(label: "auth-empty-url")
        let emptyExpected = basicAuthorization("", "")
        let emptyServer = try TestHTTPServer(
            handler: emptyFixture.makeUploadPackHandler(authorization: ":"))
        defer { emptyServer.stop() }
        let emptyRepo = try Repository.open(
            emptyFixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let emptyURL = "http://:@127.0.0.1:\(emptyServer.port)/origin.git"
        let emptyOutcome = try emptyRepo.fetch(
            remote: .url(emptyURL), options: RemoteOptions(cancel: CancelToken()))
        XCTAssertEqual(
            emptyOutcome.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid,
            emptyFixture.second)
        XCTAssertEqual(emptyServer.requests.first?.headers["authorization"], emptyExpected)
    }

    func testMalformedURLUserinfoRedactionFallbackStripsAllCredentials() throws {
        let fixture = try HTTPGitFixture(label: "auth-malformed-redaction")
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        for (url, secrets) in [
            (
                "http://user:malformedsecret@[bad/repo.git",
                ["malformedsecret", "user:"]
            ),
            (
                "http://user:p@ss@bad host/repo.git",
                ["p@ss", "user:"]
            ),
        ] {
            XCTAssertThrowsError(
                try repo.fetch(
                    remote: .url(url), options: RemoteOptions(cancel: CancelToken())),
                url
            ) { error in
                let message = String(describing: error)
                for secret in secrets {
                    XCTAssertFalse(message.contains(secret), "\(url): \(message)")
                }
            }
        }
    }
}

private func fixtureGitForTests(_ dir: String, _ args: [String]) throws {
    let result = try runGitBinary(dir: dir, args: args)
    guard result.status == 0 else {
        throw NSError(
            domain: "HTTPAuthTests", code: 1,
            userInfo: [NSLocalizedDescriptionKey:
                "git \(args.joined(separator: " ")) failed: \(String(decoding: result.stderr, as: UTF8.self))"])
    }
}

private func fixtureGitOutputForTests(_ dir: String, _ args: [String]) throws -> String {
    let result = try runGitBinary(dir: dir, args: args)
    guard result.status == 0 else {
        throw NSError(
            domain: "HTTPAuthTests", code: 2,
            userInfo: [NSLocalizedDescriptionKey:
                "git \(args.joined(separator: " ")) failed: \(String(decoding: result.stderr, as: UTF8.self))"])
    }
    return String(decoding: result.stdout, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}
