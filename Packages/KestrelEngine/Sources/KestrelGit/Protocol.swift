// Smart-protocol pkt-line/ref-advertisement and upload-pack response
// foundation for pure-Swift Git remote fetch. Ports the handshake and
// pack-receipt behavior Rust delegated to gix in
// core/crates/git/src/transport.rs without spawning processes.
import Foundation

// MARK: - pkt-line

public enum PktLine: Equatable, Sendable {
    case data([UInt8])
    case flush
    case delim
    case responseEnd

    public var text: String? {
        guard case .data(let bytes) = self else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
}

public let flushPktLine: [UInt8] = Array("0000".utf8)
public let delimPktLine: [UInt8] = Array("0001".utf8)
public let responseEndPktLine: [UInt8] = Array("0002".utf8)

private let pktLineMaxPayload = 65_516

private func pktLineLengthPrefix(_ length: Int) throws -> [UInt8] {
    guard length >= 4, length <= pktLineMaxPayload + 4 else {
        throw GitError.object("pkt-line length \(length) is out of range")
    }
    let digits: [UInt8] = Array("0123456789abcdef".utf8)
    return [
        digits[(length >> 12) & 0x0f],
        digits[(length >> 8) & 0x0f],
        digits[(length >> 4) & 0x0f],
        digits[length & 0x0f],
    ]
}

public func encodePktLine(_ payload: [UInt8]) throws -> [UInt8] {
    guard payload.count <= pktLineMaxPayload else {
        throw GitError.object("pkt-line payload of \(payload.count) bytes exceeds the 65516-byte limit")
    }
    var out = try pktLineLengthPrefix(payload.count + 4)
    out.append(contentsOf: payload)
    return out
}

public func encodePktLine(_ text: String) throws -> [UInt8] {
    try encodePktLine(Array(text.utf8))
}

/// Incremental pkt-line reader. `next()` returns `nil` when the buffered
/// bytes contain only an incomplete packet; `remainingBytes` exposes any
/// trailing raw bytes (for example a pack sent after a flush-pkt).
public struct PktLineParser: Sendable {
    public private(set) var buffer: [UInt8]
    public private(set) var offset: Int

    public init(_ bytes: [UInt8] = []) {
        self.buffer = bytes
        self.offset = 0
    }

    public mutating func append(_ bytes: [UInt8]) {
        buffer.append(contentsOf: bytes)
    }

    /// Appends a slice without first copying it into a temporary Array.
    public mutating func append(_ bytes: ArraySlice<UInt8>) {
        buffer.append(contentsOf: bytes)
    }

    /// Drops consumed bytes so streaming callers do not retain large
    /// already-decoded pkt-line prefixes. Remaining bytes (less than one
    /// pkt-line packet) are preserved.
    public mutating func compact() {
        guard offset > 0 else { return }
        if offset >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
        } else {
            buffer.removeFirst(offset)
        }
        offset = 0
    }

    public var consumedCount: Int { offset }

    public var remainingCount: Int {
        offset >= buffer.count ? 0 : buffer.count - offset
    }

    public var remainingBytes: [UInt8] {
        Array(remainingSlice)
    }

    public var remainingSlice: ArraySlice<UInt8> {
        offset >= buffer.count ? buffer[buffer.endIndex...] : buffer[offset...]
    }

    /// Checks a small prefix without copying the remaining buffer.
    public func remainingStartsWith(_ prefix: [UInt8]) -> Bool {
        let count = remainingCount
        guard prefix.count <= count else { return false }
        for index in 0..<prefix.count where buffer[offset + index] != prefix[index] {
            return false
        }
        return true
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 97...102: return byte - 87
        case 65...70: return byte - 55
        default: return nil
        }
    }

    public mutating func next() throws -> PktLine? {
        let available = buffer.count - offset
        if available == 0 { return nil }
        if available < 4 { return nil }
        var length = 0
        for index in 0..<4 {
            guard let nibble = Self.hexValue(buffer[offset + index]) else {
                throw GitError.object("malformed pkt-line length")
            }
            length = (length << 4) | Int(nibble)
        }
        switch length {
        case 0:
            offset += 4
            return .flush
        case 1:
            offset += 4
            return .delim
        case 2:
            offset += 4
            return .responseEnd
        case 3:
            throw GitError.object("malformed pkt-line: reserved length 0003")
        default:
            break
        }
        guard length <= pktLineMaxPayload + 4 else {
            throw GitError.object("pkt-line length \(length) exceeds the maximum")
        }
        if available < length { return nil }
        let payload = Array(buffer[(offset + 4)..<(offset + length)])
        offset += length
        return .data(payload)
    }

    public mutating func nextRequired() throws -> PktLine {
        guard let line = try next() else {
            throw GitError.object("truncated pkt-line stream")
        }
        return line
    }
}

