// Host-key verification, known_hosts parsing/matching/learning, and the
// trust-on-first-use callback. Ported from
// core/crates/remote/src/client/known_hosts.rs with OpenSSH hashed `|1|`
// host entries, wildcard/negated patterns, and @revoked markers.
import Foundation
import CryptoKit

/// Decides whether a server's host key is trusted.
public protocol HostKeyVerifier {
    /// Returns `true` to accept, `false` to reject, and throws for a changed
    /// key (`SSHError.hostKeyChanged`) or a known_hosts failure.
    func verify(host: String, port: UInt16, key: SSHHostKey) throws -> Bool
}

/// Called when a host key is not present in known_hosts.
public protocol HostKeyCallback {
    /// `fingerprint` is the SHA-256 fingerprint (unpadded base64, no
    /// `SHA256:` prefix). Returning `true` trusts the key.
    func confirmUnknownHost(host: String, port: UInt16, fingerprint: String) -> Bool
}

/// Callback that rejects every unknown host key (strict mode).
public struct RejectUnknownHost: HostKeyCallback, Sendable {
    public init() {}
    public func confirmUnknownHost(host: String, port: UInt16, fingerprint: String) -> Bool {
        false
    }
}

/// Callback that trusts every unknown host (trust on first use, no prompt).
public struct AcceptNewHost: HostKeyCallback, Sendable {
    public init() {}
    public func confirmUnknownHost(host: String, port: UInt16, fingerprint: String) -> Bool {
        true
    }
}

/// Adapts a closure into a `HostKeyCallback`.
public struct FnHostKeyCallback: HostKeyCallback, @unchecked Sendable {
    private let body: (String, UInt16, String) -> Bool

    public init(_ body: @escaping (String, UInt16, String) -> Bool) {
        self.body = body
    }

    public func confirmUnknownHost(host: String, port: UInt16, fingerprint: String) -> Bool {
        body(host, port, fingerprint)
    }
}

/// One parsed known_hosts entry.
public struct KnownHostsEntry: Equatable, Sendable {
    /// 1-based line number in the file.
    public var lineNumber: Int
    /// Optional leading marker (`@cert-authority`, `@revoked`, ...).
    public var marker: String?
    /// Host patterns (comma-separated list split out; may include `!`, `*`,
    /// `?`, or hashed `|1|salt|hash` forms).
    public var hosts: [String]
    public var key: SSHHostKey
    public var comment: String?
}

/// Result of checking a presented key against known_hosts entries.
public enum KnownHostsCheck: Equatable, Sendable {
    case match
    case unknown
    case changed(line: Int)
}

/// Parsed known_hosts contents with OpenSSH matching semantics.
public struct KnownHostsFile: Equatable, Sendable {
    public var entries: [KnownHostsEntry]

    public init(contents: String) {
        var parsed: [KnownHostsEntry] = []
        var lineNumber = 0
        for rawLine in contents.components(separatedBy: "\n") {
            lineNumber += 1
            var line = rawLine
            if line.hasSuffix("\r") { line.removeLast() }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            var fieldIndex = 0
            var marker: String?
            if let first = tokens.first, first.hasPrefix("@") {
                marker = first
                fieldIndex = 1
            }
            guard tokens.count >= fieldIndex + 3 else { continue }
            let hostField = tokens[fieldIndex]
            let algorithm = tokens[fieldIndex + 1]
            let blobField = tokens[fieldIndex + 2]
            guard
                let key = try? SSHHostKey(
                    knownHostsAlgorithm: algorithm, base64Blob: blobField)
            else { continue }
            var comment: String?
            if tokens.count > fieldIndex + 3 {
                comment = tokens[(fieldIndex + 3)...].joined(separator: " ")
            }
            parsed.append(
                KnownHostsEntry(
                    lineNumber: lineNumber,
                    marker: marker,
                    hosts: hostField.split(separator: ",", omittingEmptySubsequences: false).map(
                        String.init),
                    key: key,
                    comment: comment))
        }
        self.entries = parsed
    }

    /// The host string OpenSSH matches/hashes: bare host for port 22,
    /// `[host]:port` otherwise.
    public static func lookupHost(_ host: String, port: UInt16) -> String {
        port == 22 ? host : "[\(host)]:\(port)"
    }

