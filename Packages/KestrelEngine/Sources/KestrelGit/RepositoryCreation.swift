import Darwin
// Repository creation (init), config writing and clone.
//
// Pure Swift like the rest of KestrelGit: no process spawning. Clone uses the
// existing transport seam (local/file://, smart HTTP(S), SSH with its
// fail-closed host-key policy) through `Repository.fetch`, then creates the
// remote-tracking default branch locally and checks it out with the existing
// conflict-aware checkout path.
import Foundation

// MARK: - Config writer

/// Errors from repository config validation/writes.
public enum GitConfigError: Error, Equatable, LocalizedError, CustomStringConvertible, Sendable {
    case invalid(String)

    public var description: String {
        switch self {
        case .invalid(let message): return message
        }
    }

    public var errorDescription: String? { description }
}

/// Validates a section/key token: ASCII alnum plus `-` (and `.` for section
/// names), non-empty and bounded.
private func isValidConfigToken(_ token: String, allowDot: Bool) -> Bool {
    guard !token.isEmpty, token.count <= 128 else { return false }
    for scalar in token.unicodeScalars {
        let value = scalar.value
        let alpha = (value >= 65 && value <= 90) || (value >= 97 && value <= 122)
        let digit = value >= 48 && value <= 57
        let dash = value == 45
        let dot = allowDot && value == 46
        if !(alpha || digit || dash || dot) { return false }
    }
    return true
}