// MARK: - Ref advertisement

public struct RefAdvertisement: Equatable, Sendable {
    public var service: String?
    public var refs: [String: String]
    public var headOid: String?
    public var capabilities: Set<String>
    public var symrefs: [String: String]
    public var peeledRefs: [String: String]

    public init(
        service: String? = nil,
        refs: [String: String] = [:],
        headOid: String? = nil,
        capabilities: Set<String> = [],
        symrefs: [String: String] = [:],
        peeledRefs: [String: String] = [:]
    ) {
        self.service = service
        self.refs = refs
        self.headOid = headOid
        self.capabilities = capabilities
        self.symrefs = symrefs
        self.peeledRefs = peeledRefs
    }
}

struct AdvertisementLimits: Equatable, Sendable {
    var maxRefs: Int
    var maxDerivedBytes: Int
    var maxCapabilities: Int
    var maxSymrefs: Int

    init(maxRefs: Int, maxDerivedBytes: Int, maxCapabilities: Int, maxSymrefs: Int) {
        self.maxRefs = maxRefs
        self.maxDerivedBytes = maxDerivedBytes
        self.maxCapabilities = maxCapabilities
        self.maxSymrefs = maxSymrefs
    }

    static let `default` = AdvertisementLimits(
        maxRefs: 100_000,
        maxDerivedBytes: 16 << 20,
        maxCapabilities: 1_024,
        maxSymrefs: 1_024)
}

let uploadPackMaxAcknowledgementLines = 4_096
let uploadPackMaxProgressLines = 4_096
let uploadPackMaxRetainedLineBytes = 1 << 20
private let uploadPackMagic: [UInt8] = Array("PACK".utf8)

