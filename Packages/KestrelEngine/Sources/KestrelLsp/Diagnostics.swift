// Ported from core/crates/lsp/src/diagnostics.rs
// Diagnostics store: publishDiagnostics and pull reports mapped to buffer
// anchors that survive edits.
import Foundation
import KestrelBuffer
import KestrelRemoteProto

/// Maximum diagnostics retained for one document from a single
/// publish/pull.
public let MAX_DIAGNOSTICS_PER_DOCUMENT: Int = 10_000

/// Method name of the push notification this store consumes.
public let PUBLISH_DIAGNOSTICS_METHOD: String = "textDocument/publishDiagnostics"

/// Diagnostic severity, finer than the wire enum.
public enum Severity: Int, Equatable, Hashable, Comparable, Sendable {
    case error = 0
    case warning = 1
    case information = 2
    case hint = 3

    public static func < (lhs: Severity, rhs: Severity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Maps a wire severity (possibly absent) to the store's enum.
    public static func fromLsp(_ severity: DiagnosticSeverity?) -> Severity {
        guard let severity else { return .error }
        switch severity.rawValue {
        case 1: return .error
        case 2: return .warning
        case 3: return .information
        case 4: return .hint
        default: return .information
        }
    }

    /// The wire value for known severities.
    public func toLsp() -> DiagnosticSeverity {
        switch self {
        case .error: return .error
        case .warning: return .warning
        case .information: return .information
        case .hint: return .hint
        }
    }
}

/// Wire diagnostic severity. `lsp-types`' severity type accepts arbitrary
/// numeric values, so this is a non-failable wrapper.
public struct DiagnosticSeverity: Equatable, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let error = DiagnosticSeverity(rawValue: 1)
    public static let warning = DiagnosticSeverity(rawValue: 2)
    public static let information = DiagnosticSeverity(rawValue: 3)
    public static let hint = DiagnosticSeverity(rawValue: 4)
}

public enum NumberOrString: Equatable, Hashable, Sendable {
    case number(Int)
    case string(String)

    public init(json: LspJSON) throws {
        if let text = json.asString {
            self = .string(text)
        } else if let number = json.asInt {
            self = .number(number)
        } else {
            throw LSPModelError.message("NumberOrString: expected integer or string")
        }
    }

    public func toJSON() -> LspJSON {
        switch self {
        case .number(let number): return .int(Int64(number))
        case .string(let string): return .string(string)
        }
    }
}

/// One LSP diagnostic payload.
public struct Diagnostic: Equatable, Sendable {
    public var range: LspRange
    public var severity: DiagnosticSeverity?
    public var code: NumberOrString?
    public var source: String?
    public var message: String
    public var tags: [Int]?
    public var data: LspJSON?

    public init(
        range: LspRange,
        severity: DiagnosticSeverity? = nil,
        code: NumberOrString? = nil,
        source: String? = nil,
        message: String,
        tags: [Int]? = nil,
        data: LspJSON? = nil
    ) {
        self.range = range
        self.severity = severity
        self.code = code
        self.source = source
        self.message = message
        self.tags = tags
        self.data = data
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "Diagnostic")
        guard let rangeValue = json.value(forKey: "range") else {
            throw LSPModelError.message("Diagnostic: missing range")
        }
        self.range = try LspRange(json: rangeValue)
        self.message = try jsonRequiredString(json, "message", "Diagnostic")
        if let severityValue = json.value(forKey: "severity") {
            if severityValue.isNull {
                self.severity = nil
            } else if let raw = severityValue.asInt {
                self.severity = DiagnosticSeverity(rawValue: raw)
            } else {
                throw LSPModelError.message("Diagnostic.severity: expected integer")
            }
        } else {
            self.severity = nil
        }
        if let codeValue = json.value(forKey: "code") {
            if codeValue.isNull {
                self.code = nil
            } else {
                self.code = try NumberOrString(json: codeValue)
            }
        } else {
            self.code = nil
        }
        self.source = try jsonOptionalString(json, "source", "Diagnostic")
        if let tagsValue = json.value(forKey: "tags") {
            if tagsValue.isNull {
                self.tags = nil
            } else if let items = tagsValue.asArray {
                var tags: [Int] = []
                for item in items {
                    guard let number = item.asInt else {
                        throw LSPModelError.message("Diagnostic.tags: expected integers")
                    }
                    tags.append(number)
                }
                self.tags = tags
            } else {
                throw LSPModelError.message("Diagnostic.tags: expected array")
            }
        } else {
            self.tags = nil
        }
        if let dataValue = json.value(forKey: "data"), !dataValue.isNull {
            self.data = dataValue
        } else {
            self.data = nil
        }
    }

    public func toJSON() -> LspJSON {
        var members: [JSONMember] = [
            JSONMember(key: "range", value: range.toJSON()),
            JSONMember(key: "message", value: .string(message)),
        ]
        if let severity {
            members.append(JSONMember(key: "severity", value: .int(Int64(severity.rawValue))))
        }
        if let code {
            members.append(JSONMember(key: "code", value: code.toJSON()))
        }
        if let source {
            members.append(JSONMember(key: "source", value: .string(source)))
        }
        if let tags {
            members.append(JSONMember(key: "tags", value: .array(tags.map { .int(Int64($0)) })))
        }
        if let data {
            members.append(JSONMember(key: "data", value: data))
        }
        return .object(members)
    }
}

