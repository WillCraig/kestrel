// Smart HTTP(S) transport for KestrelGit using Foundation's URLSession
// (no process spawning, no third-party git library, no new dependencies).
//
// Implements bounded smart-HTTP v0/v1 fetch, push and pull: discovery
// (info/refs), ref advertisement/capabilities, upload-pack want/have/done
// requests with sideband pack receipt, receive-pack push uploads with
// fail-closed report-status, delta-aware pack ingestion and transactional
// ref updates. Responses are streamed through URLSessionDataDelegate so the
// configured byte cap is enforced incrementally rather than after buffering
// the entire body; the default Repository transport is still
// UnavailableRemoteTransport unless a transport is opted in.
import Foundation

// MARK: - Fetch refspecs

struct FetchRefspec: Equatable, Sendable {
    var force: Bool
    var source: String
    var destination: String
}

func parseFetchRefspecs(_ refspecs: [String]) throws -> [FetchRefspec] {
    var out: [FetchRefspec] = []
    for raw in refspecs {
        let force = raw.hasPrefix("+")
        let spec = force ? String(raw.dropFirst()) : raw
        guard let colon = spec.firstIndex(of: ":") else {
            throw GitError.invalidRefName("invalid refspec \"\(raw)\"")
        }
        let source = String(spec[..<colon])
        let destination = String(spec[spec.index(after: colon)...])
        guard !source.isEmpty, !destination.isEmpty else {
            throw GitError.invalidRefName("invalid refspec \"\(raw)\"")
        }
        let sourceStars = source.filter { $0 == "*" }.count
        let destinationStars = destination.filter { $0 == "*" }.count
        guard sourceStars <= 1, destinationStars <= 1,
            (sourceStars == 1) == (destinationStars == 1)
        else {
            throw GitError.invalidRefName("invalid wildcard refspec \"\(raw)\"")
        }
        guard Repository.isValidRefspecPattern(source),
            Repository.isValidRefspecPattern(destination)
        else {
            throw GitError.invalidRefName("invalid refspec \"\(raw)\"")
        }
        out.append(FetchRefspec(force: force, source: source, destination: destination))
    }
    return out
}

func mapFetchRefspec(_ spec: FetchRefspec, remoteRef: String) -> String? {
    guard Repository.isValidRefFullName(remoteRef),
        Repository.isValidRefspecPattern(spec.source),
        Repository.isValidRefspecPattern(spec.destination)
    else {
        return nil
    }
    guard let star = spec.source.firstIndex(of: "*") else {
        return remoteRef == spec.source ? spec.destination : nil
    }
    let prefix = String(spec.source[..<star])
    let suffix = String(spec.source[spec.source.index(after: star)...])
    guard remoteRef.hasPrefix(prefix), remoteRef.hasSuffix(suffix),
        remoteRef.count >= prefix.count + suffix.count
    else {
        return nil
    }
    let start = remoteRef.index(remoteRef.startIndex, offsetBy: prefix.count)
    let end = remoteRef.index(remoteRef.endIndex, offsetBy: -suffix.count)
    let captured = String(remoteRef[start..<end])
    guard let destinationStar = spec.destination.firstIndex(of: "*") else { return nil }
    let mapped =
        String(spec.destination[..<destinationStar]) + captured
        + String(spec.destination[spec.destination.index(after: destinationStar)...])
    return Repository.isValidRefFullName(mapped) ? mapped : nil
}

// MARK: - Remote resolution

struct ResolvedFetchRemote {
    var url: String
    var refspecStrings: [String]
}

func resolveFetchRemote(repository: Repository, remote: RemoteRef) throws -> ResolvedFetchRemote {
    switch remote {
    case .url(let url):
        return ResolvedFetchRemote(url: url, refspecStrings: defaultFetchRefspecStrings)
    case .named(let name):
        let values = repository.configValues()
        guard let url = values["remote.\(name).url"], !url.isEmpty else {
            throw GitError.object("remote \"\(name)\" has no URL configured")
        }
        let refspecStrings: [String]
        if let configured = values["remote.\(name).fetch"], !configured.isEmpty {
            refspecStrings = [configured]
        } else {
            refspecStrings = [
                "+refs/heads/*:refs/remotes/\(name)/*",
                "+refs/tags/*:refs/tags/*",
            ]
        }
        // Validate remote-name-derived defaults (and configured fetch
        // refspecs) before any network request or pack operation.
        _ = try parseFetchRefspecs(refspecStrings)
        return ResolvedFetchRemote(url: url, refspecStrings: refspecStrings)
    }
}

private func validateSmartHTTPBaseURL(_ raw: String) throws -> String {
    let trimmed = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    guard let components = URLComponents(string: trimmed),
        let scheme = components.scheme?.lowercased(),
        scheme == "http" || scheme == "https",
        let host = components.host, !host.isEmpty
    else {
        throw GitError.object(
            "remote transport for \(redactedURLString(raw)) is not implemented in this fetch foundation (only smart HTTP(S) fetch is supported)"
        )
    }
    guard components.query == nil, components.fragment == nil else {
        throw GitError.object("invalid smart HTTP remote URL: \(redactedURLString(raw))")
    }
    return trimmed
}