/// Formats a config value for `.git/config`, quoting when needed so a value
/// can never inject a new section/key/line.
func formatGitConfigValue(_ raw: String) -> String {
    var needsQuotes = raw.isEmpty
    if !needsQuotes {
        if raw.first == " " || raw.last == " " || raw.first == "\t" || raw.last == "\t" {
            needsQuotes = true
        }
        for scalar in raw.unicodeScalars {
            let value = scalar.value
            if value < 0x20 || value == 0x7f || scalar == "\"" || scalar == "\\"
                || scalar == "#" || scalar == ";"
            {
                needsQuotes = true
                break
            }
        }
    }
    guard needsQuotes else { return raw }
    var out = "\""
    for scalar in raw.unicodeScalars {
        switch scalar {
        case "\\": out += "\\\\"
        case "\"": out += "\\\""
        case "\n": out += "\\n"
        case "\t": out += "\\t"
        case "\u{08}": out += "\\b"
        default:
            if scalar.value < 0x20 || scalar.value == 0x7f {
                out += " "
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
    }
    out += "\""
    return out
}

private func formatConfigHeader(section: String, subsection: String?) -> String {
    if let subsection, !subsection.isEmpty {
        var escaped = ""
        for scalar in subsection.unicodeScalars {
            switch scalar {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            case "\t": escaped += "\\t"
            case "\u{08}": escaped += "\\b"
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return "[\(section.lowercased()) \"\(escaped)\"]"
    }
    return "[\(section.lowercased())]"
}

private struct ConfigLineSection: Equatable {
    var name: String
    var subsection: String?
}

private func parseConfigHeaderLine(_ line: String) -> ConfigLineSection? {
    var trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.hasSuffix("\r") { trimmed.removeLast() }
    guard trimmed.hasPrefix("[") else { return nil }
    if let close = trimmed.firstIndex(of: "]") {
        let after = trimmed[trimmed.index(after: close)...]
            .trimmingCharacters(in: .whitespaces)
        if !after.isEmpty, !after.hasPrefix("#"), !after.hasPrefix(";") { return nil }
        let inside = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        if let quote = inside.firstIndex(of: "\"") {
            let name = String(inside[..<quote])
                .trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty else { return nil }
            var subsection = ""
            var escaped = false
            var index = inside.index(after: quote)
            var closed = false
            while index < inside.endIndex {
                let ch = inside[index]
                if escaped {
                    switch ch {
                    case "n": subsection += "\n"
                    case "t": subsection += "\t"
                    case "b": subsection += "\u{08}"
                    default: subsection.append(ch)
                    }
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    closed = true
                    let rest = inside[inside.index(after: index)...]
                        .trimmingCharacters(in: .whitespaces)
                    if !rest.isEmpty { return nil }
                    break
                } else {
                    subsection.append(ch)
                }
                index = inside.index(after: index)
            }
            guard closed else { return nil }
            return ConfigLineSection(name: name, subsection: subsection)
        }
        let name = inside.trimmingCharacters(in: .whitespaces).lowercased()
        guard !name.isEmpty, !name.contains("\"") else { return nil }
        return ConfigLineSection(name: name, subsection: nil)
    }
    return nil
}

/// Line-preserving edit of `.git/config` text: updates/inserts/removes one
/// key in the matching section while preserving comments, ordering and
/// unrelated sections. Duplicate matching keys are collapsed to one value.
func editGitConfigText(
    _ text: String,
    section: String,
    subsection: String?,
    key: String,
    value: String?
) -> String {
    let targetSection = section.lowercased()
    let normalizedSubsection = (subsection?.isEmpty ?? true) ? nil : subsection
    let targetKey = key.lowercased()

    var lines = text.components(separatedBy: "\n")
    if lines.last == "" { lines.removeLast() }

    var current: ConfigLineSection? = nil
    var matchingKeyIndices: [Int] = []
    var sectionRange: Range<Int>? = nil

    for (index, line) in lines.enumerated() {
        if let header = parseConfigHeaderLine(line) {
            if let range = sectionRange, range.upperBound == index {
                // closed by next header below
                _ = range
            }
            if current == ConfigLineSection(name: targetSection, subsection: normalizedSubsection),
                sectionRange == nil
            {
                sectionRange = index..<index
            }
            current = header
            if var range = sectionRange, range.upperBound == index {
                range = range.lowerBound..<index
                sectionRange = range
            }
            continue
        }
        guard let current,
            current == ConfigLineSection(name: targetSection, subsection: normalizedSubsection)
        else { continue }
        if sectionRange == nil {
            sectionRange = index..<(index + 1)
        } else {
            sectionRange = sectionRange!.lowerBound..<(index + 1)
        }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }
        let keyPart: String
        if let equal = trimmed.firstIndex(of: "=") {
            keyPart = String(trimmed[..<equal]).trimmingCharacters(in: .whitespaces)
        } else {
            keyPart = trimmed
        }
        if keyPart.lowercased() == targetKey {
            matchingKeyIndices.append(index)
        }
    }
    if let current, current == ConfigLineSection(name: targetSection, subsection: normalizedSubsection),
        sectionRange == nil
    {
        sectionRange = lines.count..<lines.count
    }

    let formattedLine: String? = value.map {
        "\t\(targetKey) = \(formatGitConfigValue($0))"
    }

    if !matchingKeyIndices.isEmpty {
        if let formattedLine {
            lines[matchingKeyIndices[0]] = formattedLine
        }
        for index in matchingKeyIndices.dropFirst().reversed() {
            lines.remove(at: index)
        }
        if value == nil {
            lines.remove(at: matchingKeyIndices[0])
        }
    } else if let formattedLine {
        if let range = sectionRange {
            // Insert after the last non-blank line in the section, preserving
            // trailing comments/blank lines before the next section.
            var insertAt = range.upperBound
            while insertAt > range.lowerBound + 1 {
                let previous = lines[insertAt - 1].trimmingCharacters(in: .whitespaces)
                if previous.isEmpty { insertAt -= 1 } else { break }
            }
            lines.insert(formattedLine, at: insertAt)
        } else {
            if !lines.isEmpty && lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == false {
                lines.append("")
            }
            lines.append(formatConfigHeader(section: section, subsection: normalizedSubsection))
            lines.append(formattedLine)
        }
    }

    if lines.isEmpty { return "" }
    return lines.joined(separator: "\n") + "\n"
}

extension Repository {
    /// Updates (or removes when `value == nil`) one key in `.git/config`.
    /// Preserves comments and unrelated entries, refuses symlinked or
    /// non-regular config files, and writes atomically under `config.lock`.
    public func setConfigValue(
        section: String,
        subsection: String? = nil,
        key: String,
        value: String?
    ) throws {
        guard isValidConfigToken(section, allowDot: true) else {
            throw GitConfigError.invalid("Invalid git config section name \"\(section)\"")
        }
        guard isValidConfigToken(key, allowDot: false) else {
            throw GitConfigError.invalid("Invalid git config key name \"\(key)\"")
        }
        if let subsection {
            guard !subsection.isEmpty, subsection.count <= 512,
                !subsection.unicodeScalars.contains(where: { $0.value == 0 || $0.value == 10 || $0.value == 13 })
            else {
                throw GitConfigError.invalid("Invalid git config subsection \"\(subsection)\"")
            }
        }
        if let value {
            guard !value.unicodeScalars.contains(where: { $0.value == 0 || $0.value == 10 || $0.value == 13 }) else {
                throw GitConfigError.invalid("Git config value cannot contain line breaks or NUL bytes")
            }
        }
        let configURL = commonDir.appendingPathComponent("config")
        let rel = "config"
        do {
            try refuseSymlinkedParentPath(workDir: commonDir.path, rel: rel)
        } catch {
            throw GitConfigError.invalid("Refusing to write config through a non-normal path: \(error)")
        }
        if let st = lstatPath(configURL.path) {
            let kind = st.mode & 0o170000
            if kind == 0o120000 {
                throw GitConfigError.invalid("Refusing to write symlinked git config")
            }
            if kind != 0o100000 {
                throw GitConfigError.invalid("Refusing to replace non-regular git config")
            }
        }
        let lockPath = configURL.path + ".lock"
        let fd: Int32
        switch openExclusiveLock(path: lockPath) {
        case .success(let opened):
            fd = opened
        case .failure(.exists):
            throw GitConfigError.invalid("Cannot lock git config: config.lock is held")
        case .failure(.failed(let code)):
            throw GitConfigError.invalid("Cannot lock git config: \(errnoString(code))")
        }
        defer {
            close(fd)
            clearLockOwnerPid(configURL.path)
            _ = Darwin.unlink(lockPath)
        }
        let existing: String
        if lstatPath(configURL.path) != nil {
            let data: Data
            do {
                data = try Data(contentsOf: configURL)
            } catch {
                throw GitConfigError.invalid("Cannot read git config: \(error)")
            }
            existing = String(decoding: data, as: UTF8.self)
        } else {
            existing = ""
        }
        let updated = editGitConfigText(
            existing,
            section: section,
            subsection: subsection,
            key: key,
            value: value)
        do {
            try writeAtomic(configURL.path, data: Data(updated.utf8))
        } catch {
            throw GitConfigError.invalid("Cannot write git config: \(error)")
        }
    }

    /// Sets `remote.<name>.url` in the repository config.
    public func setRemoteURL(_ name: String = "origin", url: String) throws {
        guard isValidRemoteName(name) else {
            throw GitConfigError.invalid("Invalid remote name \"\(name)\"")
        }
        if let error = remoteURLValidationError(url) {
            throw GitConfigError.invalid(error)
        }
        try setConfigValue(section: "remote", subsection: name, key: "url", value: url)
    }

    /// Reads `remote.<name>.url`, or nil when unset.
    public func remoteURL(named name: String = "origin") -> String? {
        let url = configValues()["remote.\(name).url"]
        return (url?.isEmpty ?? true) ? nil : url
    }

    /// Saves `user.name` and `user.email` in the repository config.
    public func setIdentity(_ identity: Identity) throws {
        let name = identity.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = identity.email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw GitError.invalidIdentity("user.name is empty")
        }
        guard !email.isEmpty else {
            throw GitError.invalidIdentity("user.email is empty")
        }
        for value in [name, email] {
            for scalar in value.unicodeScalars {
                if scalar == "<" || scalar == ">" || scalar.value < 0x20 || scalar.value == 0x7f {
                    throw GitError.invalidIdentity("Identity fields cannot contain angle brackets or control characters")
                }
            }
        }
        guard email.contains("@"), !email.contains(" "), !email.contains("\t") else {
            throw GitError.invalidIdentity("user.email \"\(email)\" is not a valid email address")
        }
        try setConfigValue(section: "user", key: "name", value: name)
        try setConfigValue(section: "user", key: "email", value: email)
    }

    public func setIdentity(name: String, email: String) throws {
        try setIdentity(Identity(name: name, email: email))
    }
}

// MARK: - Remote URL validation

func isValidRemoteName(_ name: String) -> Bool {
    guard !name.isEmpty, name.count <= 256 else { return false }
    for scalar in name.unicodeScalars {
        if scalar.value < 0x20 || scalar.value == 0x7f || scalar == " " || scalar == "/"
            || scalar == "\\" || scalar == "\"" || scalar == "'" || scalar == ":"
            || scalar == ";" || scalar == "#"
        {
            return false
        }
    }
    return name != "." && name != ".."
}

/// Validates a git remote URL before saving it. Returns a user-facing error
/// string, or nil when the URL is supported by Kestrel's transports.
public func remoteURLValidationError(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "Remote URL cannot be empty." }
    guard trimmed == raw else {
        return "Remote URL cannot start or end with whitespace."
    }
    for scalar in raw.unicodeScalars {
        if scalar.value == 0 || scalar.value == 10 || scalar.value == 13 {
            return "Remote URL cannot contain line breaks or NUL bytes."
        }
    }
    if let schemeRange = raw.range(of: "://") {
        let scheme = raw[..<schemeRange.lowerBound].lowercased()
        guard ["http", "https", "ssh", "file"].contains(scheme) else {
            return "Remote URL scheme \"\(scheme)://\" is not supported. Use HTTPS, SSH, file://, or a local path."
        }
        if scheme != "file" && raw.unicodeScalars.contains(where: { $0.properties.isWhitespace }) {
            return "Remote URL cannot contain spaces."
        }
        guard let components = URLComponents(string: raw) else {
            return "Remote URL is not a valid URL."
        }
        if components.query != nil || components.fragment != nil {
            return "Remote URL cannot contain a query or fragment."
        }
        if components.password != nil {
            return "Remove the password from the URL and save HTTPS credentials in Credentials & SSH Keys."
        }
        if scheme == "file" {
            guard components.host == nil || components.host!.isEmpty
                || components.host!.lowercased() == "localhost"
            else {
                return "file:// remote URL must refer to the local host."
            }
            guard components.path.hasPrefix("/"), !components.path.isEmpty else {
                return "file:// remote URL must contain an absolute path."
            }
            return nil
        }
        guard let host = components.host, !host.isEmpty else {
            return "\(scheme.uppercased()) remote URL needs a host name."
        }
        if scheme == "ssh", components.path.isEmpty || components.path == "/" {
            guard !raw.contains(":") || raw.hasSuffix(":") == false else { return nil }
            return "SSH remote URL needs a repository path."
        }
        return nil
    }
    // scp-like syntax `user@host:path` is SSH.
    if transportForUrl(raw) == .ssh {
        guard let target = parseSshUrl(raw), !target.host.isEmpty, !target.path.isEmpty else {
            return "SSH remote address must look like user@host:path."
        }
        return nil
    }
    // Local filesystem path (absolute, relative or ~).
    if raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) {
        return "Local repository path cannot contain control characters."
    }
    return nil
}