    /// Checks a presented key against parsed entries.
    public func check(host: String, port: UInt16, key: SSHHostKey) throws -> KnownHostsCheck {
        let presented = key.canonical
        let lookup = KnownHostsFile.lookupHost(host, port: port)
        var firstDifferentLine: Int?
        for entry in entries {
            if let marker = entry.marker, marker != "@revoked" {
                // @cert-authority and unknown markers do not directly pin
                // host keys.
                continue
            }
            guard KnownHostsFile.hostMatches(entry.hosts, lookupHost: lookup) else {
                continue
            }
            let recorded = entry.key.canonical
            if entry.marker == "@revoked" {
                if recorded == presented {
                    return .changed(line: entry.lineNumber)
                }
                continue
            }
            if recorded == presented {
                return .match
            }
            if firstDifferentLine == nil {
                firstDifferentLine = entry.lineNumber
            }
        }
        if let line = firstDifferentLine {
            return .changed(line: line)
        }
        return .unknown
    }

    /// Whether any host pattern in `patterns` matches `lookupHost`.
    static func hostMatches(_ patterns: [String], lookupHost: String) -> Bool {
        var positive = false
        for pattern in patterns {
            var pat = pattern
            var negated = false
            if pat.hasPrefix("!") {
                negated = true
                pat.removeFirst()
            }
            let matched: Bool
            if pat.hasPrefix("|1|") {
                matched = matchHashedPattern(pat, host: lookupHost)
            } else {
                matched = globMatch(pattern: pat, text: lookupHost)
            }
            if matched {
                if negated { return false }
                positive = true
            }
        }
        return positive
    }

    private static func matchHashedPattern(_ pattern: String, host: String) -> Bool {
        let parts = pattern.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[1] == "1" else { return false }
        guard let salt = Data(base64Encoded: String(parts[2])),
            let expected = Data(base64Encoded: String(parts[3]))
        else { return false }
        let key = SymmetricKey(data: salt)
        let code = HMAC<Insecure.SHA1>.authenticationCode(
            for: Data(host.utf8), using: key)
        let actual = Data(code)
        guard actual.count == expected.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(actual, expected) {
            diff |= a ^ b
        }
        return diff == 0
    }

    /// Case-insensitive shell-style glob matching (`*` and `?`).
    static func globMatch(pattern: String, text: String) -> Bool {
        let p = Array(pattern.lowercased())
        let t = Array(text.lowercased())
        var pi = 0
        var ti = 0
        var starIndex = -1
        var matchIndex = 0
        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) {
                pi += 1
                ti += 1
            } else if pi < p.count && p[pi] == "*" {
                starIndex = pi
                matchIndex = ti
                pi += 1
            } else if starIndex != -1 {
                pi = starIndex + 1
                matchIndex += 1
                ti = matchIndex
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    /// Formats the known_hosts line to learn/append for a trusted key.
    public static func learnLine(host: String, port: UInt16, key: SSHHostKey) -> String {
        let lookup = lookupHost(host, port: port)
        let canonical = key.canonical
        return "\(lookup) \(canonical.canonicalAlgorithm) \(sshBase64(canonical.canonicalBlob))\n"
    }

    /// Reads a known_hosts file and checks the key. A missing file is treated
    /// as empty (unknown host); read failures surface as
    /// `SSHError.knownHosts`.
    public static func checkFile(
        path: String, host: String, port: UInt16, key: SSHHostKey
    ) throws -> KnownHostsCheck {
        let contents: String
        if FileManager.default.fileExists(atPath: path) {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                contents = String(decoding: data, as: UTF8.self)
            } catch {
                throw SSHError.knownHosts(error.localizedDescription)
            }
        } else {
            contents = ""
        }
        return try KnownHostsFile(contents: contents).check(host: host, port: port, key: key)
    }

    /// Appends a learned host key to the known_hosts file at `path`,
    /// creating the file (and parent directory) when missing.
    public static func learnFile(
        path: String, host: String, port: UInt16, key: SSHHostKey
    ) throws {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parent, withIntermediateDirectories: true)
            var existing = Data()
            if FileManager.default.fileExists(atPath: path) {
                existing = try Data(contentsOf: url)
            }
            if !existing.isEmpty, existing.last != 0x0A {
                existing.append(0x0A)
            }
            existing.append(contentsOf: learnLine(host: host, port: port, key: key).utf8)
            try existing.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: path)
        } catch {
            throw SSHError.knownHosts(error.localizedDescription)
        }
    }
}