/// Per-file or per-project severity tallies.
public struct SeverityCounts: Equatable, Sendable {
    public var errors: UInt32
    public var warnings: UInt32
    public var informations: UInt32
    public var hints: UInt32

    public init(
        errors: UInt32 = 0, warnings: UInt32 = 0, informations: UInt32 = 0, hints: UInt32 = 0
    ) {
        self.errors = errors
        self.warnings = warnings
        self.informations = informations
        self.hints = hints
    }

    private static func satAdd(_ a: UInt32, _ b: UInt32) -> UInt32 {
        let (result, overflow) = a.addingReportingOverflow(b)
        return overflow ? UInt32.max : result
    }

    public func total() -> UInt32 {
        Self.satAdd(Self.satAdd(errors, warnings), Self.satAdd(informations, hints))
    }

    public var isEmpty: Bool { total() == 0 }

    public mutating func add(_ severity: Severity) {
        switch severity {
        case .error: errors = Self.satAdd(errors, 1)
        case .warning: warnings = Self.satAdd(warnings, 1)
        case .information: informations = Self.satAdd(informations, 1)
        case .hint: hints = Self.satAdd(hints, 1)
        }
    }

    public mutating func merge(_ other: SeverityCounts) {
        errors = Self.satAdd(errors, other.errors)
        warnings = Self.satAdd(warnings, other.warnings)
        informations = Self.satAdd(informations, other.informations)
        hints = Self.satAdd(hints, other.hints)
    }
}

/// One stored diagnostic: the server's payload plus anchored endpoints.
public struct StoredDiagnostic {
    public let diagnostic: Diagnostic
    public let start: Anchor
    public let end: Anchor

    public init(diagnostic: Diagnostic, start: Anchor, end: Anchor) {
        self.diagnostic = diagnostic
        self.start = start
        self.end = end
    }

    public func severity() -> Severity {
        Severity.fromLsp(diagnostic.severity)
    }

    public func rangeIn(_ buffer: Buffer) -> Range<Int> {
        let startOffset = start.resolve(buffer)
        let endOffset = end.resolve(buffer)
        return min(startOffset, endOffset)..<max(startOffset, endOffset)
    }

    public func pointsIn(_ buffer: Buffer) -> (Point, Point) {
        let range = rangeIn(buffer)
        return (buffer.charToPoint(range.lowerBound), buffer.charToPoint(range.upperBound))
    }
}

/// A stored diagnostic resolved against a live buffer.
public struct ResolvedDiagnostic: Equatable {
    public let diagnostic: Diagnostic
    public let range: Range<Int>
    public let severity: Severity

    public init(diagnostic: Diagnostic, range: Range<Int>, severity: Severity) {
        self.diagnostic = diagnostic
        self.range = range
        self.severity = severity
    }
}

/// Outcome of applying a publish or pull report.
public enum ApplyOutcome: Equatable {
    case applied(count: Int)
    case unchanged(count: Int)
    case stale(publishedVersion: Int, currentVersion: Int)
}