private func redactedURLString(_ raw: String) -> String {
    if let url = URL(string: raw) {
        return redactedURLString(url)
    }
    // Best-effort fallback for malformed URLs containing userinfo: strip
    // everything between the scheme separator and the last `@` in the
    // authority component (stopping at the first path/query/fragment).
    if let schemeRange = raw.range(of: "://") {
        let afterScheme = raw[schemeRange.upperBound...]
        let authorityEnd =
            afterScheme.firstIndex(where: {
                $0 == "/" || $0 == "?" || $0 == "#"
            }) ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        if let at = authority.lastIndex(of: "@") {
            let rest = afterScheme[authority.index(after: at)...]
            return String(raw[..<schemeRange.upperBound]) + String(rest)
        }
    }
    return raw
}

private func redactedURLString(_ url: URL) -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
        return "<redacted-url>"
    }
    components.user = nil
    components.password = nil
    return components.string ?? "<redacted-url>"
}

private struct HTTPOrigin: Equatable, Hashable, Sendable {
    let scheme: String
    let host: String
    let port: Int?

    init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(),
            let host = url.host?.lowercased(), !host.isEmpty
        else {
            return nil
        }
        let defaultPort = scheme == "https" ? 443 : (scheme == "http" ? 80 : nil)
        self.scheme = scheme
        self.host = host
        self.port = url.port ?? defaultPort
    }
}

private final class HTTPAuthChallengeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var scheme: String?

    func markChallenged(scheme: String) {
        lock.lock()
        self.scheme = scheme
        lock.unlock()
    }

    var challengedScheme: String? {
        lock.lock()
        defer { lock.unlock() }
        return scheme
    }
}

/// Checks whether a WWW-Authenticate header offers the Basic scheme (the only
/// scheme this transport retries with, case-insensitive, quote-aware).
private func isBasicAuthChallenge(_ value: String?) -> Bool {
    guard let value, !value.isEmpty else { return false }
    let bytes = Array(value.lowercased().utf8)
    var index = 0
    var inQuotes = false
    var escaped = false
    var atSegmentStart = true
    while index < bytes.count {
        if atSegmentStart {
            while index < bytes.count, bytes[index] == 32 || bytes[index] == 9 {
                index += 1
            }
            if index >= bytes.count { break }
            let token = Array("basic".utf8)
            if index + token.count <= bytes.count,
                Array(bytes[index..<(index + token.count)]) == token
            {
                let next = index + token.count
                if next == bytes.count || bytes[next] == 32 || bytes[next] == 9
                    || bytes[next] == 44
                {
                    return true
                }
            }
            atSegmentStart = false
        }
        let byte = bytes[index]
        if escaped {
            escaped = false
            index += 1
            continue
        }
        if inQuotes, byte == 92 {
            escaped = true
            index += 1
            continue
        }
        if byte == 34 {
            inQuotes.toggle()
        } else if byte == 44, !inQuotes {
            atSegmentStart = true
        }
        index += 1
    }
    return false
}

