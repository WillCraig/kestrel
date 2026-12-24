// Shared push validation, pack preparation and receive-pack report parsing.
//
// Extracted from LocalRemoteTransport so the local filesystem transport and
// the smart-HTTP transport enforce identical client-side fail-closed rules,
// pack closure and report-status outcome semantics.
import Foundation

// MARK: - Push report text sanitation

func sanitizedPushReportMessage(_ raw: String) -> String {
    let collapsed = raw
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return collapsed.isEmpty ? "rejected" : collapsed
}

// MARK: - Client-side push validation

func pushStrictCommit(repository: Repository, oid: String) -> Bool {
    guard let object = try? repository.objectStore.readObject(oid) else { return false }
    guard object.type == "commit" else { return false }
    return (try? repository.commitInfo(oid)) != nil
}

func pushPeelToCommit(repository: Repository, oid: String) -> String? {
    var current = oid
    var tagDepth = 0
    while true {
        guard let object = try? repository.objectStore.readObject(current) else { return nil }
        if object.type == "commit" {
            return (try? repository.commitInfo(current)) != nil ? current : nil
        }
        if object.type == "tag" {
            tagDepth += 1
            if tagDepth > 16 { return nil }
            guard let next = try? parseTagTargetOid(tagOid: current, data: object.data) else {
                return nil
            }
            current = next
            continue
        }
        return nil
    }
}

func pushCommitIsAncestor(
    repository: Repository,
    ancestor: String,
    descendant: String
) -> Bool {
    if ancestor == descendant { return true }
    var visited = Set<String>()
    var stack = [descendant]
    while let current = stack.popLast() {
        if !visited.insert(current).inserted { continue }
        if current == ancestor { return true }
        guard let details = try? repository.commitInfo(current) else { return false }
        for parent in details.parents where !visited.contains(parent) {
            stack.append(parent)
        }
    }
    return false
}

/// Fail-closed push validation: refs/heads/* must point at a valid commit
/// object; unforced updates to existing refs must be strict commit/fast-forward
/// ancestry. Non-branch refs (tags/notes/custom) may point at any valid object,
/// but moving an existing one unforced still requires commit ancestry unless
/// forced; deletions are allowed (the server capability check is separate).
func pushRejectionMessage(
    repository: Repository,
    update: PushUpdate,
    zero: String
) -> String? {
    guard let new = update.new else { return nil }
    let isBranch = update.dst.hasPrefix("refs/heads/")
    guard let object = try? repository.objectStore.readObject(new) else {
        return isBranch ? "not a commit" : "invalid object"
    }
    if isBranch {
        guard object.type == "commit", (try? repository.commitInfo(new)) != nil else {
            return "not a commit"
        }
        if update.force || update.old == zero || new == update.old { return nil }
        guard pushStrictCommit(repository: repository, oid: update.old) else {
            return "non-fast-forward"
        }
        return pushCommitIsAncestor(
            repository: repository, ancestor: update.old, descendant: new)
            ? nil : "non-fast-forward"
    }
    guard object.type == "commit" || object.type == "tree"
        || object.type == "blob" || object.type == "tag"
    else {
        return "invalid object"
    }
    if update.force || update.old == zero || new == update.old { return nil }
    guard let oldCommit = pushPeelToCommit(repository: repository, oid: update.old),
          let newCommit = pushPeelToCommit(repository: repository, oid: new)
    else {
        return "non-fast-forward"
    }
    return pushCommitIsAncestor(
        repository: repository, ancestor: oldCommit, descendant: newCommit)
        ? nil : "non-fast-forward"
}

// MARK: - Push object closure / pack

