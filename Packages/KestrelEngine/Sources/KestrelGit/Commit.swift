// Commit creation, amend, message cleanup and commit decoding.
// Ported from core/crates/git/src/commit.rs.
import Foundation

public let defaultCommitTemplateText: String = """
    # Kestrel commit message
    #
    # First line: short summary of the change.
    # Blank line, then optional body: why the change was made, and
    # anything a reviewer needs that the diff does not show.
    #
    # Lines starting with # are comments and are removed before
    # committing. Git hooks are not run by Kestrel on iPadOS.

    """

public func defaultCommitTemplate() -> String {
    defaultCommitTemplateText
}

/// Cleans an editor-supplied commit message like git's default cleanup:
/// drop `#` comment lines, trim trailing whitespace per line, collapse
/// blank runs, and trim leading/trailing blank lines.
public func cleanCommitMessage(_ raw: String) -> String {
    var out: [String] = []
    var pendingBlank = false
    for rawLine in raw.components(separatedBy: "\n") {
        var line = rawLine
        if line.hasSuffix("\r") { line.removeLast() }
        if line.hasPrefix("#") { continue }
        line = trimEndWhitespace(line)
        if line.isEmpty {
            if !out.isEmpty { pendingBlank = true }
            continue
        }
        if pendingBlank {
            out.append("")
            pendingBlank = false
        }
        out.append(line)
    }
    if out.isEmpty { return "" }
    return out.joined(separator: "\n") + "\n"
}

func trimEndWhitespace(_ text: String) -> String {
    var scalars = text.unicodeScalars
    while let last = scalars.last, last.properties.isWhitespace {
        scalars.removeLast()
    }
    return String(scalars)
}

func trimWhitespace(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
}

enum CommitRole {
    case author
    case committer

    var name: String {
        switch self {
        case .author: return "author"
        case .committer: return "committer"
        }
    }

    var configNameKey: String { "\(name).name" }
    var configEmailKey: String { "\(name).email" }
    var envNameKey: String {
        switch self {
        case .author: return "GIT_AUTHOR_NAME"
        case .committer: return "GIT_COMMITTER_NAME"
        }
    }
    var envEmailKey: String {
        switch self {
        case .author: return "GIT_AUTHOR_EMAIL"
        case .committer: return "GIT_COMMITTER_EMAIL"
        }
    }
}

struct OwnedSignature {
    var name: String
    var email: String
    var time: String
}

struct DecodedCommit {
    var oid: String
    var treeOid: String
    var parents: [String]
    var author: Identity
    var authorTime: String
    var committer: Identity
    var committerTime: String
    var message: String

    var details: CommitDetails {
        CommitDetails(
            oid: oid, treeOid: treeOid, parents: parents,
            author: author, authorTime: authorTime,
            committer: committer, committerTime: committerTime,
            message: message)
    }

    var committerTimeSeconds: Int64 {
        Int64(committerTime.split(whereSeparator: { $0 == " " || $0 == "\t" }).first ?? "") ?? 0
    }
}

func validateNameEmail(name: String, email: String, role: CommitRole) throws {
    func bad(_ field: String, _ value: String) -> GitError {
        .invalidIdentity("\(role.name) \(field) \"\(value)\" is invalid")
    }
    if trimWhitespace(name).isEmpty { throw bad("name", name) }
    if trimWhitespace(email).isEmpty { throw bad("email", email) }
    for value in [name, email] {
        for scalar in value.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar == "<" || scalar == ">"
                || scalar.value < 0x20
            {
                throw bad("field", value)
            }
        }
    }
}

func normalizeIdentity(_ id: Identity, role: CommitRole) throws -> (name: String, email: String) {
    let name = trimWhitespace(id.name)
    let email = trimWhitespace(id.email)
    try validateNameEmail(name: name, email: email, role: role)
    return (name, email)
}

func nowGitTimestamp(_ date: Date = Date()) -> String {
    let seconds = Int64(date.timeIntervalSince1970.rounded(.down))
    let offset = TimeZone.current.secondsFromGMT(for: date)
    let sign = offset >= 0 ? "+" : "-"
    let magnitude = abs(offset)
    let hours = magnitude / 3600
    let minutes = (magnitude % 3600) / 60
    return "\(seconds) \(sign)\(String(format: "%02d%02d", hours, minutes))"
}

func resolveCommitMessage(_ options: CommitOptions, fallback: String?) throws -> String {
    if let message = options.message {
        let trimmed = trimWhitespace(message)
        if trimmed.isEmpty { throw GitError.emptyCommitMessage }
        return trimmed + "\n"
    }
    if let template = options.template {
        let cleaned = cleanCommitMessage(template)
        if cleaned.isEmpty { throw GitError.emptyCommitMessage }
        return cleaned
    }
    if let old = fallback {
        let trimmed = trimWhitespace(old)
        if trimmed.isEmpty { throw GitError.emptyCommitMessage }
        return trimmed + "\n"
    }
    throw GitError.emptyCommitMessage
}