// MARK: - Repository init

public struct InitOptions: Equatable, Sendable {
    public var initialBranch: String
    public var identity: Identity?
    public var bare: Bool

    public init(initialBranch: String = "main", identity: Identity? = nil, bare: Bool = false) {
        self.initialBranch = initialBranch
        self.identity = identity
        self.bare = bare
    }
}

extension Repository {
    /// Creates a new repository at `path` (folder + `.git`, or bare git dir).
    public static func initRepository(
        at path: String,
        options: InitOptions = InitOptions(),
        remoteTransport: GitRemoteTransport? = nil
    ) throws -> Repository {
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GitError.invalidPath("repository path is empty")
        }
        guard isValidBranchName(options.initialBranch),
            isValidRefFullName("refs/heads/\(options.initialBranch)")
        else {
            throw GitError.invalidRefName("\"\(options.initialBranch)\" is not a valid branch name")
        }
        let rootURL = URL(fileURLWithPath: path).standardizedFileURL
        let rootPath = rootURL.path
        if let st = lstatPath(rootPath) {
            let kind = st.mode & 0o170000
            if kind == 0o120000 {
                throw GitError.open("refusing to initialize a repository at symlinked path \(rootPath)")
            }
            if kind != 0o040000 {
                throw GitError.open("\(rootPath) exists and is not a directory")
            }
        } else {
            do {
                try createDirectoryAll(rootPath)
            } catch {
                throw GitError.io("cannot create repository directory \(rootPath): \(error)")
            }
        }
        let gitDirURL = options.bare ? rootURL : rootURL.appendingPathComponent(".git", isDirectory: true)
        let gitDirPath = gitDirURL.path
        let alreadyInitialized =
            options.bare
            ? (lstatPath(gitDirPath + "/HEAD") != nil
                || lstatPath(gitDirPath + "/objects") != nil)
            : lstatPath(gitDirPath) != nil
        if alreadyInitialized {
            throw GitError.open("a Git repository already exists at \(gitDirPath)")
        }
        do {
            try createDirectoryAll(gitDirPath)
            for sub in [
                "objects/info", "objects/pack", "refs/heads", "refs/tags", "refs/remotes",
            ] {
                try createDirectoryAll(gitDirPath + "/" + sub)
            }
            var config = """
                [core]
                \trepositoryformatversion = 0
                \tfilemode = true
                \tbare = \(options.bare ? "true" : "false")
                \tlogallrefupdates = true

                """
            if let identity = options.identity {
                let name = identity.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let email = identity.email.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, !email.isEmpty else {
                    throw GitError.invalidIdentity("user.name and user.email cannot be empty")
                }
                config += "[user]\n\tname = \(formatGitConfigValue(name))\n\temail = \(formatGitConfigValue(email))\n"
            }
            try writeAtomic(gitDirPath + "/config", data: Data(config.utf8))
            let head = "ref: refs/heads/\(options.initialBranch)\n"
            try writeAtomic(gitDirPath + "/HEAD", data: Data(head.utf8))
        } catch {
            // Roll back a partially-created .git directory.
            if let error = error as? GitError { throw error }
            try? FileManager.default.removeItem(atPath: gitDirPath)
            throw GitError.io("cannot initialize repository at \(rootPath): \(error)")
        }
        return try open(
            rootPath,
            remoteTransport: remoteTransport ?? UnavailableRemoteTransport())
    }
}

