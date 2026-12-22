// Small remote-shell quoting helpers used by the upload helper. Mirrors the
// pure helpers in core/crates/remote/src/client/host.rs.
import Foundation

/// Single-quotes `s` for a POSIX shell; embedded single quotes become `'\''`.
func sshShellQuote(_ s: String) -> String {
    if s.isEmpty { return "''" }
    var out = "'"
    for character in s {
        if character == "'" {
            out += "'\\''"
        } else {
            out.append(character)
        }
    }
    out.append("'")
    return out
}

/// Parent directory of a `/`-separated remote path.
func sshRemoteParentDir(_ path: String) -> String {
    guard let index = path.lastIndex(of: "/") else { return "." }
    if index == path.startIndex { return "/" }
    return String(path[..<index])
}