func isValidGitHeaderKey(_ key: String) -> Bool {
    !key.isEmpty
        && key.unicodeScalars.allSatisfy {
            $0.isASCII
                && (($0.value >= 48 && $0.value <= 57)
                    || ($0.value >= 65 && $0.value <= 90)
                    || ($0.value >= 97 && $0.value <= 122)
                    || $0 == "-")
        }
}

func parseGitSignature(_ value: String) -> (Identity, String)? {
    guard let open = value.firstIndex(of: "<"),
        let close = value[value.index(after: open)...].firstIndex(of: ">")
    else { return nil }
    let rawName = String(value[..<open])
    let email = String(value[value.index(after: open)..<close])
    for scalar in rawName.unicodeScalars {
        if scalar.value < 0x20 || scalar.value == 0x7F || scalar == "<" || scalar == ">" {
            return nil
        }
    }
    for scalar in email.unicodeScalars {
        if scalar.value < 0x20 || scalar.value == 0x7F
            || scalar == "<" || scalar == ">" || scalar == " "
        {
            return nil
        }
    }
    let name = trimEndWhitespace(rawName)
    guard !name.isEmpty, !email.isEmpty else { return nil }
    let rest = String(value[value.index(after: close)...])
    guard rest.first == " " else { return nil }
    let tokens = rest.split(whereSeparator: { $0 == " " || $0 == "\t" })
    guard tokens.count == 2 else { return nil }
    let timestamp = String(tokens[0])
    let timezone = String(tokens[1])
    guard !timestamp.isEmpty,
        timestamp.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 })
    else { return nil }
    let timezoneBytes = Array(timezone.utf8)
    guard timezoneBytes.count == 5,
        timezoneBytes[0] == 43 || timezoneBytes[0] == 45,
        timezoneBytes[1...4].allSatisfy({ $0 >= 48 && $0 <= 57 }),
        let hours = Int(String(decoding: timezoneBytes[1...2], as: UTF8.self)),
        let minutes = Int(String(decoding: timezoneBytes[3...4], as: UTF8.self)),
        hours <= 23, minutes <= 59
    else { return nil }
    return (Identity(name: name, email: email), "\(timestamp) \(timezone)")
}

func decodeCommit(oid: String, data: Data) throws -> DecodedCommit {
    let text = String(decoding: data, as: UTF8.self)
    guard let separator = text.range(of: "\n\n") else {
        throw GitError.object("commit \(oid) has malformed header: missing blank line")
    }
    let headerText = String(text[..<separator.lowerBound])
    let message = String(text[separator.upperBound...])
    guard !headerText.isEmpty else {
        throw GitError.object("commit \(oid) has an empty header")
    }
    let lines = headerText.components(separatedBy: "\n")
    guard let firstLine = lines.first, firstLine.hasPrefix("tree ") else {
        throw GitError.object(
            "commit \(oid) has malformed header: first line must be a tree header")
    }

    var treeOid: String?
    var parents: [String] = []
    var author: (identity: Identity, time: String)?
    var committer: (identity: Identity, time: String)?
    var previousKey: String?

    for (index, rawLine) in lines.enumerated() {
        if rawLine.hasPrefix(" ") {
            guard index > 0, let previousKey else {
                throw GitError.object("commit \(oid) has a continuation line without a header")
            }
            guard !["tree", "parent", "author", "committer", "encoding"].contains(previousKey)
            else {
                throw GitError.object(
                    "commit \(oid) has an unexpected continuation line after \(previousKey)")
            }
            continue
        }
        guard let space = rawLine.firstIndex(of: " "), space > rawLine.startIndex else {
            throw GitError.object("commit \(oid) has a malformed header line")
        }
        let key = String(rawLine[..<space])
        let value = String(rawLine[rawLine.index(after: space)...])
        guard isValidGitHeaderKey(key), !value.isEmpty else {
            throw GitError.object("commit \(oid) has a malformed header field \(key)")
        }
        previousKey = key
        switch key {
        case "tree":
            guard treeOid == nil else {
                throw GitError.object("commit \(oid) has duplicate tree headers")
            }
            guard GitHash.isHexOid(value), !GitHash.isZeroId(value) else {
                throw GitError.object("commit \(oid) has an invalid tree object id \"\(value)\"")
            }
            treeOid = value.lowercased()
        case "parent":
            guard GitHash.isHexOid(value), !GitHash.isZeroId(value) else {
                throw GitError.object("commit \(oid) has an invalid parent object id \"\(value)\"")
            }
            parents.append(value.lowercased())
        case "author":
            guard author == nil else {
                throw GitError.object("commit \(oid) has duplicate author headers")
            }
            guard let parsed = parseGitSignature(value) else {
                throw GitError.object("commit \(oid) has a malformed author identity")
            }
            author = parsed
        case "committer":
            guard committer == nil else {
                throw GitError.object("commit \(oid) has duplicate committer headers")
            }
            guard let parsed = parseGitSignature(value) else {
                throw GitError.object("commit \(oid) has a malformed committer identity")
            }
            committer = parsed
        default:
            // Preserve valid optional headers (encoding, gpgsig, mergetag,
            // and any syntactically valid extension headers).
            break
        }
    }
    guard let treeOid else {
        throw GitError.object("commit \(oid) has no tree")
    }
    guard let author else {
        throw GitError.object("commit \(oid) is missing an author identity")
    }
    guard let committer else {
        throw GitError.object("commit \(oid) is missing a committer identity")
    }
    return DecodedCommit(
        oid: oid, treeOid: treeOid, parents: parents,
        author: author.identity, authorTime: author.time,
        committer: committer.identity, committerTime: committer.time,
        message: message)
}