// MARK: - Clone

public struct CloneOptions: @unchecked Sendable {
    public var remoteName: String
    /// Explicit branch to check out; nil uses the remote's default branch.
    public var branch: String?
    public var identity: Identity?
    /// Branch name to leave HEAD on when cloning an empty remote.
    public var initialBranchIfEmpty: String
    public var remoteOptions: RemoteOptions
    public var remoteTransport: GitRemoteTransport?

    public init(
        remoteOptions: RemoteOptions,
        remoteName: String = "origin",
        branch: String? = nil,
        identity: Identity? = nil,
        initialBranchIfEmpty: String = "main",
        remoteTransport: GitRemoteTransport? = nil
    ) {
        self.remoteOptions = remoteOptions
        self.remoteName = remoteName
        self.branch = branch
        self.identity = identity
        self.initialBranchIfEmpty = initialBranchIfEmpty
        self.remoteTransport = remoteTransport
    }
}

public struct CloneOutcome: @unchecked Sendable {
    public var repository: Repository
    public var branch: String?
    public var headOid: String?
    public var fetchedRefs: [FetchedRefUpdate]

    public init(
        repository: Repository,
        branch: String?,
        headOid: String?,
        fetchedRefs: [FetchedRefUpdate]
    ) {
        self.repository = repository
        self.branch = branch
        self.headOid = headOid
        self.fetchedRefs = fetchedRefs
    }
}