/// `HostKeyVerifier` backed by a known_hosts file.
public struct KnownHostsVerifier: HostKeyVerifier {
    public let path: String
    public let callback: (any HostKeyCallback)?
    public let learnOnTrust: Bool
    /// Bound on the unknown-host callback. Expiry rejects (fail-closed) and
    /// never learns the key. `.zero` waits unbounded.
    public let promptTimeout: Duration

    /// Strict verifier: unknown hosts are rejected, nothing is learned.
    public init(strictPath path: String) {
        self.path = path
        self.callback = nil
        self.learnOnTrust = false
        self.promptTimeout = SSHDefaults.hostKeyPromptTimeout
    }

    /// Designed initializer.
    public init(
        path: String,
        callback: (any HostKeyCallback)?,
        learnOnTrust: Bool,
        promptTimeout: Duration = SSHDefaults.hostKeyPromptTimeout
    ) {
        self.path = path
        self.callback = callback
        self.learnOnTrust = learnOnTrust
        self.promptTimeout = promptTimeout
    }

    /// Strict verifier (Rust parity name).
    public static func strict(path: String) -> KnownHostsVerifier {
        KnownHostsVerifier(strictPath: path)
    }

    /// Verifier that consults `callback` for unknown hosts and, on trust,
    /// appends the key to the file at `path`.
    public static func withCallback(
        path: String, callback: any HostKeyCallback
    ) -> KnownHostsVerifier {
        KnownHostsVerifier(path: path, callback: callback, learnOnTrust: true)
    }

    /// Like `withCallback` but never writes the file.
    public static func withCallbackNoLearn(
        path: String, callback: any HostKeyCallback
    ) -> KnownHostsVerifier {
        KnownHostsVerifier(path: path, callback: callback, learnOnTrust: false)
    }

    /// `~/.ssh/known_hosts` for the current user.
    public static func defaultPath(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        var home: String?
        if let value = env["HOME"], !value.isEmpty {
            home = value
        } else if let value = env["USERPROFILE"], !value.isEmpty {
            home = value
        }
        guard let home else {
            throw SSHError.knownHosts("no home directory")
        }
        return home + "/.ssh/known_hosts"
    }

    public func verify(host: String, port: UInt16, key: SSHHostKey) throws -> Bool {
        let canonical = key.canonical
        switch try KnownHostsFile.checkFile(
            path: path, host: host, port: port, key: canonical)
        {
        case .match:
            return true
        case .unknown:
            guard let callback else { return false }
            let accepted = confirmWithTimeout(
                callback: callback, host: host, port: port, fingerprint: canonical.fingerprint)
            guard accepted else { return false }
            if learnOnTrust {
                try KnownHostsFile.learnFile(
                    path: path, host: host, port: port, key: canonical)
            }
            return true
        case .changed(let line):
            throw SSHError.hostKeyChanged(fingerprint: canonical.fingerprint, line: line)
        }
    }

    /// Invokes the unknown-host callback under `promptTimeout`. A timed-out
    /// prompt returns `false` without learning the key. If the callback
    /// finishes later its answer is ignored.
    private func confirmWithTimeout(
        callback: any HostKeyCallback, host: String, port: UInt16, fingerprint: String
    ) -> Bool {
        let timeoutNanos = sshDurationNanoseconds(promptTimeout)
        if timeoutNanos == 0 {
            return callback.confirmUnknownHost(host: host, port: port, fingerprint: fingerprint)
        }
        let semaphore = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable {
            var accepted = false
        }
        let box = ResultBox()
        DispatchQueue.global(qos: .userInitiated).async {
            box.accepted = callback.confirmUnknownHost(
                host: host, port: port, fingerprint: fingerprint)
            semaphore.signal()
        }
        let seconds = Double(timeoutNanos) / 1_000_000_000.0
        let waitResult = semaphore.wait(timeout: .now() + seconds)
        guard waitResult == .success else {
            return false
        }
        return box.accepted
    }
}

/// Verifier that pins exactly one host key by fingerprint.
public struct FixedHostKeyVerifier: HostKeyVerifier, Equatable, Sendable {
    public let fingerprint: String

    /// Pins to `fingerprint` (a leading `SHA256:` prefix and trailing `=`
    /// padding are normalized away).
    public init(_ fingerprint: String) {
        var raw = fingerprint
        if raw.hasPrefix("SHA256:") { raw.removeFirst("SHA256:".count) }
        while raw.hasSuffix("=") { raw.removeLast() }
        self.fingerprint = raw
    }

    public func verify(host: String, port: UInt16, key: SSHHostKey) throws -> Bool {
        key.fingerprint == fingerprint
    }
}
