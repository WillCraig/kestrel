// Pure transport planning/request/response logic ported from
// core/crates/git/src/transport.rs. Network and process transports are
// intentionally left to S9 (D5); the Repository transport seam reports
// unavailable instead of faking progress.
import Foundation

// MARK: - SSH target parsing / shell quoting

public func parseSshUrl(_ url: String) -> SshTarget? {
    if url.hasPrefix("ssh://") || url.hasPrefix("SSH://") {
        let rest = String(url.dropFirst(6))
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let authority = String(rest[..<slash])
        let path = String(rest[rest.index(after: slash)...])
        let user: String
        let hostPort: String
        if let at = authority.firstIndex(of: "@") {
            user = String(authority[..<at])
            hostPort = String(authority[authority.index(after: at)...])
        } else {
            user = "git"
            hostPort = authority
        }
        let host: String
        let port: UInt16
        if let colon = hostPort.lastIndex(of: ":") {
            let portText = String(hostPort[hostPort.index(after: colon)...])
            if !portText.isEmpty, portText.allSatisfy({ $0.isASCII && $0.isNumber }),
               let parsed = UInt16(portText) {
                host = String(hostPort[..<colon])
                port = parsed
            } else {
                host = hostPort
                port = 22
            }
        } else {
            host = hostPort
            port = 22
        }
        return SshTarget(user: user, host: host, port: port, path: "/" + path)
    }
    if transportForUrl(url) == .ssh {
        guard let colon = url.firstIndex(of: ":") else { return nil }
        let userHost = String(url[..<colon])
        let path = String(url[url.index(after: colon)...])
        guard let at = userHost.firstIndex(of: "@") else { return nil }
        let user = String(userHost[..<at])
        let host = String(userHost[userHost.index(after: at)...])
        return SshTarget(user: user, host: host, port: 22, path: path)
    }
    return nil
}

public func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

// MARK: - Pack writing

public func writePackHeader(typeCode: UInt8, size: UInt64, into out: inout [UInt8]) {
    var value = size
    var first = (typeCode << 4) | UInt8(value & 0x0f)
    value >>= 4
    if value > 0 { first |= 0x80 }
    out.append(first)
    while value > 0 {
        var byte = UInt8(value & 0x7f)
        value >>= 7
        if value > 0 { byte |= 0x80 }
        out.append(byte)
    }
}

public func writePackHeader(typeCode: UInt8, size: UInt64) -> [UInt8] {
    var out: [UInt8] = []
    writePackHeader(typeCode: typeCode, size: size, into: &out)
    return out
}

// MARK: - Push report parsing

public func parsePushReport(_ response: String) -> (unpackOk: Bool, messages: [String: String]) {
    var lines = response.components(separatedBy: "\n")
    while let last = lines.last, last.isEmpty { lines.removeLast() }
    lines = lines.map { line in
        var trimmed = line
        if trimmed.hasSuffix("\r") { trimmed.removeLast() }
        return trimmed
    }
    guard let parsed = try? parsePushReportLines(lines) else {
        return (false, [:])
    }
    var messages: [String: String] = [:]
    for (name, status) in parsed.statuses {
        switch status {
        case .ok:
            messages[name] = ""
        case .ng(let reason):
            messages[name] = sanitizedPushReportMessage(reason)
        }
    }
    if let unpackMessage = parsed.unpackMessage {
        messages["*unpack*"] = unpackMessage
    }
    return (parsed.unpackOk, messages)
}

// MARK: - Credentials (gix credential-helper bridge equivalent)

public struct CredentialContext: Equatable, Sendable {
    public var url: String?
    public var protocolName: String?
    public var host: String?
    public var path: String?
    public var username: String?

    public init(
        url: String? = nil,
        protocolName: String? = nil,
        host: String? = nil,
        path: String? = nil,
        username: String? = nil
    ) {
        self.url = url
        self.protocolName = protocolName
        self.host = host
        self.path = path
        self.username = username
    }
}

public enum CredentialAction: Equatable, Sendable {
    case get(CredentialContext)
    case store(Data)
    case erase(CredentialContext)

    public static func getForUrl(_ url: String, username: String? = nil) -> CredentialAction {
        .get(CredentialContext(url: url, username: username))
    }
}

public struct CredentialIdentity: Equatable, Sendable {
    public var username: String
    public var password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

public struct CredentialOutcome: Equatable, Sendable {
    public var identity: CredentialIdentity