/// Adds non-commit tip targets (annotated tag chains, blobs, trees) that the
/// commit-only helper does not include. Commit targets are already covered
/// by collectPushObjects.
func augmentPushObjectsWithNonCommitTips(
    repository: Repository,
    tips: [String],
    objects: inout [String],
    cancel: CancelToken? = nil
) throws {
    try cancel?.check()
    var seen = Set(objects)
    for tip in tips {
        try cancel?.check()
        var current = tip
        var tagDepth = 0
        while true {
            try cancel?.check()
            guard let object = try? repository.objectStore.readObject(current) else { break }
            if object.type == "tag" {
                tagDepth += 1
                if tagDepth > 16 { break }
                if let next = try? parseTagTargetOid(tagOid: current, data: object.data) {
                    current = next
                    continue
                }
                break
            }
            if object.type == "tree" {
                if !seen.contains(current) {
                    try collectTree(
                        repo: repository, treeId: current, seen: &seen, ordered: &objects,
                        cancel: cancel)
                }
            } else if object.type == "blob" {
                if seen.insert(current).inserted { objects.append(current) }
            }
            break
        }
    }
}

/// Collects objects reachable from accepted update tips excluding already
/// advertised remote tips, augments tag/blob/tree tips and builds a pack
/// (non-thin, no deltas). Emits the shared `counting objects` /
/// `building pack` progress phases and honours cancellation between phases.
func preparePushPack(
    repository: Repository,
    updates: [PushUpdate],
    advertisedValues: [String],
    zero: String,
    options: RemoteOptions
) throws -> [UInt8] {
    var newTips: [String] = []
    var hide = advertisedValues
    for update in updates {
        if let new = update.new {
            newTips.append(new)
            if update.old != zero { hide.append(update.old) }
        }
    }
    try options.cancel.check()
    options.emit("counting objects")
    try options.cancel.check()
    var objects = try collectPushObjects(
        repo: repository, tips: newTips, hide: hide, cancel: options.cancel)
    for tip in newTips {
        try collectTagChain(
            repo: repository, id: tip, ordered: &objects, cancel: options.cancel)
    }
    try augmentPushObjectsWithNonCommitTips(
        repository: repository, tips: newTips, objects: &objects, cancel: options.cancel)
    try options.cancel.check()
    let pack: [UInt8]
    if updates.contains(where: { $0.new != nil }) && !objects.isEmpty {
        options.emit("building pack")
        try options.cancel.check()
        pack = try buildPack(repo: repository, objects: objects, cancel: options.cancel)
    } else {
        pack = []
    }
    try options.cancel.check()
    return pack
}

// MARK: - Report-status decoding

enum PushReportRefStatus: Equatable, Sendable {
    case ok
    case ng(String)
}

struct ParsedPushReport: Equatable, Sendable {
    var unpackOk: Bool
    var unpackMessage: String?
    var statuses: [String: PushReportRefStatus]
}

/// Maps a strictly parsed report-status to per-ref outcomes. Every pushed
/// command must have exactly one explicit ok/ng entry and no unexpected refs
/// are allowed; unpack failure makes every ok entry fail closed as well.
func pushReportOutcomes(
    updates: [PushUpdate],
    report: ParsedPushReport
) throws -> [PushRefOutcome] {
    let expected = Set(updates.map { $0.dst })
    guard expected.count == updates.count else {
        throw GitError.object("push failed: duplicate destination in report validation")
    }
    for name in report.statuses.keys.sorted() where !expected.contains(name) {
        throw GitError.object(
            "push failed: unexpected report-status for ref \"\(name)\"")
    }
    return try updates.map { update in
        guard let status = report.statuses[update.dst] else {
            throw GitError.object(
                "push failed: missing report-status for \(update.dst)")
        }
        switch status {
        case .ok:
            let accepted = report.unpackOk
            let message: String?
            if accepted {
                message = nil
            } else {
                message = sanitizedPushReportMessage(
                    report.unpackMessage ?? "unpack failed")
            }
            return PushRefOutcome(
                refName: update.dst, accepted: accepted, message: message)
        case .ng(let reason):
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawMessage = trimmed.isEmpty
                ? (report.unpackMessage ?? "rejected")
                : reason
            return PushRefOutcome(
                refName: update.dst,
                accepted: false,
                message: sanitizedPushReportMessage(rawMessage))
        }
    }
}