private func parseAdvertisementLine(
    _ payload: [UInt8],
    firstLine: Bool,
    limits: AdvertisementLimits,
    into result: inout RefAdvertisement
) throws {
    var line = String(decoding: payload, as: UTF8.self)
    while line.hasSuffix("\n") || line.hasSuffix("\r") { line.removeLast() }
    if line.isEmpty { return }

    var core = line
    if firstLine {
        let parts = line.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false)
        core = String(parts[0])
        if parts.count == 2 {
            let capabilityText = String(parts[1])
            for token in capabilityText.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                let text = String(token)
                if result.capabilities.insert(text).inserted {
                    guard result.capabilities.count <= limits.maxCapabilities else {
                        throw GitError.object(
                            "ref advertisement capability count exceeds limit of \(limits.maxCapabilities)")
                    }
                }
                if text.hasPrefix("symref=") {
                    let mapping = String(text.dropFirst("symref=".count))
                    guard let colon = mapping.firstIndex(of: ":") else {
                        throw GitError.invalidRefName("malformed symref capability \"\(text)\"")
                    }
                    let from = String(mapping[..<colon])
                    let to = String(mapping[mapping.index(after: colon)...])
                    guard (from == "HEAD" || Repository.isValidRefFullName(from)),
                          Repository.isValidRefFullName(to) else {
                        throw GitError.invalidRefName("invalid symref capability \"\(text)\"")
                    }
                    if result.symrefs[from] == nil {
                        guard result.symrefs.count < limits.maxSymrefs else {
                            throw GitError.object(
                                "ref advertisement symref count exceeds limit of \(limits.maxSymrefs)")
                        }
                    }
                    result.symrefs[from] = to
                }
            }
        }
    }

    let fields = core.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
    guard fields.count == 2 else {
        throw GitError.object("malformed ref advertisement line")
    }
    let oid = String(fields[0]).lowercased()
    let name = String(fields[1])
    guard GitHash.isHexOid(oid) else {
        throw GitError.object("malformed object id in ref advertisement: \(fields[0])")
    }
    if name == "capabilities^{}" && GitHash.isZeroId(oid) {
        return
    }
    if name.hasSuffix("^{}") {
        let peeled = String(name.dropLast(3))
        guard Repository.isValidRefFullName(peeled) else {
            throw GitError.invalidRefName("invalid advertised ref name \"\(peeled)\"")
        }
        guard !GitHash.isZeroId(oid) else {
            throw GitError.object("advertised peeled ref \(peeled) has zero object id")
        }
        if result.peeledRefs[peeled] != nil {
            throw GitError.object("duplicate advertised peeled ref \"\(name)\"")
        }
        guard result.peeledRefs.count < limits.maxRefs else {
            throw GitError.object(
                "ref advertisement peeled ref count exceeds limit of \(limits.maxRefs)")
        }
        result.peeledRefs[peeled] = oid
        return
    }
    if name == "HEAD" {
        if !GitHash.isZeroId(oid) {
            if result.headOid != nil {
                throw GitError.object("duplicate advertised HEAD")
            }
            result.headOid = oid
        }
        return
    }
    guard name.hasPrefix("refs/") else {
        throw GitError.object("malformed ref advertisement name \"\(name)\"")
    }
    guard Repository.isValidRefFullName(name) else {
        throw GitError.invalidRefName("invalid advertised ref name \"\(name)\"")
    }
    guard !GitHash.isZeroId(oid) else {
        throw GitError.object("advertised ref \(name) has zero object id")
    }
    if result.refs[name] != nil {
        throw GitError.object("duplicate advertised ref \"\(name)\"")
    }
    guard result.refs.count < limits.maxRefs else {
        throw GitError.object(
            "ref advertisement ref count exceeds limit of \(limits.maxRefs)")
    }
    result.refs[name] = oid
}

/// Incremental ref-advertisement decoder shared by streaming transports
/// (SSH channel events) and complete-buffer parsers. Feed raw bytes as they
/// arrive; `finished` becomes true once the terminating flush-pkt is seen.
struct AdvertisementStreamDecoder {
    private var parser = PktLineParser()
    private let limits: AdvertisementLimits
    private let maxBytes: Int
    private var result = RefAdvertisement()
    private var firstLine = true
    private var sawFlush = false
    private var derivedBytes = 0
    private var totalBytes = 0

    init(limits: AdvertisementLimits = .default, maxBytes: Int = packMaxResponseBytes) {
        self.limits = limits
        self.maxBytes = maxBytes
    }

    var finished: Bool { sawFlush }

    mutating func feed(_ bytes: [UInt8]) throws {
        guard !sawFlush else { return }
        guard !bytes.isEmpty else { return }
        guard totalBytes <= maxBytes, bytes.count <= maxBytes - totalBytes else {
            throw GitError.object(
                "ref advertisement size exceeds the supported limit of \(maxBytes) bytes")
        }
        totalBytes += bytes.count
        parser.append(bytes)
        while !sawFlush {
            guard let line = try parser.next() else { break }
            switch line {
            case .data(let payload):
                guard derivedBytes <= limits.maxDerivedBytes,
                      payload.count <= limits.maxDerivedBytes - derivedBytes else {
                    throw GitError.object(
                        "ref advertisement derived bytes exceed limit of \(limits.maxDerivedBytes)")
                }
                derivedBytes += payload.count
                try parseAdvertisementLine(
                    payload, firstLine: firstLine, limits: limits, into: &result)
                firstLine = false
            case .flush:
                sawFlush = true
            case .delim, .responseEnd:
                throw GitError.object("unexpected pkt-line in ref advertisement")
            }
        }
        parser.compact()
    }

    func finish() throws -> RefAdvertisement {
        guard sawFlush else {
            throw GitError.object("truncated ref advertisement: missing flush-pkt")
        }
        return result
    }
}

