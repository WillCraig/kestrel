// Smart HTTP(S) fetch transport for KestrelGit using Foundation's
// URLSession (no processes, no libgit2, no new dependencies).
//
// This slice implements the real smart-HTTP v0/v1 fetch path: discovery
// (info/refs?service=git-upload-pack), ref advertisement/capabilities,
// upload-pack want/have/done request, sideband pack receipt, delta-aware
// pack ingestion and remote-tracking ref updates. Pull and push remain
// explicitly unavailable here; the default Repository transport is still
// UnavailableRemoteTransport until the full S9 transport lands.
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
    let mapped = String(spec.destination[..<destinationStar]) + captured
        + String(spec.destination[spec.destination.index(after: destinationStar)...])
    return Repository.isValidRefFullName(mapped) ? mapped : nil
}

// MARK: - Remote resolution

private struct ResolvedFetchRemote {
    var url: String
    var refspecStrings: [String]
}

private func resolveFetchRemote(repository: Repository, remote: RemoteRef) throws -> ResolvedFetchRemote {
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
            "remote transport for \(redactedURLString(raw)) is not implemented in this fetch foundation (only smart HTTP(S) fetch is supported)")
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
    // Best-effort fallback for malformed URLs containing userinfo.
    if let schemeRange = raw.range(of: "://") {
        let afterScheme = raw[schemeRange.upperBound...]
        if let at = afterScheme.firstIndex(of: "@") {
            return String(raw[..<schemeRange.upperBound])
                + String(afterScheme[afterScheme.index(after: at)...])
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

private struct HTTPOrigin: Equatable {
    let scheme: String
    let host: String
    let port: Int?

    init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        let defaultPort = scheme == "https" ? 443 : (scheme == "http" ? 80 : nil)
        self.scheme = scheme
        self.host = host
        self.port = url.port ?? defaultPort
    }
}

private final class SameOriginRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let origin: HTTPOrigin?

    init(originURL: URL) {
        self.origin = HTTPOrigin(url: originURL)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let origin, let target = request.url, HTTPOrigin(url: target) == origin else {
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
        completionHandler(safeRequest)
    }
}

// MARK: - HTTP request helper

private final class HTTPResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var response: HTTPURLResponse?
    private var error: Error?

    func set(data: Data?, response: HTTPURLResponse?, error: Error?) {
        lock.lock()
        self.data = data
        self.response = response
        self.error = error
        lock.unlock()
    }

    func get() -> (Data?, HTTPURLResponse?, Error?) {
        lock.lock()
        defer { lock.unlock() }
        return (data, response, error)
    }
}

// NOTE: Foundation's `URLSession.dataTask` completion API buffers the entire
// HTTP response body before the advertisement/pack parsers and object-size
// caps run. Response limits are enforced after receipt, not as streaming
// backpressure; incremental size-limited streaming remains a follow-up.
private final class SmartHTTPClient {
    let timeout: TimeInterval

    init(timeout: TimeInterval) {
        self.timeout = timeout
    }