/// Decodes a strictly pkt-line-framed report-status stream. Every packet must
/// be a single status line and the stream must terminate with a flush-pkt.
/// Raw-text fallback, trailing bytes and truncated (unflushed) streams fail
/// closed.
private func decodePushReportLines(
    _ bytes: [UInt8],
    cancel: CancelToken?
) throws -> [String] {
    try cancel?.check()
    guard !bytes.isEmpty else {
        throw GitError.object(
            "push failed: server returned no report-status (empty response)")
    }
    var parser = PktLineParser(bytes)
    var lines: [String] = []
    var sawFlush = false
    while !sawFlush {
        try cancel?.check()
        if parser.remainingCount == 0 { break }
        let line = try parser.nextRequired()
        switch line {
        case .data(let payload):
            var text = String(decoding: payload, as: UTF8.self)
            if text.hasSuffix("\n") {
                text.removeLast()
                if text.hasSuffix("\r") { text.removeLast() }
            }
            guard !text.contains("\n"), !text.contains("\r") else {
                throw GitError.object(
                    "malformed report-status packet containing multiple lines")
            }
            lines.append(text)
        case .flush:
            sawFlush = true
        case .delim, .responseEnd:
            throw GitError.object(
                "unexpected pkt-line in receive-pack report-status")
        }
    }
    guard sawFlush else {
        throw GitError.object(
            "truncated receive-pack report-status: missing flush-pkt")
    }
    if parser.remainingCount != 0 {
        throw GitError.object(
            "unexpected trailing bytes in receive-pack report-status")
    }
    return lines
}

/// Parses report-status lines strictly: an `unpack` line must come first and
/// appear exactly once, followed by only well-formed ok/ng lines with no
/// duplicate ref statuses. Callers additionally validate that statuses match
/// the exact pushed command set.
func parsePushReportLines(_ lines: [String]) throws -> ParsedPushReport {
    guard !lines.isEmpty else {
        throw GitError.object(
            "malformed report-status: missing unpack line")
    }
    var unpackSeen = false
    var unpackOk = false
    var unpackMessage: String?
    var statuses: [String: PushReportRefStatus] = [:]
    for (index, line) in lines.enumerated() {
        if line == "unpack ok" {
            guard !unpackSeen else {
                throw GitError.object(
                    "malformed report-status: duplicate unpack line")
            }
            guard index == 0 else {
                throw GitError.object(
                    "malformed report-status: unpack line must be first")
            }
            unpackSeen = true
            unpackOk = true
            continue
        }
        if line.hasPrefix("unpack ") {
            guard !unpackSeen else {
                throw GitError.object(
                    "malformed report-status: duplicate unpack line")
            }
            guard index == 0 else {
                throw GitError.object(
                    "malformed report-status: unpack line must be first")
            }
            let message = String(line.dropFirst("unpack ".count))
            unpackSeen = true
            unpackOk = false
            unpackMessage = message.isEmpty ? "unpack failed" : message
            continue
        }
        guard unpackSeen else {
            throw GitError.object(
                "malformed report-status: missing unpack line")
        }
        if line.hasPrefix("ok ") {
            let name = String(line.dropFirst(3))
            guard Repository.isValidRefFullName(name) else {
                throw GitError.object(
                    "malformed report-status: invalid ok ref name")
            }
            guard statuses[name] == nil else {
                throw GitError.object(
                    "malformed report-status: duplicate status for \(name)")
            }
            statuses[name] = .ok
            continue
        }
        if line.hasPrefix("ng ") {
            let rest = String(line.dropFirst(3))
            let name: String
            let reason: String
            if let space = rest.firstIndex(of: " ") {
                name = String(rest[..<space])
                reason = String(rest[rest.index(after: space)...])
            } else {
                name = rest
                reason = ""
            }
            guard Repository.isValidRefFullName(name) else {
                throw GitError.object(
                    "malformed report-status: invalid ng ref name")
            }
            guard statuses[name] == nil else {
                throw GitError.object(
                    "malformed report-status: duplicate status for \(name)")
            }
            statuses[name] = .ng(reason)
            continue
        }
        throw GitError.object(
            "malformed report-status line: \(line)")
    }
    guard unpackSeen else {
        throw GitError.object(
            "malformed report-status: missing unpack line")
    }
    return ParsedPushReport(
        unpackOk: unpackOk,
        unpackMessage: unpackMessage,
        statuses: statuses)
}