private func parseAdvertisementBody(
    _ parser: inout PktLineParser,
    limits: AdvertisementLimits
) throws -> RefAdvertisement {
    var result = RefAdvertisement()
    var firstLine = true
    var sawFlush = false
    var derivedBytes = 0
    while true {
        let line: PktLine
        do {
            line = try parser.nextRequired()
        } catch {
            throw error
        }
        switch line {
        case .data(let payload):
            guard derivedBytes <= limits.maxDerivedBytes,
                  payload.count <= limits.maxDerivedBytes - derivedBytes else {
                throw GitError.object(
                    "ref advertisement derived bytes exceed limit of \(limits.maxDerivedBytes)")
            }
            derivedBytes += payload.count
            try parseAdvertisementLine(
                payload, firstLine: firstLine, limits: limits, into: &result)
            firstLine = false
        case .flush:
            sawFlush = true
        case .delim, .responseEnd:
            throw GitError.object("unexpected pkt-line in ref advertisement")
        }
        if sawFlush { break }
    }
    return result
}

/// Parses a raw v0/v1 ref advertisement (pkt-line payloads terminated by
/// a flush-pkt), as emitted by `git-upload-pack --advertise-refs`.
public func parseRefAdvertisement(_ bytes: [UInt8]) throws -> RefAdvertisement {
    try parseRefAdvertisement(bytes, limits: .default)
}

func parseRefAdvertisement(
    _ bytes: [UInt8],
    limits: AdvertisementLimits
) throws -> RefAdvertisement {
    guard bytes.count <= packMaxResponseBytes else {
        throw GitError.object(
            "ref advertisement size \(bytes.count) exceeds the supported limit of \(packMaxResponseBytes) bytes")
    }
    var parser = PktLineParser(bytes)
    return try parseAdvertisementBody(&parser, limits: limits)
}

/// Parses a smart-HTTP discovery response: a `# service=<name>` pkt-line,
/// a flush-pkt, then the ref advertisement terminated by a flush-pkt.
public func parseSmartHTTPAdvertisement(
    _ bytes: [UInt8],
    expectedService: String
) throws -> RefAdvertisement {
    try parseSmartHTTPAdvertisement(
        bytes, expectedService: expectedService, limits: .default)
}

func parseSmartHTTPAdvertisement(
    _ bytes: [UInt8],
    expectedService: String,
    limits: AdvertisementLimits
) throws -> RefAdvertisement {
    guard bytes.count <= packMaxResponseBytes else {
        throw GitError.object(
            "smart HTTP response size \(bytes.count) exceeds the supported limit of \(packMaxResponseBytes) bytes")
    }
    var parser = PktLineParser(bytes)
    guard case .data(let headerPayload) = try parser.nextRequired() else {
        throw GitError.object("smart HTTP response is missing the service header")
    }
    var header = String(decoding: headerPayload, as: UTF8.self)
    while header.hasSuffix("\n") || header.hasSuffix("\r") { header.removeLast() }
    let prefix = "# service="
    guard header.hasPrefix(prefix) else {
        throw GitError.object("smart HTTP response is missing the service header")
    }
    let service = String(header.dropFirst(prefix.count))
    guard service == expectedService else {
        throw GitError.object("unexpected smart HTTP service \"\(service)\" (expected \(expectedService))")
    }
    guard try parser.nextRequired() == .flush else {
        throw GitError.object("smart HTTP service header is not followed by a flush-pkt")
    }
    var result = try parseAdvertisementBody(&parser, limits: limits)
    result.service = service
    return result
}

// MARK: - Fetch request