extension Repository {
    /// Clones `url` into `destination` (which must not exist or be empty):
    /// creates the folder/.git, configures `origin`, fetches over the
    /// selected transport, then checks out the remote's default branch.
    public static func clone(
        from url: String,
        to destination: String,
        options: CloneOptions
    ) throws -> CloneOutcome {
        let cancel = options.remoteOptions.cancel
        try cancel.check()
        if let error = remoteURLValidationError(url) {
            throw GitError.clone(error)
        }
        guard isValidRemoteName(options.remoteName) else {
            throw GitError.clone("Invalid remote name \"\(options.remoteName)\"")
        }
        if let branch = options.branch {
            guard isValidBranchName(branch), isValidRefFullName("refs/heads/\(branch)") else {
                throw GitError.invalidRefName("\"\(branch)\" is not a valid branch name")
            }
        }
        let validationBranch = options.branch ?? options.initialBranchIfEmpty
        guard isValidBranchName(validationBranch),
            isValidRefFullName("refs/heads/\(validationBranch)")
        else {
            throw GitError.invalidRefName("\"\(validationBranch)\" is not a valid branch name")
        }
        guard !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GitError.clone("Clone destination is empty.")
        }
        let destURL = URL(fileURLWithPath: destination).standardizedFileURL
        let destPath = destURL.path
        var destinationExisted = false
        if let st = lstatPath(destPath) {
            let kind = st.mode & 0o170000
            if kind == 0o120000 {
                throw GitError.clone("Clone destination is a symlink.")
            }
            if kind != 0o040000 {
                throw GitError.clone("Clone destination exists and is not a folder.")
            }
            destinationExisted = true
            let contents: [String]
            do {
                contents = try FileManager.default.contentsOfDirectory(atPath: destPath)
            } catch {
                throw GitError.clone("Cannot read clone destination: \(error)")
            }
            guard contents.isEmpty else {
                throw GitError.clone("Clone destination folder is not empty.")
            }
        }