/// Why a notification could not be applied.
public enum DiagnosticsError: Error, Equatable, CustomStringConvertible {
    case invalidParams(String)

    public var description: String {
        switch self {
        case .invalidParams(let message):
            return "invalid \(PUBLISH_DIAGNOSTICS_METHOD) params: \(message)"
        }
    }
}

/// Wire `PublishDiagnosticsParams`.
public struct PublishDiagnosticsParams: Equatable, Sendable {
    public var uri: String
    public var version: Int?
    public var diagnostics: [Diagnostic]

    public init(uri: String, version: Int? = nil, diagnostics: [Diagnostic]) {
        self.uri = uri
        self.version = version
        self.diagnostics = diagnostics
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "PublishDiagnosticsParams")
        let uri = try jsonRequiredString(json, "uri", "PublishDiagnosticsParams")
        guard isValidLspUri(uri) else {
            throw LSPModelError.message("PublishDiagnosticsParams.uri: invalid URI")
        }
        self.uri = uri
        self.version = try jsonOptionalInt(json, "version", "PublishDiagnosticsParams")
        let rawDiagnostics = try jsonRequiredArray(json, "diagnostics", "PublishDiagnosticsParams")
        self.diagnostics = try rawDiagnostics.map { try Diagnostic(json: $0) }
    }
}

public struct FullDocumentDiagnosticReport: Equatable, Sendable {
    public var resultId: String?
    public var items: [Diagnostic]

    public init(resultId: String?, items: [Diagnostic]) {
        self.resultId = resultId
        self.items = items
    }
}

public struct UnchangedDocumentDiagnosticReport: Equatable, Sendable {
    public var resultId: String

    public init(resultId: String) {
        self.resultId = resultId
    }
}

public enum DocumentDiagnosticReportKind: Equatable, Sendable {
    case full(FullDocumentDiagnosticReport)
    case unchanged(UnchangedDocumentDiagnosticReport)

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "DocumentDiagnosticReportKind")
        let kind = try jsonRequiredString(json, "kind", "DocumentDiagnosticReportKind")
        switch kind {
        case "full":
            let resultId = try jsonOptionalString(json, "resultId", "FullDocumentDiagnosticReport")
            let rawItems = try jsonRequiredArray(json, "items", "FullDocumentDiagnosticReport")
            self = .full(
                FullDocumentDiagnosticReport(
                    resultId: resultId,
                    items: try rawItems.map { try Diagnostic(json: $0) }
                ))
        case "unchanged":
            let resultId = try jsonRequiredString(
                json, "resultId", "UnchangedDocumentDiagnosticReport")
            self = .unchanged(UnchangedDocumentDiagnosticReport(resultId: resultId))
        default:
            throw LSPModelError.message("DocumentDiagnosticReport: unknown kind `\(kind)`")
        }
    }
}

public struct DocumentDiagnosticReport: Equatable, Sendable {
    public var kind: DocumentDiagnosticReportKind
    public var relatedDocuments: [String: DocumentDiagnosticReportKind]?

    public init(
        kind: DocumentDiagnosticReportKind,
        relatedDocuments: [String: DocumentDiagnosticReportKind]? = nil
    ) {
        self.kind = kind
        self.relatedDocuments = relatedDocuments
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "DocumentDiagnosticReport")
        self.kind = try DocumentDiagnosticReportKind(json: json)
        if let rawRelated = json.value(forKey: "relatedDocuments"), !rawRelated.isNull {
            guard let object = rawRelated.asObject else {
                throw LSPModelError.message("relatedDocuments: expected object")
            }
            var related: [String: DocumentDiagnosticReportKind] = [:]
            for (uri, report) in object {
                related[uri] = try DocumentDiagnosticReportKind(json: report)
            }
            self.relatedDocuments = related
        } else {
            self.relatedDocuments = nil
        }
    }
}

private struct DocumentDiagnostics {
    var version: Int?
    var resultId: String?
    var diagnostics: [StoredDiagnostic] = []

    func counts() -> SeverityCounts {
        var counts = SeverityCounts()
        for diagnostic in diagnostics {
            counts.add(diagnostic.severity())
        }
        return counts
    }
}

/// The diagnostics store: per-document diagnostics keyed by URI, mapped to
/// buffer anchors.
public struct DiagnosticsStore {
    private var documents: [String: DocumentDiagnostics] = [:]

