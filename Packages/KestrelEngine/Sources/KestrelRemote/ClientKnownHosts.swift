// Host-key verification against an OpenSSH known_hosts file.
// Ported from core/crates/remote/src/client/known_hosts.rs. The real SSH
// handshake lands separately; this module provides the abstract host-key
// type plus pure parsing/matching/learning/change-detection semantics.
import Foundation
import CryptoKit
import KestrelRemoteProto

/// A public host key as presented by a server: algorithm name plus the raw
/// SSH wire-format key blob.
public struct RemoteHostKey: Equatable, Hashable, Sendable {
    public var algorithm: String
    public var blob: [UInt8]

    public init(algorithm: String, blob: [UInt8]) {
        self.algorithm = algorithm
        self.blob = blob
    }

    /// Canonical key type for known_hosts matching: RSA host-key algorithms
    /// negotiated by hash (`rsa-sha2-256`/`rsa-sha2-512`) record `ssh-rsa`.
    public var canonicalAlgorithm: String {
        if algorithm == "ssh-rsa" || algorithm.hasPrefix("rsa-sha2-") {
            return "ssh-rsa"
        }
        return algorithm
    }

    public var canonical: RemoteHostKey {
        RemoteHostKey(algorithm: canonicalAlgorithm, blob: blob)
    }

    /// SHA-256 fingerprint: base64, no padding, no `SHA256:` prefix.
    public var fingerprint: String {
        let digest = SHA256.hash(data: Data(blob))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
    }

    public var base64Blob: String {
        Data(blob).base64EncodedString()
    }

    /// Parses a `<algorithm> <base64-blob>` pair (known_hosts key fields).
    public init?(knownHostsAlgorithm: String, base64Blob: String) {
        guard let data = Data(base64Encoded: base64Blob, options: .ignoreUnknownCharacters)
        else { return nil }
        self.algorithm = knownHostsAlgorithm
        self.blob = Array(data)
    }
}

/// SHA-256 fingerprint of a host key (base64, no padding).
public func fingerprintOf(_ key: RemoteHostKey) -> String {
    key.fingerprint
}

/// One parsed known_hosts entry.
public struct KnownHostsEntry: Equatable, Sendable {
    /// 1-based line number in the file.
    public var lineNumber: Int
    /// Optional leading marker (`@cert-authority`, `@revoked`, …).
    public var marker: String?
    /// Host patterns (comma-separated list split out).
    public var hosts: [String]
    public var key: RemoteHostKey
    public var comment: String?
}

/// Result of checking a presented key against the known_hosts entries.
public enum KnownHostsCheck: Equatable, Sendable {
    /// A recorded key matches the presented key.
    case match
    /// No recorded key exists for this host.
    case unknown
    /// A recorded key for the same host differs: never auto-trusted.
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
            guard let key = RemoteHostKey(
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
                    hosts: hostField.split(separator: ",").map(String.init),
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
    public func check(host: String, port: UInt16, key: RemoteHostKey) throws -> KnownHostsCheck {
        let presented = key.canonical
        let lookup = KnownHostsFile.lookupHost(host, port: port)
        var firstHostLine: Int?
        for entry in entries {
            if let marker = entry.marker, marker != "@revoked" {
                continue
            }
            guard KnownHostsFile.hostMatches(entry.hosts, lookupHost: lookup) else {
                continue
            }
            if entry.marker == "@revoked" {
                firstHostLine = firstHostLine ?? entry.lineNumber
                continue
            }
            if entry.key.canonical == presented {
                return .match
            }
            firstHostLine = firstHostLine ?? entry.lineNumber
        }
        if let line = firstHostLine {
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
        // |1|base64(salt)|base64(HMAC-SHA1(salt, host))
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

    /// Case-insensitive shell-style glob matching (`*` and `?`) for
    /// known_hosts host patterns.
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
    public static func learnLine(host: String, port: UInt16, key: RemoteHostKey) -> String {
        let lookup = lookupHost(host, port: port)
        let canonical = key.canonical
        return "\(lookup) \(canonical.algorithm) \(canonical.base64Blob)\n"
    }

    /// Reads a known_hosts file and checks the key. A missing file is
    /// treated as empty (unknown host); read failures surface as
    /// `RemoteClientError.knownHosts`.
    public static func checkFile(
        path: String, host: String, port: UInt16, key: RemoteHostKey
    ) throws -> KnownHostsCheck {
        let contents: String
        if FileManager.default.fileExists(atPath: path) {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                contents = String(decoding: data, as: UTF8.self)
            } catch {
                throw RemoteClientError.knownHosts(error.localizedDescription)
            }
        } else {
            contents = ""
        }
        return try KnownHostsFile(contents: contents).check(host: host, port: port, key: key)
    }

    /// Appends a learned host key to the known_hosts file at `path`,
    /// creating the file (and parent directory) when missing.
    public static func learnFile(
        path: String, host: String, port: UInt16, key: RemoteHostKey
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
        } catch {
            throw RemoteClientError.knownHosts(error.localizedDescription)
        }
    }
}

/// Decides whether a server's host key is trusted.
public protocol HostKeyVerifier {
    /// `true` accepts the key, `false` rejects it, and a thrown error is a
    /// changed key (`RemoteClientError.hostKeyChanged`) or file failure.
    func verify(host: String, port: UInt16, key: RemoteHostKey) throws -> Bool
}

/// Called when a host key is not present in known_hosts.
public protocol HostKeyCallback {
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
public struct FnHostKeyCallback: HostKeyCallback {
    private let body: (String, UInt16, String) -> Bool