        let progress = options.remoteOptions
        progress.emit("clone: initializing")
        let transport = options.remoteTransport ?? RoutingRemoteTransport()
        var repository: Repository
        do {
            repository = try initRepository(
                at: destPath,
                options: InitOptions(
                    initialBranch: validationBranch,
                    identity: options.identity,
                    bare: false),
                remoteTransport: transport)
        } catch {
            throw GitError.clone("\(error)")
        }

        func cleanupFailedClone() {
            try? FileManager.default.removeItem(atPath: destPath + "/.git")
            if !destinationExisted {
                try? FileManager.default.removeItem(atPath: destPath)
            }
        }

        do {
            try repository.setRemoteURL(options.remoteName, url: url)
            try repository.setConfigValue(
                section: "remote",
                subsection: options.remoteName,
                key: "fetch",
                value: "+refs/heads/*:refs/remotes/\(options.remoteName)/*")
            try cancel.check()
            progress.emit("clone: fetching")
            let outcome = try repository.fetch(
                remote: .named(options.remoteName), options: options.remoteOptions)
            try cancel.check()

            let remotePrefix = "refs/remotes/\(options.remoteName)/"
            let remoteHeadRef = remotePrefix + "HEAD"
            var chosenBranch: String?
            if let requested = options.branch {
                guard repository.resolveRef(remotePrefix + requested) != nil else {
                    throw GitError.clone(
                        "Remote \"\(options.remoteName)\" has no branch \"\(requested)\".")
                }
                chosenBranch = requested
            } else {
                if let symbolic = repository.readSymbolicRefTarget(remoteHeadRef),
                    symbolic.hasPrefix(remotePrefix),
                    repository.resolveRef(symbolic) != nil
                {
                    let candidate = String(symbolic.dropFirst(remotePrefix.count))
                    if isValidBranchName(candidate) { chosenBranch = candidate }
                }
                if chosenBranch == nil {
                    let remoteRefs = repository.allRefNames(prefix: "refs/remotes/\(options.remoteName)")
                    let branches = remoteRefs.compactMap { full -> String? in
                        guard full.hasPrefix(remotePrefix) else { return nil }
                        let short = String(full.dropFirst(remotePrefix.count))
                        guard short != "HEAD", isValidBranchName(short) else { return nil }
                        return repository.resolveRef(full) != nil ? short : nil
                    }
                    if branches.contains("main") {
                        chosenBranch = "main"
                    } else if branches.contains("master") {
                        chosenBranch = "master"
                    } else {
                        chosenBranch = branches.sorted().first
                    }
                }
            }

            guard let branch = chosenBranch else {
                progress.emit("clone: done")
                return CloneOutcome(
                    repository: repository,
                    branch: nil,
                    headOid: nil,
                    fetchedRefs: outcome.refs)
            }

            progress.emit("clone: checkout")
            try cancel.check()
            let remoteRef = remotePrefix + branch
            guard let tip = repository.resolveRef(remoteRef) else {
                throw GitError.clone("Remote branch \"\(branch)\" was not fetched.")
            }
            // HEAD was initialized to the requested/fallback branch name. If
            // the chosen default branch has the same name, creating it would
            // make checkout see HEAD already at the tip and skip writing the
            // worktree, so point HEAD at a temporary unborn ref first.
            if repository.branchName == branch {
                let placeholder = "kestrel-clone-unborn-\(UUID().uuidString)"
                try repository.writeHeadFile(Array("ref: refs/heads/\(placeholder)\n".utf8))
            }
            _ = try repository.createBranch(branch, at: remoteRef)
            try repository.setConfigValue(
                section: "branch", subsection: branch, key: "remote", value: options.remoteName)
            try repository.setConfigValue(
                section: "branch", subsection: branch, key: "merge", value: "refs/heads/\(branch)")
            try cancel.check()
            try repository.checkoutBranch(branch)
            try cancel.check()
            progress.emit("clone: done")
            return CloneOutcome(
                repository: repository,
                branch: branch,
                headOid: tip,
                fetchedRefs: outcome.refs)
        } catch {
            cleanupFailedClone()
            if let gitError = error as? GitError { throw gitError }
            throw GitError.clone("\(error)")
        }
    }
}