/// Builds the v0/v1 `git-upload-pack` request body used by smart HTTP
/// fetch: want lines (capabilities on the first), flush, haves, done.
public func buildUploadPackRequest(
    wants: [String],
    haves: [String] = [],
    advertisedCapabilities: Set<String>,
    includeProgress: Bool = true,
    done: Bool = true
) throws -> [UInt8] {
    var uniqueWants: [String] = []
    var seenWants = Set<String>()
    for want in wants {
        let normalized = want.lowercased()
        guard GitHash.isHexOid(normalized), !GitHash.isZeroId(normalized) else {
            throw GitError.object("invalid want object id: \(want)")
        }
        if seenWants.insert(normalized).inserted {
            uniqueWants.append(normalized)
        }
    }
    guard !uniqueWants.isEmpty else {
        throw GitError.object("fetch request requires at least one want")
    }

    var capabilities: [String] = []
    if advertisedCapabilities.contains("side-band-64k") {
        capabilities.append("side-band-64k")
    } else if advertisedCapabilities.contains("side-band") {
        capabilities.append("side-band")
    }
    if advertisedCapabilities.contains("thin-pack") {
        capabilities.append("thin-pack")
    }
    if advertisedCapabilities.contains("ofs-delta") {
        capabilities.append("ofs-delta")
    }
    if !includeProgress && advertisedCapabilities.contains("no-progress") {
        capabilities.append("no-progress")
    }

    var out: [UInt8] = []
    for (index, want) in uniqueWants.enumerated() {
        if index == 0 && !capabilities.isEmpty {
            out.append(contentsOf: try encodePktLine("want \(want) \(capabilities.joined(separator: " "))\n"))
        } else {
            out.append(contentsOf: try encodePktLine("want \(want)\n"))
        }
    }
    out.append(contentsOf: flushPktLine)

    var seenHaves = Set<String>()
    for have in haves {
        let normalized = have.lowercased()
        guard GitHash.isHexOid(normalized), !GitHash.isZeroId(normalized) else { continue }
        if seenHaves.insert(normalized).inserted {
            out.append(contentsOf: try encodePktLine("have \(normalized)\n"))
        }
    }
    if done {
        out.append(contentsOf: try encodePktLine("done\n"))
    }
    return out
}

// MARK: - Upload-pack response / sideband demux

public struct UploadPackResponse: Equatable, Sendable {
    public var pack: [UInt8]
    public var acknowledgements: [String]
    public var progress: [String]

    public init(pack: [UInt8], acknowledgements: [String] = [], progress: [String] = []) {
        self.pack = pack
        self.acknowledgements = acknowledgements
        self.progress = progress
    }
}

private func progressLines(from payload: [UInt8]) -> [String] {
    let text = String(decoding: payload, as: UTF8.self)
    return text
        .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
}

/// Incremental upload-pack response decoder shared by complete-buffer
/// (smart HTTP) and streaming (SSH channel) fetch paths. Supports
/// side-band/side-band-64k, raw packs after a NAK line, and direct raw pack
/// bodies, enforcing the same response/pack/retained-line caps either way.
struct UploadPackStreamDecoder {
    private enum Mode {
        case undecided
        case pktLine
        case rawPack
    }

    private let maxResponseBytes: Int
    private let maxPackBytes: Int
    private let maxAcknowledgementLines: Int
    private let maxProgressLines: Int
    private let maxRetainedLineBytes: Int
    private let cancel: CancelToken?
    private let onProgress: ((String) -> Void)?

    private var mode: Mode = .undecided
    private var prefix: [UInt8] = []
    private var parser = PktLineParser()
    private var pack: [UInt8] = []
    private var acknowledgements: [String] = []
    private var progress: [String] = []
    private var retainedMessageBytes = 0
    private var sawSideband = false
    private var sawNonSidebandFlush = false
    private var receivedResponseBytes = 0
    private(set) var finished = false

    init(
        maxResponseBytes: Int = packMaxResponseBytes,
        maxPackBytes: Int = packMaxPackBytes,
        maxAcknowledgementLines: Int = uploadPackMaxAcknowledgementLines,
        maxProgressLines: Int = uploadPackMaxProgressLines,
        maxRetainedLineBytes: Int = uploadPackMaxRetainedLineBytes,
        cancel: CancelToken? = nil,
        onProgress: ((String) -> Void)? = nil
    ) {
        self.maxResponseBytes = maxResponseBytes
        self.maxPackBytes = maxPackBytes
        self.maxAcknowledgementLines = maxAcknowledgementLines
        self.maxProgressLines = maxProgressLines
        self.maxRetainedLineBytes = maxRetainedLineBytes
        self.cancel = cancel
        self.onProgress = onProgress
    }