    public init(identity: CredentialIdentity) {
        self.identity = identity
    }
}

public func contextUrl(_ ctx: CredentialContext) -> String {
    if let url = ctx.url { return url }
    let proto = ctx.protocolName ?? "https"
    let host = ctx.host ?? ""
    let path = ctx.path ?? ""
    if path.isEmpty { return "\(proto)://\(host)" }
    if path.hasPrefix("/") { return "\(proto)://\(host)\(path)" }
    return "\(proto)://\(host)/\(path)"
}

public func credentialAction(
    provider: CredentialProvider,
    action: CredentialAction
) -> CredentialOutcome? {
    switch action {
    case .get(let ctx):
        let request = CredentialRequest(url: contextUrl(ctx), username: ctx.username)
        guard let credential = provider.getCredentials(request) else { return nil }
        let username = credential.username.isEmpty
            ? (ctx.username ?? "")
            : credential.username
        return CredentialOutcome(
            identity: CredentialIdentity(username: username, password: credential.password))
    case .store(let bytes):
        if let (url, credential) = parseStoredContext(bytes) {
            provider.storeCredentials(url, credential)
        }
        return nil
    case .erase:
        return nil
    }
}

public func parseStoredContext(_ bytes: Data) -> (url: String, credential: Credential)? {
    parseStoredContext([UInt8](bytes))
}

public func parseStoredContext(_ bytes: [UInt8]) -> (url: String, credential: Credential)? {
    let text = String(decoding: bytes, as: UTF8.self)
    var fields: [String: String] = [:]
    for rawLine in text.components(separatedBy: "\n") {
        guard let equal = rawLine.firstIndex(of: "=") else { continue }
        let key = String(rawLine[..<equal]).trimmingCharacters(in: .whitespaces)
        let value = String(rawLine[rawLine.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
        fields[key] = value
    }
    let url: String
    if let explicit = fields["url"] {
        url = explicit
    } else if let proto = fields["protocol"], let host = fields["host"] {
        url = "\(proto)://\(host)"
    } else {
        return nil
    }
    let credential = Credential(
        username: fields["username"] ?? "",
        password: fields["password"] ?? "")
    return (url, credential)
}

// MARK: - Push / fetch planning

public struct PushSpec: Equatable, Sendable {
    public var srcOid: String?
    public var dst: String
    public var force: Bool

    public init(srcOid: String?, dst: String, force: Bool) {
        self.srcOid = srcOid
        self.dst = dst
        self.force = force
    }
}

public struct PushUpdate: Equatable, Sendable {
    public var dst: String
    public var old: String
    public var new: String?
    public var force: Bool

    public init(dst: String, old: String, new: String?, force: Bool) {
        self.dst = dst
        self.old = old
        self.new = new
        self.force = force
    }
}

/// Git's default fetch refspecs are forced (`+`).
///
/// Parity decision: forced updates intentionally bypass commit/fast-forward
/// validation and may point refs at any existing object, including
/// non-commit (tag/tree/blob) or malformed objects, matching Git `+`
/// refspec semantics. Non-force refspecs strictly require a valid commit
/// tip and fast-forward ancestry. Do not tighten forced behavior silently.
public let defaultFetchRefspecStrings: [String] = [
    "+refs/heads/*:refs/remotes/origin/*",
    "+refs/tags/*:refs/tags/*",
]

func parsePushRefspecs(repo: Repository, refspecs: [String]) throws -> [PushSpec] {
    var out: [PushSpec] = []
    for raw in refspecs {
        let force = raw.hasPrefix("+")
        let spec = force ? String(raw.dropFirst()) : raw
        let src: String
        let dst: String
        if let colon = spec.firstIndex(of: ":") {
            src = String(spec[..<colon])
            dst = String(spec[spec.index(after: colon)...])
        } else {
            src = spec
            dst = spec
        }
        if dst.isEmpty {
            throw GitError.object("invalid refspec \"\(raw)\"")
        }
        let dstFull = dst.hasPrefix("refs/") ? dst : "refs/heads/\(dst)"
        guard Repository.isValidRefFullName(dstFull) else {
            throw GitError.invalidRefName(
                "push destination \"\(dst)\" is not a valid full ref name")
        }
        let srcOid: String?
        if src.isEmpty {
            srcOid = nil
        } else {
            try validatePushSourceName(src)
            srcOid = try resolvePushSrc(repo: repo, src: src)
        }
        out.append(PushSpec(srcOid: srcOid, dst: dstFull, force: force))
    }
    return out
}

func validatePushSourceName(_ src: String) throws {
    if src == "HEAD" { return }
    if src.count == 40, GitHash.isHexOid(src) { return }
    if src.hasPrefix("refs/") {
        guard Repository.isValidRefFullName(src) else {
            throw GitError.invalidRefName(
                "push source \"\(src)\" is not a valid full ref name")
        }
    } else {
        guard Repository.isValidBranchName(src),
              Repository.isValidRefFullName("refs/heads/\(src)")
        else {
            throw GitError.invalidRefName(
                "push source \"\(src)\" is not a valid branch/tag name")
        }
    }
}

func resolvePushSrc(repo: Repository, src: String) throws -> String {
    if src.count == 40, GitHash.isHexOid(src) {
        do {
            _ = try repo.objectStore.readObject(src.lowercased())
        } catch {
            throw GitError.object("push source \"\(src)\": \(error)")
        }
        return src.lowercased()
    }
    let candidates: [String]
    if src.hasPrefix("refs/") {
        candidates = [src]
    } else {
        candidates = ["refs/heads/\(src)", "refs/tags/\(src)", src]
    }
    for candidate in candidates {
        if let id = repo.directRefTarget(candidate) {
            return id
        }
    }
    if src == "HEAD" {
        guard let id = repo.resolveRef("HEAD") else {
            throw GitError.headId("HEAD does not point at a commit")
        }
        return id
    }
    throw GitError.object("cannot resolve push source \"\(src)\"")
}

func defaultPushSpec(repo: Repository) throws -> PushSpec {
    guard let headName = repo.headSymbolicRefName() else {
        throw GitError.object("HEAD is detached; specify refspecs")
    }
    let branch = headName.hasPrefix("refs/heads/")
        ? String(headName.dropFirst("refs/heads/".count))
        : headName
    guard let tip = try repo.headCommitOid() else {
        throw GitError.headId("HEAD does not point at a commit")
    }
    let dst: String
    if let tracking = repo.branchTrackingRefName(headName) {
        if tracking.hasPrefix("refs/remotes/") {
            let rest = String(tracking.dropFirst("refs/remotes/".count))
            if let slash = rest.firstIndex(of: "/") {
                dst = "refs/heads/\(rest[rest.index(after: slash)...])"
            } else {
                dst = "refs/heads/\(rest)"
            }
        } else {
            dst = tracking
        }
    } else {
        dst = "refs/heads/\(branch)"
    }
    return PushSpec(srcOid: tip, dst: dst, force: false)
}

// MARK: - Object collection / pack building

func peelToCommitId(repo: Repository, _ id: String) -> String? {
    var current = id
    // Up to 16 tag objects may wrap the target commit.
    for _ in 0..<17 {
        guard let object = try? repo.objectStore.readObject(current) else { return nil }
        if object.type == "commit" { return current }
        if object.type == "tag" {
            guard let next = try? parseTagTargetOid(tagOid: current, data: object.data) else {
                return nil
            }
            current = next
            continue
        }
        return nil
    }
    return nil
}

func collectTree(
    repo: Repository,
    treeId: String,
    seen: inout Set<String>,
    ordered: inout [String],
    cancel: CancelToken? = nil
) throws {
    try cancel?.check()
    if !seen.insert(treeId).inserted { return }
    ordered.append(treeId)
    let entries: [GitTreeEntry]
    do {
        entries = try repo.objectStore.readTree(treeId)
    } catch {
        throw GitError.object("\(error)")
    }
    for entry in entries {
        try cancel?.check()
        let kind = entry.mode & 0o170000
        if kind == 0o160000 { continue }
        if kind == 0o040000 {
            try collectTree(
                repo: repo, treeId: entry.oidHex, seen: &seen, ordered: &ordered, cancel: cancel)
        } else if seen.insert(entry.oidHex).inserted {
            ordered.append(entry.oidHex)
        }
    }
}

func collectPushObjects(
    repo: Repository,
    tips: [String],
    hide: [String],
    cancel: CancelToken? = nil
) throws -> [String] {
    try cancel?.check()
    var seen = Set<String>()
    var ordered: [String] = []
    let commitTips = tips.compactMap { peelToCommitId(repo: repo, $0) }
    if commitTips.isEmpty { return ordered }
    let hideCommits = hide.compactMap { peelToCommitId(repo: repo, $0) }
    var hidden = Set<String>()
    for hideTip in hideCommits {
        try cancel?.check()
        do {
            let ancestors = try repo.ancestorSet(hideTip, cancel: cancel)
            hidden.formUnion(ancestors)
        } catch let error as GitError where error == .cancelled {
            throw error
        } catch {
            // Best-effort hide-set traversal preserves the previous fallback
            // for malformed/unwalkable remote tips; cancellation still wins.
        }
    }
    var stack = commitTips
    while let commitId = stack.popLast() {
        try cancel?.check()
        if hidden.contains(commitId) || seen.contains(commitId) { continue }
        seen.insert(commitId)
        ordered.append(commitId)
        let details: CommitDetails
        do {
            details = try repo.commitInfo(commitId)
        } catch {
            throw GitError.walk("\(error)")
        }
        let treeId = try repo.peelToTree(commitId)
        try collectTree(
            repo: repo, treeId: treeId, seen: &seen, ordered: &ordered, cancel: cancel)
        for parent in details.parents.reversed() where !seen.contains(parent) && !hidden.contains(parent) {
            stack.append(parent)
        }
    }
    return ordered
}

func collectTagChain(
    repo: Repository,
    id: String,
    ordered: inout [String],
    cancel: CancelToken? = nil
) throws {
    var current = id
    var tagDepth = 0
    while true {
        try cancel?.check()
        let object: GitObject
        do {
            object = try repo.objectStore.readObject(current)
        } catch {
            throw GitError.object("\(error)")
        }
        if object.type != "tag" { return }
        tagDepth += 1
        guard tagDepth <= 16 else {
            throw GitError.object("tag chain too deep at \(id) (limit 16 tags)")
        }
        if ordered.contains(current) { return }
        ordered.append(current)
        current = try parseTagTargetOid(tagOid: current, data: object.data)
    }
}

func isAncestorOf(repo: Repository, ancestor: String, descendant: String) -> Bool {
    guard let desc = peelToCommitId(repo: repo, descendant) else { return true }
    let anc = peelToCommitId(repo: repo, ancestor) ?? ancestor
    if anc == desc { return true }
    var visited = Set<String>()
    var stack = [desc]
    while let current = stack.popLast() {
        if !visited.insert(current).inserted { continue }
        if current == anc { return true }
        guard let details = try? repo.commitInfo(current) else { continue }
        for parent in details.parents { stack.append(parent) }
    }
    return false
}

/// Builds a packfile v2 (no deltas) containing `objects`.
func buildPack(
    repo: Repository,
    objects: [String],
    cancel: CancelToken? = nil
) throws -> [UInt8] {
    try cancel?.check()
    var pack: [UInt8] = []
    pack.append(contentsOf: Array("PACK".utf8))
    pack.append(contentsOf: [0, 0, 0, 2])
    let count = UInt32(objects.count)
    pack.append(contentsOf: [
        UInt8((count >> 24) & 0xFF), UInt8((count >> 16) & 0xFF),
        UInt8((count >> 8) & 0xFF), UInt8(count & 0xFF),
    ])
    for id in objects {
        try cancel?.check()
        let object: GitObject
        do {
            object = try repo.objectStore.readObject(id)
        } catch {
            throw GitError.object("\(error)")
        }
        let typeCode: UInt8
        switch object.type {
        case "commit": typeCode = 1
        case "tree": typeCode = 2
        case "blob": typeCode = 3
        case "tag": typeCode = 4
        default: throw GitError.object("unknown object type \(object.type)")
        }
        writePackHeader(typeCode: typeCode, size: UInt64(object.data.count), into: &pack)
        pack.append(contentsOf: GitZlib.deflate(object.data))
    }
    let hash = GitHash.sha1(Data(pack))
    pack.append(contentsOf: hash)
    return pack
}

// MARK: - Handshake helpers (pure)

/// Parse the advertised refs from a v1 smart-protocol advertisement
/// (first line `pkt-line` payloads without the 4-hex length prefix):
/// returns full ref name -> object id, excluding HEAD and peeled entries.
public func parseAdvertisedRefs(_ refLines: [String]) -> [String: String] {
    var out: [String: String] = [:]
    for raw in refLines {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { continue }
        // First line may carry capabilities after a NUL.
        let core = line.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? line
        let parts = core.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { continue }
        let oid = parts[0]
        var name = parts[1]
        if name.hasSuffix("^{}") { continue }
        if let peelMark = name.range(of: "^{}") {
            _ = peelMark
            continue
        }
        if name == "HEAD" { continue }
        name = name.trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("refs/"), Repository.isValidRefFullName(name) {
            out[name] = oid
        }
    }
    return out
}
