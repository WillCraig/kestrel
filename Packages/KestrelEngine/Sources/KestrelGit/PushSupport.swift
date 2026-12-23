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
    objects: inout [String]
) throws {
    var seen = Set(objects)
    for tip in tips {
        var current = tip
        var tagDepth = 0
        while true {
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
                        repo: repository, treeId: current, seen: &seen, ordered: &objects)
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
    var objects = try collectPushObjects(repo: repository, tips: newTips, hide: hide)
    for tip in newTips {
        try collectTagChain(repo: repository, id: tip, ordered: &objects)
    }
    try augmentPushObjectsWithNonCommitTips(
        repository: repository, tips: newTips, objects: &objects)
    try options.cancel.check()
    let pack: [UInt8]
    if updates.contains(where: { $0.new != nil }) && !objects.isEmpty {
        options.emit("building pack")
        try options.cancel.check()
        pack = try buildPack(repo: repository, objects: objects)
    } else {
        pack = []
    }
    try options.cancel.check()
    return pack
}

// MARK: - Report-status decoding

/// Maps parsed report-status messages to per-ref outcomes using the shared
/// local/Rust parity rules.
func pushReportOutcomes(
    updates: [PushUpdate],
    messages: [String: String],
    parsedUnpackOk: Bool,
    packIsEmpty: Bool
) -> [PushRefOutcome] {
    updates.map { update in
        let accepted: Bool
        if let message = messages[update.dst] {
            accepted = message.isEmpty
        } else {
            accepted = parsedUnpackOk || packIsEmpty
        }
        let message = messages[update.dst]
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? messages["*unpack*"]
            .map(sanitizedPushReportMessage)
        return PushRefOutcome(
            refName: update.dst, accepted: accepted, message: message)
    }
}

private func isASCIIHexDigit(_ byte: UInt8) -> Bool {
    (byte >= 48 && byte <= 57)
        || (byte >= 65 && byte <= 70)
        || (byte >= 97 && byte <= 102)
}

private func looksLikePktLineStream(_ bytes: [UInt8]) -> Bool {
    guard bytes.count >= 4 else { return false }
    return bytes[0..<4].allSatisfy(isASCIIHexDigit)
}

/// Decodes either a pkt-line-framed report-status stream or a raw text
/// report into newline-separated report lines. Malformed framed streams fail
/// closed; raw text fallback preserves compatibility with simple fixtures.
private func decodePushReportText(
    _ bytes: [UInt8],
    cancel: CancelToken?
) throws -> String {
    try cancel?.check()
    if bytes.isEmpty { return "" }
    if !looksLikePktLineStream(bytes) {
        return String(decoding: bytes, as: UTF8.self)
    }
    var parser = PktLineParser(bytes)
    var text = ""
    var finished = false
    while !finished {
        try cancel?.check()
        if parser.remainingCount == 0 { break }
        let line = try parser.nextRequired()
        switch line {
        case .data(let payload):
            text += String(decoding: payload, as: UTF8.self)
        case .flush:
            finished = true
        case .delim, .responseEnd:
            throw GitError.object("unexpected pkt-line in receive-pack report-status")
        }
    }
    if parser.remainingCount != 0 {
        throw GitError.object("unexpected trailing bytes in receive-pack report-status")
    }
    return text
}

/// Parses a receive-pack response body into `(unpackOk, per-ref messages)`.
/// When `sideband` is true, outer sideband-64k/sideband pkt-lines are
/// demuxed: channel 1 carries the inner report-status pkt-line stream,
/// channel 2 carries progress lines, and channel 3 is a remote error.
func parseReceivePackReport(
    _ bytes: [UInt8],
    sideband: Bool,
    cancel: CancelToken? = nil,
    onProgress: ((String) -> Void)? = nil
) throws -> (unpackOk: Bool, messages: [String: String]) {
    try cancel?.check()
    guard bytes.count <= packMaxResponseBytes else {
        throw GitError.object(
            "receive-pack response size \(bytes.count) exceeds the supported limit of \(packMaxResponseBytes) bytes")
    }
    if !sideband {
        let text = try decodePushReportText(bytes, cancel: cancel)
        return parsePushReport(text)
    }

    var parser = PktLineParser(bytes)
    var reportBytes: [UInt8] = []
    var progressLineCount = 0
    var retainedProgressBytes = 0
    var finished = false
    while !finished {
        try cancel?.check()
        if parser.remainingCount == 0 { break }
        let line = try parser.nextRequired()
        switch line {
        case .flush:
            finished = true
        case .delim, .responseEnd:
            throw GitError.object("unexpected pkt-line in receive-pack sideband response")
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
    if parser.remainingCount != 0 {
        throw GitError.object("unexpected trailing bytes after receive-pack sideband flush")
    }
    let reportText = try decodePushReportText(reportBytes, cancel: cancel)
    if reportText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw GitError.object("push failed: server returned no report-status")
    }
    return parsePushReport(reportText)
}