    public init(_ body: @escaping (String, UInt16, String) -> Bool) {
        self.body = body
    }

    public func confirmUnknownHost(host: String, port: UInt16, fingerprint: String) -> Bool {
        body(host, port, fingerprint)
    }
}

/// `HostKeyVerifier` backed by a known_hosts file.
public struct KnownHostsVerifier: HostKeyVerifier {
    public let path: String
    private let callback: HostKeyCallback?
    private let learnOnTrust: Bool

    /// Bound on the unknown-host prompt. Expiry rejects (fail-closed) and
    /// never learns the key. `.zero` waits unbounded.
    public let promptTimeout: Duration

    /// Strict verifier: unknown hosts are rejected, nothing is learned.
    public init(strictPath path: String) {
        self.path = path
        self.callback = nil
        self.learnOnTrust = false
        self.promptTimeout = .seconds(120)
    }

    /// Verifier that consults `callback` for unknown hosts and, on trust,
    /// appends the key to the file at `path`.
    public init(path: String, callback: HostKeyCallback) {
        self.path = path
        self.callback = callback
        self.learnOnTrust = true
        self.promptTimeout = .seconds(120)
    }

    /// Like `init(path:callback:)` but never writes the file.
    public init(
        path: String, callback: HostKeyCallback, learnOnTrust: Bool,
        promptTimeout: Duration = .seconds(120)
    ) {
        self.path = path
        self.callback = callback
        self.learnOnTrust = learnOnTrust
        self.promptTimeout = promptTimeout
    }

    /// `~/.ssh/known_hosts` for the current user.
    public static func defaultPath(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        var home: String?
        if let h = env["HOME"], !h.isEmpty {
            home = h
        } else if let p = env["USERPROFILE"], !p.isEmpty {
            home = p
        }
        guard let home else {
            throw RemoteClientError.knownHosts("no home directory")
        }
        return home + "/.ssh/known_hosts"
    }

    public func verify(host: String, port: UInt16, key: RemoteHostKey) throws -> Bool {
        let canonical = key.canonical
        switch try KnownHostsFile.checkFile(
            path: path, host: host, port: port, key: canonical)
        {
        case .match:
            return true
        case .unknown:
            guard let callback else { return false }
            if !confirmWithTimeout(
                callback: callback, host: host, port: port,
                fingerprint: canonical.fingerprint)
            {
                return false
            }
            if learnOnTrust {
                try KnownHostsFile.learnFile(
                    path: path, host: host, port: port, key: canonical)
            }
            return true
        case .changed(let line):
            throw RemoteClientError.hostKeyChanged(
                fingerprint: canonical.fingerprint, line: line)
        }
    }
}

extension KnownHostsVerifier {
    /// Invokes the unknown-host callback under `promptTimeout`. A timed-out
    /// prompt returns false without learning the key.
    fileprivate func confirmWithTimeout(
        callback: HostKeyCallback, host: String, port: UInt16, fingerprint: String
    ) -> Bool {
        let components = promptTimeout.components
        let seconds =
            Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000.0
        if seconds <= 0 {
            return callback.confirmUnknownHost(host: host, port: port, fingerprint: fingerprint)
        }
        final class ResultBox: @unchecked Sendable {
            var accepted = false
        }
        let box = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.accepted = callback.confirmUnknownHost(
                host: host, port: port, fingerprint: fingerprint)
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + seconds) == .success else {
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

    public func verify(host: String, port: UInt16, key: RemoteHostKey) throws -> Bool {
        key.fingerprint == fingerprint
    }
}