/// Parses a receive-pack response body into a typed report-status and verifies
/// complete pkt-line framing (including terminating flush-pkts) on both the
/// outer sideband stream and the inner channel-1 report stream.
func parseReceivePackReport(
    _ bytes: [UInt8],
    sideband: Bool,
    cancel: CancelToken? = nil,
    onProgress: ((String) -> Void)? = nil
) throws -> ParsedPushReport {
    try cancel?.check()
    guard bytes.count <= packMaxResponseBytes else {
        throw GitError.object(
            "receive-pack response size \(bytes.count) exceeds the supported limit of \(packMaxResponseBytes) bytes")
    }
    if !sideband {
        let lines = try decodePushReportLines(bytes, cancel: cancel)
        return try parsePushReportLines(lines)
    }

    var parser = PktLineParser(bytes)
    var reportBytes: [UInt8] = []
    var progressLineCount = 0
    var retainedProgressBytes = 0
    var sawFlush = false
    while !sawFlush {
        try cancel?.check()
        if parser.remainingCount == 0 { break }
        let line = try parser.nextRequired()
        switch line {
        case .flush:
            sawFlush = true
        case .delim, .responseEnd:
            throw GitError.object(
                "unexpected pkt-line in receive-pack sideband response")
        case .data(let payload):
            guard let band = payload.first, band == 1 || band == 2 || band == 3 else {
                throw GitError.object("malformed receive-pack sideband packet")
            }
            let body = Array(payload.dropFirst())
            switch band {
            case 1:
                guard reportBytes.count <= packMaxResponseBytes,
                      body.count <= packMaxResponseBytes - reportBytes.count else {
                    throw GitError.object(
                        "receive-pack report-status size exceeds the supported limit of \(packMaxResponseBytes) bytes")
                }
                reportBytes.append(contentsOf: body)
            case 2:
                let text = String(decoding: body, as: UTF8.self)
                let lines = text
                    .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                for progressLine in lines {
                    guard progressLineCount < uploadPackMaxProgressLines else {
                        throw GitError.object(
                            "receive-pack progress line count exceeds limit of \(uploadPackMaxProgressLines)")
                    }
                    let byteCount = progressLine.utf8.count
                    guard retainedProgressBytes <= uploadPackMaxRetainedLineBytes,
                          byteCount <= uploadPackMaxRetainedLineBytes - retainedProgressBytes else {
                        throw GitError.object(
                            "receive-pack retained progress bytes exceed limit of \(uploadPackMaxRetainedLineBytes)")
                    }
                    retainedProgressBytes += byteCount
                    progressLineCount += 1
                    try cancel?.check()
                    onProgress?(progressLine)
                }
            case 3:
                let message = String(decoding: body, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw GitError.object(
                    "remote error: \(message.isEmpty ? "receive-pack failed" : message)")
            default:
                break
            }
        }
    }
    guard sawFlush else {
        throw GitError.object(
            "truncated receive-pack sideband response: missing flush-pkt")
    }
    if parser.remainingCount != 0 {
        throw GitError.object(
            "unexpected trailing bytes after receive-pack sideband flush")
    }
    let reportLines = try decodePushReportLines(reportBytes, cancel: cancel)
    return try parsePushReportLines(reportLines)
}