// MARK: - Repository commit API

extension Repository {
    public func commit(_ options: CommitOptions = CommitOptions()) throws -> String {
        _ = try requireWorktree()
        let message = try resolveCommitMessage(options, fallback: nil)
        let author = try resolveConfigOrOverride(options.author, role: .author)
        let committer = try resolveConfigOrOverride(options.committer, role: .committer)

        let state = try loadIndexState()
        let tree = try writeIndexTree(state)

        var parents: [String] = []
        var headTree: String? = nil
        if let head = try headCommitOid() {
            let details = try commitInfo(head)
            parents = [head]
            headTree = details.treeOid
        }
        let empty: Bool
        if let headTree {
            empty = tree == headTree
        } else {
            empty = tree == GitHash.emptyTreeHex
        }
        if empty && !options.allowEmpty {
            throw GitError.nothingToCommit
        }

        var body = "tree \(tree)\n"
        for parent in parents { body += "parent \(parent)\n" }
        body += "author \(author.name) <\(author.email)> \(author.time)\n"
        body += "committer \(committer.name) <\(committer.email)> \(committer.time)\n"
        body += "\n"
        body += message

        let oid: String
        do {
            oid = try objectStore.writeCommit(Data(body.utf8))
        } catch {
            throw GitError.object("creating commit: \(error)")
        }
        try updateHeadRef(to: oid, reflogMessage: "commit: \(firstLineOfMessage(message))")
        return oid
    }

    public func amend(_ options: CommitOptions = CommitOptions()) throws -> String {
        _ = try requireWorktree()
        guard let old = try headCommit() else {
            throw GitError.noHeadCommit
        }
        let message = try resolveCommitMessage(options, fallback: old.message)

        let author: OwnedSignature
        if let override = options.author {
            let normalized = try normalizeIdentity(override, role: .author)
            author = OwnedSignature(
                name: normalized.name, email: normalized.email, time: old.authorTime)
        } else {
            author = OwnedSignature(
                name: old.author.name, email: old.author.email, time: old.authorTime)
        }
        let committer = try resolveConfigOrOverride(options.committer, role: .committer)

        let state = try loadIndexState()
        let tree = try writeIndexTree(state)
        let parents = old.parents

        var body = "tree \(tree)\n"
        for parent in parents { body += "parent \(parent)\n" }
        body += "author \(author.name) <\(author.email)> \(author.time)\n"
        body += "committer \(committer.name) <\(committer.email)> \(committer.time)\n"
        body += "\n"
        body += message

        let oid: String
        do {
            oid = try objectStore.writeCommit(Data(body.utf8))
        } catch {
            throw GitError.object("writing amended commit: \(error)")
        }
        try updateHeadRef(to: oid, reflogMessage: "commit (amend): \(firstLineOfMessage(message))")
        return oid
    }

    public func headCommit() throws -> CommitDetails? {
        guard let oid = try? headCommitOid() else { return nil }
        return try commitInfo(oid)
    }

    public func commitInfo(_ oid: String) throws -> CommitDetails {
        guard GitHash.isHexOid(oid) else {
            throw GitError.object("invalid object id \"\(oid)\"")
        }
        let object: GitObject
        do {
            object = try objectStore.readObject(oid)
        } catch {
            throw GitError.object("commit \(oid): \(error)")
        }
        guard object.type == "commit" else {
            throw GitError.object("object \(oid) is a \(object.type), not a commit")
        }
        return try decodeCommit(oid: oid, data: object.data).details
    }