    private func performHTTP(
        _ request: URLRequest,
        cancel: CancelToken
    ) throws -> (Data, HTTPURLResponse) {
        try cancel.check()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        let redirectPolicy = SameOriginRedirectPolicy(originURL: request.url ?? URL(string: "http://invalid")!)
        let session = URLSession(
            configuration: configuration,
            delegate: redirectPolicy,
            delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let box = HTTPResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, error in
            box.set(data: data, response: response as? HTTPURLResponse, error: error)
            semaphore.signal()
        }
        task.resume()
        while true {
            if cancel.isCancelled {
                task.cancel()
                throw GitError.cancelled
            }
            if semaphore.wait(timeout: .now() + 0.05) == .success { break }
        }
        try cancel.check()
        let (data, response, error) = box.get()
        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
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
            throw GitError.object(
                "HTTP request to \(safeURL) failed: \(detail)")
        }
        guard let response else {
            throw GitError.object("HTTP request returned no response")
        }
        return (data ?? Data(), response)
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
            if response.statusCode == 401 || response.statusCode == 403 {
                throw GitError.object(
                    "remote returned HTTP \(response.statusCode) for \(safeURL) (HTTP authentication is not implemented in this fetch foundation)")
            }
            throw GitError.object(
                "remote returned HTTP \(response.statusCode) for \(safeURL)")
        }
        guard let contentType = response.value(forHTTPHeaderField: "Content-Type") else {
            throw GitError.object(
                "missing content type for \(safeURL) (expected \(expectedContentType))")
        }
        let mediaType = contentType
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces)
            .lowercased() ?? ""
        guard mediaType == expectedContentType.lowercased() else {
            throw GitError.object(
                "unexpected content type \"\(contentType)\" for \(safeURL) (expected \(expectedContentType))")
        }
        try cancel.check()
        guard data.count <= packMaxResponseBytes else {
            throw GitError.object(
                "HTTP response size \(data.count) exceeds the supported limit of \(packMaxResponseBytes) bytes")
        }
        return [UInt8](data)
    }

    func fetchAdvertisement(baseURL: String, cancel: CancelToken) throws -> RefAdvertisement {
        guard let url = URL(string: baseURL + "/info/refs?service=git-upload-pack") else {
            throw GitError.object(
                "invalid smart HTTP discovery URL for \(redactedURLString(baseURL))")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(
            "application/x-git-upload-pack-advertisement", forHTTPHeaderField: "Accept")
        request.setValue("kestrel-git/0.1", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = timeout
        let (data, response) = try performHTTP(request, cancel: cancel)
        let bytes = try validateResponse(
            response,
            data: data,
            url: url,
            expectedContentType: "application/x-git-upload-pack-advertisement",
            cancel: cancel)
        return try parseSmartHTTPAdvertisement(bytes, expectedService: "git-upload-pack")
    }

    func postUploadPack(baseURL: String, body: [UInt8], cancel: CancelToken) throws -> [UInt8] {
        guard let url = URL(string: baseURL + "/git-upload-pack") else {
            throw GitError.object(
                "invalid smart HTTP upload-pack URL for \(redactedURLString(baseURL))")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(body)
        request.setValue("application/x-git-upload-pack-request", forHTTPHeaderField: "Content-Type")
        request.setValue("application/x-git-upload-pack-result", forHTTPHeaderField: "Accept")
        request.setValue("kestrel-git/0.1", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = timeout
        let (data, response) = try performHTTP(request, cancel: cancel)
        return try validateResponse(
            response,
            data: data,
            url: url,
            expectedContentType: "application/x-git-upload-pack-result",
            cancel: cancel)
    }
}

// MARK: - Fetch planning and ref updates

private struct PlannedFetchUpdate {
    var remoteRef: String
    var localRef: String
    var oldOid: String?
    var newOid: String
    var force: Bool
}

private struct FetchPlan {
    var updates: [PlannedFetchUpdate]
    var wants: [String]
}

private func planFetchUpdates(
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
                    "refspec mapping for \"\(remoteRef)\" produced invalid local ref \"\(localRef)\"")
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

private func collectFetchHaves(repository: Repository) -> [String] {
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

private func fetchCommitOid(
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
private func fetchCommitIsAncestor(
    repository: Repository,
    ancestorOid: String,
    descendantOid: String,
    localRef: String
) throws -> Bool {
    let ancestor = try fetchCommitOid(repository: repository, oid: ancestorOid, for: localRef)
    let descendant = try fetchCommitOid(repository: repository, oid: descendantOid, for: localRef)
    if ancestor == descendant { return true }
    var visited = Set<String>()
    var stack = [descendant]
    while let current = stack.popLast() {
        if !visited.insert(current).inserted { continue }
        if current == ancestor { return true }
        let details: CommitDetails
        do {
            details = try repository.commitInfo(current)
        } catch {
            throw GitError.object(
                "fetch fast-forward check for \(localRef) failed on missing/malformed commit \(current): \(error)")
        }
        for parent in details.parents where !visited.contains(parent) {
            stack.append(parent)
        }
    }
    return false
}

private func applyFetchUpdates(
    repository: Repository,
    planned: [PlannedFetchUpdate],
    cancel: CancelToken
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
                    localRef: update.localRef)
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
    let requests = planned.map {
        RefUpdateRequest(
            localRef: $0.localRef, oldOid: $0.oldOid, newOid: $0.newOid)
    }
    // Reflog/FETCH_HEAD/remote-HEAD parity is intentionally a follow-up;
    // this foundation commits ref updates transactionally with locks + CAS.
    try cancel.check()
    try repository.applyRefUpdatesTransactionally(requests)
    return planned.map {
        FetchedRefUpdate(
            localRef: $0.localRef, oldOid: $0.oldOid, newOid: $0.newOid)
    }
}

// MARK: - Smart HTTP transport

public final class SmartHTTPRemoteTransport: GitRemoteTransport, @unchecked Sendable {
    public let timeout: TimeInterval

    public init(timeout: TimeInterval = 60) {
        self.timeout = timeout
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
                "SSH remote transport is not implemented in this fetch foundation (only smart HTTP(S) fetch is supported)")
        case .local:
            throw GitError.object(
                "local path remote transport is not implemented in this fetch foundation (only smart HTTP(S) fetch is supported; no process spawning on iOS)")
        case .https:
            break
        }
        let baseURL = try validateSmartHTTPBaseURL(resolved.url)
        let refspecs = try parseFetchRefspecs(resolved.refspecStrings)
        let client = SmartHTTPClient(timeout: timeout)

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
            repository: repository, planned: plan.updates, cancel: options.cancel)
        options.emit("done")
        return FetchOutcome(refs: updates, receivedPack: receivedPack)
    }

    public func pull(
        repository: Repository,
        remote: RemoteRef,
        options: RemoteOptions
    ) throws -> PullOutcome {
        throw GitError.object(
            "pull is not implemented for the smart HTTP transport (fetch-only foundation; pull lands with the full S9 transport)")
    }

    public func push(
        repository: Repository,
        remote: RemoteRef,
        refspecs: [String],
        options: RemoteOptions
    ) throws -> PushOutcome {
        throw GitError.object(
            "push is not implemented for the smart HTTP transport (fetch-only foundation; push lands with the full S9 transport)")
    }
}
