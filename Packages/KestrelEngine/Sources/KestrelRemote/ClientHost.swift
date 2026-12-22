// Remote host detection and daemon-binary selection.
// Ported from core/crates/remote/src/client/host.rs.
import Foundation

/// Operating system of the remote host (only daemon-supported hosts).
public enum HostOs: String, Equatable, Hashable, Sendable {
    case linux
    case macos

    /// Lowercase name used in target triples and error messages.
    public var asStr: String { rawValue }
}

/// CPU architecture of the remote host.
public enum HostArch: String, Equatable, Hashable, Sendable {
    case x86_64
    case aarch64

    /// Lowercase name used in target triples and error messages.
    public var asStr: String { rawValue }
}

/// A detected remote host: OS + architecture.
public struct HostInfo: Equatable, Hashable, Sendable {
    public var os: HostOs
    public var arch: HostArch

    public init(os: HostOs, arch: HostArch) {
        self.os = os
        self.arch = arch
    }

    /// Parses the output of `uname -sm`, e.g. `"Linux x86_64\n"` or
    /// `"Darwin arm64\n"`.
    public static func parseUnameSm(_ output: String) throws -> HostInfo {
        let tokens = output.split(whereSeparator: { $0.isWhitespace })
        guard tokens.count >= 2 else {
            throw RemoteClientError.unsupportedHost("cannot parse uname output \"\(output)\"")
        }
        let os: HostOs
        switch tokens[0] {
        case "Linux": os = .linux
        case "Darwin": os = .macos
        case let other:
            throw RemoteClientError.unsupportedHost("OS \"\(other)\" (uname: \"\(output)\")")
        }
        let arch: HostArch
        switch tokens[1] {
        case "x86_64", "amd64": arch = .x86_64
        case "aarch64", "arm64": arch = .aarch64
        case let other:
            throw RemoteClientError.unsupportedHost(
                "architecture \"\(other)\" (uname: \"\(output)\")")
        }
        return HostInfo(os: os, arch: arch)
    }

    /// Rust target triple for this host, e.g. `"aarch64-apple-darwin"`.
    public var targetTriple: String {
        switch (os, arch) {
        case (.linux, .x86_64): return "x86_64-unknown-linux-gnu"
        case (.linux, .aarch64): return "aarch64-unknown-linux-gnu"
        case (.macos, .x86_64): return "x86_64-apple-darwin"
        case (.macos, .aarch64): return "aarch64-apple-darwin"
        }
    }
}

/// Parses `kestrel-remote --version` output (`"kestrel-remote 0.1.0\n"`).
/// Returns the version token, or `nil` if the output does not have the
/// expected shape.
public func parseDaemonVersion(_ output: String) -> String? {
    guard let firstRaw = output.split(separator: "\n", omittingEmptySubsequences: false).first
    else { return nil }
    var firstLine = String(firstRaw)
    if firstLine.hasSuffix("\r") { firstLine.removeLast() }
    let prefix = "kestrel-remote "
    guard firstLine.hasPrefix(prefix) else { return nil }
    let version = String(firstLine.dropFirst(prefix.count))
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if version.isEmpty || version.contains(where: { $0.isWhitespace }) {
        return nil
    }
    return version
}

/// Whether the daemon binary on the host must be (re)uploaded: it is
/// missing (`installed == nil`) or its version differs from `desired`.
public func needsUpgrade(installed: String?, desired: String) -> Bool {
    installed != desired
}

/// A `kestrel-remote` binary available for upload to a matching host.
public struct DaemonBinary: Equatable, Sendable {
    public var os: HostOs
    public var arch: HostArch
    public var version: String
    public var bytes: [UInt8]

    public init(os: HostOs, arch: HostArch, version: String, bytes: [UInt8]) {
        self.os = os
        self.arch = arch
        self.version = version
        self.bytes = bytes
    }
}

/// Picks the candidate binary matching `host` exactly (OS and arch).
public func selectDaemonBinary(
    host: HostInfo, candidates: [DaemonBinary]
) throws -> DaemonBinary {
    guard let match = candidates.first(where: { $0.os == host.os && $0.arch == host.arch })
    else {
        throw RemoteClientError.noMatchingDaemon(
            os: host.os.asStr, arch: host.arch.asStr)
    }
    return match
}

/// Single-quotes `s` for a POSIX shell. Embedded single quotes are emitted
/// as `'\''`.
public func shellQuote(_ s: String) -> String {
    if s.isEmpty { return "''" }
    var out = "'"
    for ch in s {
        if ch == "'" {
            out += "'\\''"
        } else {
            out.append(ch)
        }
    }
    out.append("'")
    return out
}

/// Parent directory of a `/`-separated remote path (`"/a/b/c"` -> `"/a/b"`,
/// `"c"` -> `"."`, `"/c"` -> `"/"`).
public func remoteParentDir(_ path: String) -> String {
    guard let slash = path.lastIndex(of: "/") else { return "." }
    if slash == path.startIndex { return "/" }
    return String(path[..<slash])
}