    mutating func feed(_ bytes: [UInt8]) throws {
        guard !finished else { return }
        guard !bytes.isEmpty else { return }
        try cancel?.check()
        guard receivedResponseBytes <= maxResponseBytes,
              bytes.count <= maxResponseBytes - receivedResponseBytes else {
            throw GitError.object(
                "upload-pack response size \(receivedResponseBytes + bytes.count) exceeds the supported limit of \(maxResponseBytes) bytes")
        }
        receivedResponseBytes += bytes.count
        switch mode {
        case .undecided:
            let need = 4 - prefix.count
            let take = min(need, bytes.count)
            prefix.append(contentsOf: bytes[0..<take])
            guard prefix.count == 4 else { return }
            if prefix == uploadPackMagic {
                mode = .rawPack
                let initial = prefix
                prefix = []
                try appendRawPack(initial)
                if take < bytes.count {
                    try appendRawPack(bytes[take...])
                }
            } else {
                mode = .pktLine
                parser.append(prefix)
                prefix = []
                if take < bytes.count {
                    parser.append(bytes[take...])
                }
                try drainPktLines()
                parser.compact()
            }
        case .rawPack:
            try appendRawPack(bytes)
        case .pktLine:
            parser.append(bytes)
            try drainPktLines()
            parser.compact()
        }
    }

    private mutating func appendRawPack(_ bytes: [UInt8]) throws {
        guard !bytes.isEmpty else { return }
        try appendRawPack(bytes[...])
    }

    private mutating func appendRawPack(_ bytes: ArraySlice<UInt8>) throws {
        guard !bytes.isEmpty else { return }
        guard pack.count <= maxPackBytes, bytes.count <= maxPackBytes - pack.count else {
            throw GitError.object(
                "packfile size exceeds the supported limit of \(maxPackBytes) bytes")
        }
        pack.append(contentsOf: bytes)
    }

    private mutating func drainPktLines() throws {
        while !finished {
            try cancel?.check()
            if sawNonSidebandFlush {
                let count = parser.remainingCount
                if count == 0 { break }
                let remaining = parser.remainingSlice
                let compareCount = min(count, uploadPackMagic.count)
                var matchesPrefix = true
                for index in 0..<compareCount
                where remaining[remaining.startIndex + index] != uploadPackMagic[index] {
                    matchesPrefix = false
                    break
                }
                if !matchesPrefix {
                    finished = true
                    break
                }
                if count < uploadPackMagic.count {
                    // A raw PACK split across the flush-pkt chunk boundary:
                    // wait for the rest of the magic before deciding.
                    break
                }
                sawNonSidebandFlush = false
                mode = .rawPack
                let tail = remaining
                parser = PktLineParser()
                try appendRawPack(tail)
                break
            }
            if parser.remainingCount == 0 { break }
            if !sawSideband && parser.remainingStartsWith(uploadPackMagic) {
                let remaining = parser.remainingSlice
                parser = PktLineParser()
                mode = .rawPack
                try appendRawPack(remaining)
                break
            }
            guard let line = try parser.next() else { break }
            switch line {
            case .flush:
                if sawSideband {
                    finished = true
                } else {
                    sawNonSidebandFlush = true
                }
            case .delim, .responseEnd:
                finished = true
            case .data(let payload):
                try consumePayload(payload)
            }
        }
    }