    public init() {}

    public var documentCount: Int { documents.count }

    public func contains(_ uri: String) -> Bool {
        documents[uri] != nil
    }

    public func uris() -> [String] {
        documents.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    public func versionOf(_ uri: String) -> Int? {
        documents[uri]?.version
    }

    public func resultIdOf(_ uri: String) -> String? {
        documents[uri]?.resultId
    }

    public func diagnosticCount(_ uri: String) -> Int {
        documents[uri]?.diagnostics.count ?? 0
    }

    public func countsFor(_ uri: String) -> SeverityCounts {
        documents[uri]?.counts() ?? SeverityCounts()
    }

    public func projectCounts() -> SeverityCounts {
        var total = SeverityCounts()
        for document in documents.values {
            total.merge(document.counts())
        }
        return total
    }

    public mutating func clear(_ uri: String) -> Bool {
        documents.removeValue(forKey: uri) != nil
    }

    public mutating func clearAll() {
        documents.removeAll()
    }

    public mutating func publish(
        _ uri: String,
        version: Int?,
        diagnostics: [Diagnostic],
        buffer: Buffer
    ) -> ApplyOutcome {
        if let stale = staleCheck(uri, version) {
            return stale
        }
        let stored = convertDiagnostics(diagnostics, buffer: buffer)
        let count = stored.count
        var document = documents[uri] ?? DocumentDiagnostics()
        if version != nil {
            document.version = version
        }
        document.diagnostics = stored
        documents[uri] = document
        return .applied(count: count)
    }

    public mutating func applyPublishParams(
        _ params: PublishDiagnosticsParams,
        buffer: Buffer
    ) -> ApplyOutcome {
        publish(
            params.uri, version: params.version, diagnostics: params.diagnostics, buffer: buffer)
    }

    public mutating func applyPublishNotification(
        _ params: LspJSON,
        buffer: Buffer
    ) throws -> ApplyOutcome {
        let parsed: PublishDiagnosticsParams
        do {
            parsed = try PublishDiagnosticsParams(json: params)
        } catch {
            throw DiagnosticsError.invalidParams(String(describing: error))
        }
        return applyPublishParams(parsed, buffer: buffer)
    }

    public mutating func applyPullReport(
        _ uri: String,
        report: DocumentDiagnosticReportKind,
        version: Int?,
        buffer: Buffer
    ) -> ApplyOutcome {
        if let stale = staleCheck(uri, version) {
            return stale
        }
        switch report {
        case .full(let full):
            let stored = convertDiagnostics(full.items, buffer: buffer)
            let count = stored.count
            var document = documents[uri] ?? DocumentDiagnostics()
            if version != nil {
                document.version = version
            }
            document.resultId = full.resultId
            document.diagnostics = stored
            documents[uri] = document
            return .applied(count: count)
        case .unchanged(let unchanged):
            var document = documents[uri] ?? DocumentDiagnostics()
            if version != nil {
                document.version = version
            }
            document.resultId = unchanged.resultId
            documents[uri] = document
            return .unchanged(count: document.diagnostics.count)
        }
    }

    public mutating func applyPullResponse(
        _ uri: String,
        report: DocumentDiagnosticReport,
        version: Int?,
        buffer: Buffer,
        bufferFor: (String) -> Buffer?
    ) -> ApplyOutcome {
        let outcome = applyPullReport(uri, report: report.kind, version: version, buffer: buffer)
        if let related = report.relatedDocuments {
            for (relatedUri, relatedKind) in related {
                if relatedUri == uri { continue }
                if let relatedBuffer = bufferFor(relatedUri) {
                    _ = applyPullReport(
                        relatedUri, report: relatedKind, version: nil, buffer: relatedBuffer)
                }
            }
        }
        return outcome
    }

    public func document(_ uri: String, buffer: Buffer) -> [ResolvedDiagnostic] {
        guard let document = documents[uri] else { return [] }
        return document.diagnostics.map { resolved($0, buffer: buffer) }
    }

    public func stored(_ uri: String) -> [StoredDiagnostic] {
        documents[uri]?.diagnostics ?? []
    }

    public func inRange(_ uri: String, buffer: Buffer, range: Range<Int>) -> [ResolvedDiagnostic] {
        guard let document = documents[uri] else { return [] }
        return document.diagnostics.map { resolved($0, buffer: buffer) }.filter {
            rangesOverlap(
                $0.range.lowerBound, $0.range.upperBound,
                range.lowerBound, range.upperBound
            )
        }
    }

    public func atPoint(_ uri: String, buffer: Buffer, offset: Int) -> [ResolvedDiagnostic] {
        guard let document = documents[uri] else { return [] }
        return document.diagnostics.map { resolved($0, buffer: buffer) }.filter {
            ($0.range.lowerBound <= offset && offset < $0.range.upperBound)
                || ($0.range.lowerBound == $0.range.upperBound && $0.range.lowerBound == offset)
        }
    }

    public func next(_ uri: String, buffer: Buffer, after: Int) -> ResolvedDiagnostic? {
        guard let document = documents[uri] else { return nil }
        return document.diagnostics.map { resolved($0, buffer: buffer) }.first {
            $0.range.lowerBound > after
        }
    }

    public func previous(_ uri: String, buffer: Buffer, before: Int) -> ResolvedDiagnostic? {
        guard let document = documents[uri] else { return nil }
        return document.diagnostics.map { resolved($0, buffer: buffer) }.reversed().first {
            $0.range.lowerBound < before
        }
    }

    private func staleCheck(_ uri: String, _ version: Int?) -> ApplyOutcome? {
        guard let incoming = version else { return nil }
        guard let current = documents[uri]?.version else { return nil }
        if incoming < current {
            return .stale(publishedVersion: incoming, currentVersion: current)
        }
        return nil
    }
}

private func resolved(_ stored: StoredDiagnostic, buffer: Buffer) -> ResolvedDiagnostic {
    ResolvedDiagnostic(
        diagnostic: stored.diagnostic,
        range: stored.rangeIn(buffer),
        severity: stored.severity()
    )
}

private func convertDiagnostics(_ diagnostics: [Diagnostic], buffer: Buffer) -> [StoredDiagnostic] {
    var stored: [StoredDiagnostic] = []
    stored.reserveCapacity(min(diagnostics.count, MAX_DIAGNOSTICS_PER_DOCUMENT))
    for diagnostic in diagnostics.prefix(MAX_DIAGNOSTICS_PER_DOCUMENT) {
        let rawStart = buffer.pointToChar(
            Point(
                line: diagnostic.range.start.line,
                col: diagnostic.range.start.character
            ))
        let rawEnd = buffer.pointToChar(
            Point(
                line: diagnostic.range.end.line,
                col: diagnostic.range.end.character
            ))
        let (start, end) = rawStart <= rawEnd ? (rawStart, rawEnd) : (rawEnd, rawStart)
        stored.append(
            StoredDiagnostic(
                diagnostic: diagnostic,
                start: buffer.anchorAt(start, bias: .right),
                end: buffer.anchorAt(end, bias: .left)
            ))
    }
    let indexed = stored.enumerated().map { (offset: $0.offset, element: $0.element) }
    let sorted = indexed.sorted { lhs, rhs in
        let a = lhs.element
        let b = rhs.element
        if a.start.offset != b.start.offset { return a.start.offset < b.start.offset }
        if a.end.offset != b.end.offset { return a.end.offset < b.end.offset }
        if a.diagnostic.message != b.diagnostic.message {
            return a.diagnostic.message.utf8.lexicographicallyPrecedes(
                Array(b.diagnostic.message.utf8))
        }
        return lhs.offset < rhs.offset
    }
    return sorted.map { $0.element }
}

/// Half-open range overlap with a point rule for zero-width ranges.
func rangesOverlap(_ aStart: Int, _ aEnd: Int, _ bStart: Int, _ bEnd: Int) -> Bool {
    let aEmpty = aStart >= aEnd
    let bEmpty = bStart >= bEnd
    if aEmpty && bEmpty {
        return aStart == bStart
    } else if aEmpty {
        return bStart <= aStart && aStart <= bEnd
    } else if bEmpty {
        return aStart <= bStart && bStart <= aEnd
    } else {
        return aStart < bEnd && bStart < aEnd
    }
}