    private func resolveConfigOrOverride(_ override: Identity?, role: CommitRole) throws
        -> OwnedSignature
    {
        if let id = override {
            let normalized = try normalizeIdentity(id, role: role)
            return OwnedSignature(
                name: normalized.name, email: normalized.email, time: nowGitTimestamp())
        }
        let values = configValues()
        let env = ProcessInfo.processInfo.environment
        let name =
            env[role.envNameKey]
            ?? values[role.configNameKey]
            ?? values["user.name"]
        let email =
            env[role.envEmailKey]
            ?? values[role.configEmailKey]
            ?? values["user.email"]
        guard let name, !name.isEmpty, let email, !email.isEmpty else {
            throw GitError.missingIdentity(role.name)
        }
        try validateNameEmail(name: name, email: email, role: role)
        return OwnedSignature(name: name, email: email, time: nowGitTimestamp())
    }

    private func firstLineOfMessage(_ message: String) -> String {
        for line in message.components(separatedBy: "\n") where !line.isEmpty {
            return line
        }
        return ""
    }

    /// Writes the tree objects for the index state and returns the root
    /// tree id. Intent-to-add entries contribute an empty blob; sparse
    /// directory cones are skipped; unmerged entries are an error.
    /// Paths and names are handled as raw bytes so non-UTF-8 names and
    /// gitlinks (mode 160000) are preserved exactly in tree objects.
    func writeIndexTree(_ state: GitIndex) throws -> String {
        final class Node {
            var files: [(nameBytes: [UInt8], mode: UInt32, oid: String)] = []
            var dirs: [[UInt8]: Node] = [:]
        }
        let emptyBlob = try writeBlob([])

        func insert(
            _ node: Node,
            parts: [[UInt8]],
            mode: UInt32,
            oid: String,
            pathBytes: [UInt8]
        ) throws {
            guard let first = parts.first else {
                throw GitError.object("invalid index path \(displayPath(pathBytes))")
            }
            if parts.count == 1 {
                if node.files.contains(where: { $0.nameBytes == first }) {
                    throw GitError.object(
                        "duplicate index entry for \(displayPath(pathBytes))")
                }
                node.files.append((first, mode, oid))
                return
            }
            let child: Node
            if let existing = node.dirs[first] {
                child = existing
            } else {
                child = Node()
                node.dirs[first] = child
            }
            try insert(
                child, parts: Array(parts.dropFirst()),
                mode: mode, oid: oid, pathBytes: pathBytes)
        }

        func writeNode(_ node: Node) throws -> String {
            var entries: [(sortKey: [UInt8], mode: UInt32, nameBytes: [UInt8], oid: String)] = []
            for file in node.files {
                entries.append((file.nameBytes, file.mode, file.nameBytes, file.oid))
            }
            for (nameBytes, child) in node.dirs {
                let oid = try writeNode(child)
                var sortKey = nameBytes
                sortKey.append(UInt8(ascii: "/"))
                entries.append((sortKey, 0o40000, nameBytes, oid))
            }
            entries.sort { lexicographicallyPrecedesBytes($0.sortKey, $1.sortKey) }
            var data = Data()
            for entry in entries {
                data.append(Data("\(String(entry.mode, radix: 8)) ".utf8))
                data.append(Data(entry.nameBytes))
                data.append(0)
                guard let oidData = GitHash.hexToData(entry.oid) else {
                    throw GitError.object("invalid entry oid \(entry.oid)")
                }
                data.append(oidData)
            }
            do {
                return try objectStore.writeTree(data)
            } catch {
                throw GitError.object("writing tree: \(error)")
            }
        }

        let root = Node()
        for entry in state.entries {
            if entry.stage != 0 {
                throw GitError.unmergedEntries(displayPath(entry.pathBytes))
            }
            let kind = entry.mode & 0o170000
            if kind == 0o040000 { continue }
            let oid = entry.intentToAdd ? emptyBlob : entry.oidHex
            let parts = splitPathComponentsBytes(entry.pathBytes)
            if parts.isEmpty
                || parts.contains(where: { part in
                    part.isEmpty || part == [UInt8(ascii: ".")]
                        || (part.count == 2 && part[0] == UInt8(ascii: ".")
                            && part[1] == UInt8(ascii: "."))
                })
            {
                throw GitError.object("invalid index path \(displayPath(entry.pathBytes))")
            }
            try insert(root, parts: parts, mode: entry.mode, oid: oid, pathBytes: entry.pathBytes)
        }
        return try writeNode(root)
    }
}