private final class SmartHTTPSessionDelegate: NSObject, URLSessionDataDelegate,
    URLSessionTaskDelegate, @unchecked Sendable
{
    private let origin: HTTPOrigin?
    private let authorization: String?
    private let challengeBox: HTTPAuthChallengeBox
    private let maxResponseBytes: Int
    private let lock = NSLock()
    private let completionSemaphore = DispatchSemaphore(value: 0)
    private var response: HTTPURLResponse?
    private var data = Data()
    private var taskError: Error?
    private var limitError: GitError?

    init(
        originURL: URL,
        authorization: String? = nil,
        challengeBox: HTTPAuthChallengeBox,
        maxResponseBytes: Int
    ) {
        self.origin = HTTPOrigin(url: originURL)
        self.authorization = authorization
        self.challengeBox = challengeBox
        self.maxResponseBytes = maxResponseBytes
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod
        let scheme: String
        switch method {
        case NSURLAuthenticationMethodHTTPBasic:
            scheme = "Basic"
        case NSURLAuthenticationMethodHTTPDigest:
            scheme = "Digest"
        case NSURLAuthenticationMethodNTLM:
            scheme = "NTLM"
        case NSURLAuthenticationMethodNegotiate:
            scheme = "Negotiate"
        default:
            completionHandler(.performDefaultHandling, nil)
            return
        }
        // The client performs its own bounded Basic-auth retry loop so it can
        // control credential lookup, same-origin redirect protection and
        // error redaction. Cancelling URLSession's managed challenge avoids a
        // duplicate unauthenticated retry request and preserves the scheme so
        // non-Basic servers are never sent Basic credentials.
        challengeBox.markChallenged(scheme: scheme)
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let origin, let target = request.url, HTTPOrigin(url: target) == origin else {
            // Never follow a cross-origin redirect (and therefore never leak
            // an Authorization header or credentials to another origin).
            completionHandler(nil)
            return
        }
        var safeRequest = request
        if var components = URLComponents(url: target, resolvingAgainstBaseURL: false),
            components.user != nil || components.password != nil
        {
            components.user = nil
            components.password = nil
            guard let sanitized = components.url else {
                completionHandler(nil)
                return
            }
            safeRequest.url = sanitized
        }
        safeRequest.setValue(authorization, forHTTPHeaderField: "Authorization")
        completionHandler(safeRequest)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let http = response as? HTTPURLResponse
        var overflow = false
        lock.lock()
        self.response = http
        let expected = response.expectedContentLength
        if let http, !(300..<400).contains(http.statusCode),
            expected >= 0, expected > Int64(maxResponseBytes)
        {
            if limitError == nil {
                limitError = GitError.object(
                    "HTTP response size \(expected) exceeds the supported limit of \(maxResponseBytes) bytes"
                )
            }
            overflow = true
        }
        lock.unlock()
        completionHandler(overflow ? .cancel : .allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        var overflow = false
        lock.lock()
        if limitError == nil {
            if data.count > maxResponseBytes - self.data.count {
                let total = Int64(self.data.count) + Int64(data.count)
                limitError = GitError.object(
                    "HTTP response size \(total) exceeds the supported limit of \(maxResponseBytes) bytes"
                )
                overflow = true
            } else {
                self.data.append(data)
            }
        } else {
            overflow = true
        }
        lock.unlock()
        if overflow {
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        taskError = error
        lock.unlock()
        completionSemaphore.signal()
    }

    func waitForCompletion(timeout: DispatchTime) -> Bool {
        completionSemaphore.wait(timeout: timeout) == .success
    }

    func snapshot() -> (
        data: Data, response: HTTPURLResponse?, error: Error?, limitError: GitError?
    ) {
        lock.lock()
        defer { lock.unlock() }
        return (data, response, taskError, limitError)
    }
}

// MARK: - HTTP request helper

private struct SmartHTTPEndpoint {
    let url: URL
    let origin: HTTPOrigin
    let usernameHint: String?
    let urlCredential: Credential?
    let redactedBase: String
}

// The URLSession data delegate streams each response chunk into a bounded
// buffer. Declared Content-Length and delivered chunks are both checked
// against `maxResponseBytes`; an overflowing response is cancelled before it
// can be fully buffered, while request cancellation polls the shared token
// and aborts in-flight uploads/downloads promptly.
private final class SmartHTTPClient {
    let timeout: TimeInterval
    let maxResponseBytes: Int
    private let credentials: CredentialProvider?
    private let protocolClasses: [AnyClass]?
    private let authLock = NSLock()
    private var cachedCredentials: [HTTPOrigin: Credential] = [:]

    init(
        timeout: TimeInterval,
        credentials: CredentialProvider? = nil,
        maxResponseBytes: Int = packMaxResponseBytes,
        protocolClasses: [AnyClass]? = nil
    ) {
        self.timeout = timeout
        self.credentials = credentials
        self.maxResponseBytes = max(1, maxResponseBytes)
        self.protocolClasses = protocolClasses
    }

    private func cachedCredential(for origin: HTTPOrigin) -> Credential? {
        authLock.lock()
        defer { authLock.unlock() }
        return cachedCredentials[origin]
    }

    private func cacheCredential(_ credential: Credential, for origin: HTTPOrigin) {
        authLock.lock()
        cachedCredentials[origin] = credential
        authLock.unlock()
    }

    private func removeCachedCredential(for origin: HTTPOrigin) {
        authLock.lock()
        cachedCredentials.removeValue(forKey: origin)
        authLock.unlock()
    }

    private func authorizationValue(for credential: Credential) -> String {
        let raw = "\(credential.username):\(credential.password)"
        let token = Data(raw.utf8).base64EncodedString()
        return "Basic \(token)"
    }

    private func applyAuthorization(_ credential: Credential?, to request: inout URLRequest) {
        if let credential {
            request.setValue(
                authorizationValue(for: credential), forHTTPHeaderField: "Authorization")
        } else {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        }
    }

    private func redactionSecrets(for credential: Credential?) -> [String] {
        guard let credential else { return [] }
        let raw = "\(credential.username):\(credential.password)"
        let token = Data(raw.utf8).base64EncodedString()
        var secrets = [credential.password, raw, token, "Basic \(token)"]
        if let user = credential.username.isEmpty ? nil : credential.username {
            secrets.append(user)
        }
        return secrets.filter { !$0.isEmpty }
    }

    private func makeEndpoint(
        baseURL: String,
        suffix: String,
        query: String? = nil
    ) throws -> SmartHTTPEndpoint {
        let safeBase = redactedURLString(baseURL)
        guard var components = URLComponents(string: baseURL) else {
            throw GitError.object("invalid smart HTTP URL for \(safeBase)")
        }
        let rawUser = components.user
        let rawPassword = components.password
        // URLComponents.user/password are already percent-decoded once; do
        // not decode again (that would corrupt literal %HH sequences).
        let user = rawUser
        let password = rawPassword
        let urlCredential: Credential?
        if let user, let password {
            urlCredential = Credential(username: user, password: password)
        } else {
            urlCredential = nil
        }
        components.user = nil
        components.password = nil
        components.path = components.path + suffix
        components.query = query
        components.fragment = nil
        guard let url = components.url, let origin = HTTPOrigin(url: url) else {
            throw GitError.object("invalid smart HTTP URL for \(safeBase)")
        }
        return SmartHTTPEndpoint(
            url: url,
            origin: origin,
            usernameHint: user,
            urlCredential: urlCredential,
            redactedBase: safeBase)
    }

    private func sendOnce(
        _ request: URLRequest,
        cancel: CancelToken,
        redactionSecrets: [String]
    ) throws -> (Data, HTTPURLResponse) {
        try cancel.check()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        if let protocolClasses {
            configuration.protocolClasses = protocolClasses
        }
        let challengeBox = HTTPAuthChallengeBox()
        let delegate = SmartHTTPSessionDelegate(
            originURL: request.url ?? URL(string: "http://invalid")!,
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            challengeBox: challengeBox,
            maxResponseBytes: maxResponseBytes)
        let session = URLSession(
            configuration: configuration,
            delegate: delegate,
            delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let task = session.dataTask(with: request)
        task.resume()
        while true {
            if cancel.isCancelled {
                task.cancel()
                throw GitError.cancelled
            }
            if delegate.waitForCompletion(timeout: .now() + 0.05) { break }
        }
        try cancel.check()
        let result = delegate.snapshot()
        if let limitError = result.limitError, challengeBox.challengedScheme == nil {
            throw limitError
        }
        if let error = result.error {
            if let challengedScheme = challengeBox.challengedScheme,
                let url = request.url
            {
                // URLSession cancelled the native auth challenge while
                // completing a single 401 exchange. Surface a synthetic 401
                // preserving the advertised scheme so only Basic challenges
                // enter the bounded credential retry path.
                let synthetic = HTTPURLResponse(
                    url: url,
                    statusCode: 401,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "WWW-Authenticate":
                            "\(challengedScheme) realm=\"kestrel\""
                    ])!
                return (Data(), synthetic)
            }
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled,
                cancel.isCancelled
            {
                throw GitError.cancelled
            }
            let safeURL = request.url.map(redactedURLString) ?? "<url>"
            var detail = error.localizedDescription
            if let rawURL = request.url {
                detail = detail.replacingOccurrences(of: rawURL.absoluteString, with: safeURL)
                if let components = URLComponents(url: rawURL, resolvingAgainstBaseURL: false) {
                    if let user = components.user, !user.isEmpty {
                        detail = detail.replacingOccurrences(of: user, with: "***")
                    }
                    if let password = components.password, !password.isEmpty {
                        detail = detail.replacingOccurrences(of: password, with: "***")
                    }
                }
            }
            for secret in redactionSecrets where !secret.isEmpty {
                detail = detail.replacingOccurrences(of: secret, with: "***")
            }
            throw GitError.object(
                "HTTP request to \(safeURL) failed: \(detail)")
        }
        if let limitError = result.limitError {
            throw limitError
        }
        guard let response = result.response else {
            throw GitError.object("HTTP request returned no response")
        }
        return (result.data, response)
    }

    private func performHTTP(
        _ request: URLRequest,
        endpoint: SmartHTTPEndpoint,
        cancel: CancelToken
    ) throws -> (Data, HTTPURLResponse) {
        try cancel.check()
        let cached = cachedCredential(for: endpoint.origin)
        let activeCredential: Credential? = cached ?? endpoint.urlCredential
        var outgoing = request
        applyAuthorization(activeCredential, to: &outgoing)
        var (data, response) = try sendOnce(
            outgoing,
            cancel: cancel,
            redactionSecrets: redactionSecrets(for: activeCredential))
        guard response.statusCode == 401,
            isBasicAuthChallenge(response.value(forHTTPHeaderField: "WWW-Authenticate"))
        else {
            try cancel.check()
            return (data, response)
        }

        // A 401 Basic challenge: drop any stale cached credential and retry at
        // most once using the credential provider. Never log credentials or
        // response bodies, and never send Basic to non-Basic-only servers.
        removeCachedCredential(for: endpoint.origin)
        guard let credentials else {
            let reason =
                activeCredential == nil
                ? "authentication required"
                : "authentication failed"
            throw GitError.object(
                "remote returned HTTP 401 for \(endpoint.redactedBase) (\(reason))")
        }
        try cancel.check()
        let credentialRequest = CredentialRequest(
            url: endpoint.redactedBase,
            username: endpoint.usernameHint ?? activeCredential?.username)
        guard let provided = credentials.getCredentials(credentialRequest) else {
            let reason =
                activeCredential == nil
                ? "authentication required (no credentials returned)"
                : "authentication failed (no credentials returned)"
            throw GitError.object(
                "remote returned HTTP 401 for \(endpoint.redactedBase) (\(reason))")
        }
        try cancel.check()
        var retryRequest = request
        applyAuthorization(provided, to: &retryRequest)
        let (retryData, retryResponse) = try sendOnce(
            retryRequest,
            cancel: cancel,
            redactionSecrets: redactionSecrets(for: provided))
        if retryResponse.statusCode == 401 {
            throw GitError.object(
                "remote returned HTTP 401 for \(endpoint.redactedBase) (authentication failed)")
        }
        if (200..<300).contains(retryResponse.statusCode) {
            cacheCredential(provided, for: endpoint.origin)
            credentials.storeCredentials(endpoint.redactedBase, provided)
        }
        data = retryData
        response = retryResponse
        try cancel.check()
        return (data, response)
    }

    private func validateResponse(
        _ response: HTTPURLResponse,
        data: Data,
        url: URL,
        expectedContentType: String,
        cancel: CancelToken
    ) throws -> [UInt8] {
        let safeURL = redactedURLString(url)
        guard response.statusCode == 200 else {
            if response.statusCode == 401 {
                throw GitError.object(
                    "remote returned HTTP 401 for \(safeURL) (authentication required)")
            }
            if response.statusCode == 403 {
                throw GitError.object(
                    "remote returned HTTP 403 for \(safeURL) (authentication failed or forbidden)")
            }
            throw GitError.object(
                "remote returned HTTP \(response.statusCode) for \(safeURL)")
        }
        guard let contentType = response.value(forHTTPHeaderField: "Content-Type") else {
            throw GitError.object(
                "missing content type for \(safeURL) (expected \(expectedContentType))")
        }
        let mediaType =
            contentType
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces)
            .lowercased() ?? ""
        guard mediaType == expectedContentType.lowercased() else {
            throw GitError.object(
                "unexpected content type \"\(contentType)\" for \(safeURL) (expected \(expectedContentType))"
            )
        }
        try cancel.check()
        guard data.count <= maxResponseBytes else {
            throw GitError.object(
                "HTTP response size \(data.count) exceeds the supported limit of \(maxResponseBytes) bytes"
            )
        }
        return [UInt8](data)
    }

    func fetchAdvertisement(baseURL: String, cancel: CancelToken) throws -> RefAdvertisement {
        let endpoint = try makeEndpoint(
            baseURL: baseURL,
            suffix: "/info/refs",
            query: "service=git-upload-pack")
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "GET"
        request.setValue(
            "application/x-git-upload-pack-advertisement", forHTTPHeaderField: "Accept")
        request.setValue("kestrel-git/0.1", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = timeout
        let (data, response) = try performHTTP(request, endpoint: endpoint, cancel: cancel)
        let bytes = try validateResponse(
            response,
            data: data,
            url: endpoint.url,
            expectedContentType: "application/x-git-upload-pack-advertisement",
            cancel: cancel)
        return try parseSmartHTTPAdvertisement(bytes, expectedService: "git-upload-pack")
    }

    func postUploadPack(baseURL: String, body: [UInt8], cancel: CancelToken) throws -> [UInt8] {
        let endpoint = try makeEndpoint(baseURL: baseURL, suffix: "/git-upload-pack")
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.httpBody = Data(body)
        request.setValue(
            "application/x-git-upload-pack-request", forHTTPHeaderField: "Content-Type")
        request.setValue("application/x-git-upload-pack-result", forHTTPHeaderField: "Accept")
        request.setValue("kestrel-git/0.1", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = timeout
        let (data, response) = try performHTTP(request, endpoint: endpoint, cancel: cancel)
        return try validateResponse(
            response,
            data: data,
            url: endpoint.url,
            expectedContentType: "application/x-git-upload-pack-result",
            cancel: cancel)
    }

    func fetchReceiveAdvertisement(
        baseURL: String,
        cancel: CancelToken
    ) throws -> RefAdvertisement {
        let endpoint = try makeEndpoint(
            baseURL: baseURL,
            suffix: "/info/refs",
            query: "service=git-receive-pack")
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "GET"
        request.setValue(
            "application/x-git-receive-pack-advertisement", forHTTPHeaderField: "Accept")
        request.setValue("kestrel-git/0.1", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = timeout
        let (data, response) = try performHTTP(request, endpoint: endpoint, cancel: cancel)
        let bytes = try validateResponse(
            response,
            data: data,
            url: endpoint.url,
            expectedContentType: "application/x-git-receive-pack-advertisement",
            cancel: cancel)
        return try parseSmartHTTPAdvertisement(bytes, expectedService: "git-receive-pack")
    }

    func postReceivePack(
        baseURL: String,
        body: [UInt8],
        cancel: CancelToken
    ) throws -> [UInt8] {
        let endpoint = try makeEndpoint(baseURL: baseURL, suffix: "/git-receive-pack")
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.httpBody = Data(body)
        request.setValue(
            "application/x-git-receive-pack-request", forHTTPHeaderField: "Content-Type")
        request.setValue(
            "application/x-git-receive-pack-result", forHTTPHeaderField: "Accept")
        request.setValue("kestrel-git/0.1", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = timeout
        let (data, response) = try performHTTP(request, endpoint: endpoint, cancel: cancel)
        return try validateResponse(
            response,
            data: data,
            url: endpoint.url,
            expectedContentType: "application/x-git-receive-pack-result",
            cancel: cancel)
    }
}

// MARK: - Fetch planning and ref updates

struct PlannedFetchUpdate {
    var remoteRef: String
    var localRef: String
    var oldOid: String?
    var newOid: String
    var force: Bool
}

struct FetchPlan {
    var updates: [PlannedFetchUpdate]
    var wants: [String]
}

func planFetchUpdates(
    repository: Repository,
    advertisement: RefAdvertisement,
    refspecs: [FetchRefspec]
) throws -> FetchPlan {
    var byLocalRef: [String: PlannedFetchUpdate] = [:]
    for remoteRef in advertisement.refs.keys.sorted() {
        guard Repository.isValidRefFullName(remoteRef) else {
            throw GitError.invalidRefName(
                "refusing to use invalid advertised ref name \"\(remoteRef)\"")
        }
        guard let newOid = advertisement.refs[remoteRef] else { continue }
        for spec in refspecs {
            guard let localRef = mapFetchRefspec(spec, remoteRef: remoteRef) else { continue }
            guard Repository.isValidRefFullName(localRef) else {
                throw GitError.invalidRefName(
                    "refspec mapping for \"\(remoteRef)\" produced invalid local ref \"\(localRef)\""
                )
            }
            let oldOid = repository.resolveRef(localRef)
            if oldOid == newOid { continue }
            byLocalRef[localRef] = PlannedFetchUpdate(
                remoteRef: remoteRef,
                localRef: localRef, oldOid: oldOid, newOid: newOid, force: spec.force)
        }
    }
    let updates = byLocalRef.values.sorted { $0.localRef < $1.localRef }
    var wants: [String] = []
    var seenWants = Set<String>()
    for update in updates {
        if !repository.objectStore.hasObject(update.newOid),
            seenWants.insert(update.newOid).inserted
        {
            wants.append(update.newOid)
        }
    }
    return FetchPlan(updates: updates, wants: wants)
}

func collectFetchHaves(repository: Repository) -> [String] {
    var oids = Set<String>()
    if let head = repository.resolveRef("HEAD"), !GitHash.isZeroId(head) {
        oids.insert(head)
    }
    for ref in repository.allRefNames(prefix: "refs") {
        if let oid = repository.resolveRef(ref), !GitHash.isZeroId(oid) {
            oids.insert(oid)
        }
    }
    return Array(oids.sorted().prefix(1024))
}

func fetchCommitOid(
    repository: Repository,
    oid: String,
    for localRef: String
) throws -> String {
    let commitOid: String
    do {
        commitOid = try repository.peelToCommit(oid)
    } catch {
        throw GitError.object(
            "fetch refused non-force update to \(localRef): \(oid) is not a commit (\(error))")
    }
    do {
        _ = try repository.commitInfo(commitOid)
    } catch {
        throw GitError.object(
            "fetch refused non-force update to \(localRef): \(oid) is malformed (\(error))")
    }
    return commitOid
}

/// Strict fetch-only ancestry check: both endpoints must peel to valid
/// commits and the full ancestor walk fails closed on missing/malformed
/// commit objects (unlike push arbitration's fail-open helper).
func fetchCommitIsAncestor(
    repository: Repository,
    ancestorOid: String,
    descendantOid: String,
    localRef: String,
    cancel: CancelToken? = nil,
    maxVisited: Int? = nil
) throws -> Bool {
    try cancel?.check()
    let ancestor = try fetchCommitOid(repository: repository, oid: ancestorOid, for: localRef)
    let descendant = try fetchCommitOid(repository: repository, oid: descendantOid, for: localRef)
    if ancestor == descendant { return true }
    var visited = Set<String>()
    var stack = [descendant]
    while let current = stack.popLast() {
        try cancel?.check()
        if !visited.insert(current).inserted { continue }
        if current == ancestor { return true }
        if let maxVisited, visited.count >= maxVisited { return false }
        let details: CommitDetails
        do {
            details = try repository.commitInfo(current)
        } catch {
            throw GitError.object(
                "fetch fast-forward check for \(localRef) failed on missing/malformed commit \(current): \(error)"
            )
        }
        for parent in details.parents where !visited.contains(parent) {
            stack.append(parent)
        }
    }
    return false
}

func fetchUpdateReflogMessage(
    repository: Repository,
    update: PlannedFetchUpdate,
    label: String,
    cancel: CancelToken? = nil
) throws -> String {
    let action: String
    if update.oldOid == nil {
        action = "storing head"
    } else if update.force, let oldOid = update.oldOid {
        try cancel?.check()
        let isAncestor: Bool
        do {
            isAncestor = try fetchCommitIsAncestor(
                repository: repository,
                ancestorOid: oldOid,
                descendantOid: update.newOid,
                localRef: update.localRef,
                cancel: cancel,
                maxVisited: 1024)
        } catch let error as GitError where error == .cancelled {
            throw error
        } catch {
            isAncestor = false
        }
        action = isAncestor ? "fast-forward" : "forced-update"
    } else {
        action = "fast-forward"
    }
    return "fetch \(label): \(action)"
}

func applyFetchUpdates(
    repository: Repository,
    planned: [PlannedFetchUpdate],
    cancel: CancelToken,
    finalization: FetchFinalizationContext? = nil
) throws -> [FetchedRefUpdate] {
    for update in planned {
        try cancel.check()
        guard Repository.isValidRefFullName(update.remoteRef) else {
            throw GitError.invalidRefName(
                "refusing to use invalid advertised ref name \"\(update.remoteRef)\"")
        }
        guard Repository.isValidRefFullName(update.localRef) else {
            throw GitError.invalidRefName(
                "refusing to update invalid local ref \"\(update.localRef)\"")
        }
        guard repository.objectStore.hasObject(update.newOid) else {
            throw GitError.object(
                "fetch did not receive object \(update.newOid) for \(update.localRef)")
        }
        if !update.force {
            // Non-force fetch updates must land on a valid commit and be a
            // fast-forward of a valid commit old tip.
            _ = try fetchCommitOid(
                repository: repository, oid: update.newOid, for: update.localRef)
            if let oldOid = update.oldOid, oldOid != update.newOid {
                let isAncestor = try fetchCommitIsAncestor(
                    repository: repository,
                    ancestorOid: oldOid,
                    descendantOid: update.newOid,
                    localRef: update.localRef,
                    cancel: cancel)
                guard isAncestor else {
                    throw GitError.object(
                        "fetch would require a non-fast-forward update to \(update.localRef)")
                }
            }
        }
        // Forced refspec updates intentionally skip the commit/fast-forward
        // check (matching Git `+` refspecs and the forced default fetch
        // refspecs), so non-commit and malformed objects may be written
        // deliberately; the target object and transactional CAS update are
        // still required. Non-force updates remain strictly validated above.
    }
    try cancel.check()
    let label = finalization?.reflogLabel ?? "fetch"
    let requests = try planned.map {
        RefUpdateRequest(
            localRef: $0.localRef,
            oldOid: $0.oldOid,
            newOid: $0.newOid,
            reflogMessage: try fetchUpdateReflogMessage(
                repository: repository, update: $0, label: label, cancel: cancel))
    }
    try cancel.check()
    // Stage FETCH_HEAD and remote-HEAD before touching refs so symlink or
    // staging failures leave the repository untouched. Ref updates (and
    // their reflogs) commit atomically first; side files commit after.
    var sideEffects: PreparedFetchSideEffects?
    if let finalization {
        sideEffects = try prepareFetchSideEffects(
            repository: repository, context: finalization, cancel: cancel)
    }
    try cancel.check()
    do {
        try repository.applyRefUpdatesTransactionally(requests, reflogMessage: nil)
    } catch {
        sideEffects?.abort()
        throw error
    }
    if let sideEffects {
        try sideEffects.commit()
    }
    return planned.map {
        FetchedRefUpdate(
            localRef: $0.localRef, oldOid: $0.oldOid, newOid: $0.newOid)
    }
}

// MARK: - Smart HTTP transport

public final class SmartHTTPRemoteTransport: GitRemoteTransport, @unchecked Sendable {
    public static let defaultMaxResponseBytes: Int = packMaxResponseBytes
    public let timeout: TimeInterval
    public let maxResponseBytes: Int
    /// Optional URLProtocol classes installed on the ephemeral
    /// URLSession configuration (tests use this to stub HTTP).
    public let urlProtocolClasses: [AnyClass]?

    public init(
        timeout: TimeInterval = 60,
        maxResponseBytes: Int = SmartHTTPRemoteTransport.defaultMaxResponseBytes,
        urlProtocolClasses: [AnyClass]? = nil
    ) {
        self.timeout = timeout
        self.maxResponseBytes = max(1, maxResponseBytes)
        self.urlProtocolClasses = urlProtocolClasses
    }

    public var isAvailable: Bool { true }

    public func fetch(
        repository: Repository,
        remote: RemoteRef,
        options: RemoteOptions
    ) throws -> FetchOutcome {
        try options.cancel.check()
        let resolved = try resolveFetchRemote(repository: repository, remote: remote)
        switch transportForUrl(resolved.url) {
        case .ssh:
            throw GitError.object(
                "SSH remote transport is not implemented in this fetch foundation (only smart HTTP(S) fetch is supported)"
            )
        case .local:
            throw GitError.object(
                "local path remote transport is not implemented in this fetch foundation (only smart HTTP(S) fetch is supported; no process spawning on iOS)"
            )
        case .https:
            break
        }
        let baseURL = try validateSmartHTTPBaseURL(resolved.url)
        let refspecs = try parseFetchRefspecs(resolved.refspecStrings)
        let client = SmartHTTPClient(
            timeout: timeout,
            credentials: options.credentials,
            maxResponseBytes: maxResponseBytes,
            protocolClasses: urlProtocolClasses)

        options.emit("handshake")
        try options.cancel.check()
        let advertisement = try client.fetchAdvertisement(baseURL: baseURL, cancel: options.cancel)
        try options.cancel.check()
        let plan = try planFetchUpdates(
            repository: repository, advertisement: advertisement, refspecs: refspecs)

        var receivedPack = false
        if !plan.wants.isEmpty {
            options.emit("receiving pack")
            try options.cancel.check()
            let haves = collectFetchHaves(repository: repository)
            let requestBody = try buildUploadPackRequest(
                wants: plan.wants,
                haves: haves,
                advertisedCapabilities: advertisement.capabilities)
            let responseBytes = try client.postUploadPack(
                baseURL: baseURL, body: requestBody, cancel: options.cancel)
            try options.cancel.check()
            let response = try parseUploadPackResponse(responseBytes, cancel: options.cancel) {
                message in
                options.progress?.progress(ProgressEvent(phase: message))
            }
            let summary = try ingestPack(
                response.pack,
                into: repository.objectStore,
                cancel: options.cancel
            ) { event in
                options.progress?.progress(event)
            }
            _ = summary
            receivedPack = true
        }

        try options.cancel.check()
        let updates = try applyFetchUpdates(
            repository: repository,
            planned: plan.updates,
            cancel: options.cancel,
            finalization: FetchFinalizationContext(
                remote: remote,
                resolvedURL: resolved.url,
                advertisement: advertisement,
                refspecs: refspecs))
        options.emit("done")
        return FetchOutcome(refs: updates, receivedPack: receivedPack)
    }

    public func pull(
        repository: Repository,
        remote: RemoteRef,
        options: RemoteOptions
    ) throws -> PullOutcome {
        try options.cancel.check()
        if repository.isBare {
            throw GitError.object("cannot pull into a bare repository")
        }
        _ = try fetch(repository: repository, remote: remote, options: options)
        try options.cancel.check()
        return try finishLocalPull(repository: repository, options: options)
    }

    public func push(
        repository: Repository,
        remote: RemoteRef,
        refspecs: [String],
        options: RemoteOptions
    ) throws -> PushOutcome {
        try options.cancel.check()
        let url = try resolveRemoteURL(repository: repository, remote: remote, forPush: true)
        switch transportForUrl(url) {
        case .ssh:
            throw GitError.object(
                "SSH remote transport is not implemented for smart HTTP push (only smart HTTP(S) push is supported)"
            )
        case .local:
            throw GitError.object(
                "local path remote transport is not implemented for smart HTTP push (only smart HTTP(S) push is supported; no process spawning on iOS)"
            )
        case .https:
            break
        }
        let baseURL = try validateSmartHTTPBaseURL(url)
        let specs: [PushSpec]
        if refspecs.isEmpty {
            specs = [try defaultPushSpec(repo: repository)]
        } else {
            specs = try parsePushRefspecs(repo: repository, refspecs: refspecs)
        }
        for spec in specs {
            guard Repository.isValidRefFullName(spec.dst) else {
                throw GitError.invalidRefName(
                    "push destination \"\(spec.dst)\" is not a valid ref name")
            }
        }
        let client = SmartHTTPClient(
            timeout: timeout,
            credentials: options.credentials,
            maxResponseBytes: maxResponseBytes,
            protocolClasses: urlProtocolClasses)
        let zero = GitHash.zeroOid()

        options.emit("handshake")
        try options.cancel.check()
        let advertisement = try client.fetchReceiveAdvertisement(
            baseURL: baseURL, cancel: options.cancel)
        try options.cancel.check()
        guard advertisement.capabilities.contains("report-status") else {
            throw GitError.object(
                "remote receive-pack does not advertise report-status capability")
        }
        let plan = try planSmartHTTPPush(
            repository: repository, specs: specs, advertisement: advertisement)
        let upToDateOutcomes = plan.upToDateUpdates.map {
            PushRefOutcome(refName: $0.dst, accepted: true, message: nil)
        }
        if plan.commandUpdates.isEmpty {
            if !plan.upToDateUpdates.isEmpty {
                options.emit("done")
            }
            return PushOutcome(
                unpackOk: true,
                refs: plan.localRejects + upToDateOutcomes,
                packBytes: 0)
        }

        let pack: [UInt8]
        if plan.commandUpdates.contains(where: { $0.new != nil }) {
            var prepared = try preparePushPack(
                repository: repository,
                updates: plan.commandUpdates,
                advertisedValues: Array(advertisement.refs.values),
                zero: zero,
                options: options)
            if prepared.isEmpty {
                // Any non-deletion receive-pack command requires a pack
                // stream; when every needed object is already present on the
                // remote, send a valid empty pack rather than EOF.
                options.emit("building pack")
                try options.cancel.check()
                prepared = try buildPack(
                    repo: repository, objects: [], cancel: options.cancel)
            }
            pack = prepared
        } else {
            // Deletion-only commands carry no pack bytes.
            try options.cancel.check()
            options.emit("counting objects")
            try options.cancel.check()
            pack = []
        }
        try options.cancel.check()
        options.emit("sending pack")
        try options.cancel.check()
        let frame = try buildReceivePackRequest(
            updates: plan.commandUpdates,
            capabilities: advertisement.capabilities)
        var requestBody = frame.body
        requestBody.append(contentsOf: pack)
        let responseBytes = try client.postReceivePack(
            baseURL: baseURL, body: requestBody, cancel: options.cancel)
        try options.cancel.check()
        if responseBytes.isEmpty {
            throw GitError.object(
                "push failed: server returned no report-status (empty response)")
        }
        let report = try parseReceivePackReport(
            responseBytes,
            sideband: frame.sideband,
            cancel: options.cancel
        ) { message in
            options.progress?.progress(ProgressEvent(phase: message))
        }
        try options.cancel.check()
        let serverRefs = try pushReportOutcomes(
            updates: plan.commandUpdates,
            report: report)
        options.emit("done")
        return PushOutcome(
            unpackOk: report.unpackOk,
            refs: plan.localRejects + serverRefs + upToDateOutcomes,
            packBytes: UInt64(pack.count))
    }
}