    private mutating func consumePayload(_ payload: [UInt8]) throws {
        if let band = payload.first, band == 1 || band == 2 || band == 3 {
            sawSideband = true
            let body = Array(payload.dropFirst())
            switch band {
            case 1:
                try appendRawPack(body)
            case 2:
                let lines = progressLines(from: body)
                guard progress.count <= maxProgressLines,
                      lines.count <= maxProgressLines - progress.count else {
                    throw GitError.object(
                        "upload-pack progress line count exceeds limit of \(maxProgressLines)")
                }
                guard retainedMessageBytes <= maxRetainedLineBytes else {
                    throw GitError.object(
                        "upload-pack retained acknowledgement/progress bytes exceed limit of \(maxRetainedLineBytes)")
                }
                let remainingBytes = maxRetainedLineBytes - retainedMessageBytes
                var addedBytes = 0
                for line in lines {
                    let byteCount = line.utf8.count
                    guard addedBytes <= remainingBytes,
                          byteCount <= remainingBytes - addedBytes else {
                        throw GitError.object(
                            "upload-pack retained acknowledgement/progress bytes exceed limit of \(maxRetainedLineBytes)")
                    }
                    addedBytes += byteCount
                }
                retainedMessageBytes += addedBytes
                progress.append(contentsOf: lines)
                for line in lines {
                    try cancel?.check()
                    onProgress?(line)
                }
            case 3:
                let text = String(decoding: body, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw GitError.object("remote error: \(text.isEmpty ? "upload-pack failed" : text)")
            default:
                break
            }
            return
        }
        let text = String(decoding: payload, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return }
        if text.hasPrefix("ERR ") {
            throw GitError.object("remote error: \(text.dropFirst(4))")
        }
        if text == "NAK" || text.hasPrefix("ACK ") || text.hasPrefix("shallow ")
            || text.hasPrefix("unshallow ") || text == "shallow" || text == "unshallow"
        {
            guard acknowledgements.count < maxAcknowledgementLines else {
                throw GitError.object(
                    "upload-pack acknowledgement line count exceeds limit of \(maxAcknowledgementLines)")
            }
            let byteCount = text.utf8.count
            guard retainedMessageBytes <= maxRetainedLineBytes,
                  byteCount <= maxRetainedLineBytes - retainedMessageBytes else {
                throw GitError.object(
                    "upload-pack retained acknowledgement/progress bytes exceed limit of \(maxRetainedLineBytes)")
            }
            retainedMessageBytes += byteCount
            acknowledgements.append(text)
        } else {
            throw GitError.object("unexpected upload-pack line: \(text)")
        }
    }

    mutating func finish() throws -> UploadPackResponse {
        try cancel?.check()
        if mode == .undecided {
            if !prefix.isEmpty {
                throw GitError.object("truncated pkt-line in upload-pack response")
            }
            mode = .pktLine
        }
        if mode == .pktLine && !finished {
            if parser.remainingCount > 0 {
                if sawNonSidebandFlush {
                    throw GitError.object(
                        "truncated raw pack after flush-pkt in upload-pack response")
                }
                throw GitError.object("truncated pkt-line in upload-pack response")
            }
            if sawSideband {
                throw GitError.object(
                    "truncated upload-pack sideband response: missing flush-pkt")
            }
            if sawNonSidebandFlush {
                finished = true
            }
        }
        guard !pack.isEmpty else {
            throw GitError.object("remote returned no pack")
        }
        return UploadPackResponse(
            pack: pack, acknowledgements: acknowledgements, progress: progress)
    }
}

/// Parses an upload-pack response into pack bytes, acknowledgement lines
/// and sideband progress messages. Supports side-band/side-band-64k,
/// raw-pack responses after a NAK line, and direct raw pack bodies.
public func parseUploadPackResponse(
    _ bytes: [UInt8],
    cancel: CancelToken? = nil,
    onProgress: ((String) -> Void)? = nil
) throws -> UploadPackResponse {
    try parseUploadPackResponse(
        bytes,
        maxResponseBytes: packMaxResponseBytes,
        maxPackBytes: packMaxPackBytes,
        cancel: cancel,
        onProgress: onProgress)
}

func parseUploadPackResponse(
    _ bytes: [UInt8],
    maxResponseBytes: Int,
    maxPackBytes: Int,
    maxAcknowledgementLines: Int = uploadPackMaxAcknowledgementLines,
    maxProgressLines: Int = uploadPackMaxProgressLines,
    maxRetainedLineBytes: Int = uploadPackMaxRetainedLineBytes,
    cancel: CancelToken? = nil,
    onProgress: ((String) -> Void)? = nil
) throws -> UploadPackResponse {
    try cancel?.check()
    guard bytes.count <= maxResponseBytes else {
        throw GitError.object(
            "upload-pack response size \(bytes.count) exceeds the supported limit of \(maxResponseBytes) bytes")
    }
    var decoder = UploadPackStreamDecoder(
        maxResponseBytes: maxResponseBytes,
        maxPackBytes: maxPackBytes,
        maxAcknowledgementLines: maxAcknowledgementLines,
        maxProgressLines: maxProgressLines,
        maxRetainedLineBytes: maxRetainedLineBytes,
        cancel: cancel,
        onProgress: onProgress)
    try decoder.feed(bytes)
    return try decoder.finish()
}
