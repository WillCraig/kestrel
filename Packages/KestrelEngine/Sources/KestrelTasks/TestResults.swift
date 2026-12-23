// Ported from core/crates/tasks/src/test_results.rs
// Structured test results: per-test pass/fail for Gradle runs.
import Foundation

/// How a test ended.
public enum TestOutcome: String, Equatable, Hashable, Sendable {
    case passed
    case failed
    case error
    case skipped

    /// Lowercase wire/UI spelling.
    public var asString: String {
        rawValue
    }

    /// Whether this outcome is a failure the problems panel should show.
    public var isFailure: Bool {
        self == .failed || self == .error
    }
}

/// Why a test failed or errored, when the runner reported detail.
public struct TestFailure: Equatable, Sendable {
    public var message: String
    public var typeName: String?
    public var stackTrace: String?
    public var file: String?
    public var line: UInt32?

    public init(
        message: String,
        typeName: String? = nil,
        stackTrace: String? = nil,
        file: String? = nil,
        line: UInt32? = nil
    ) {
        self.message = message
        self.typeName = typeName
        self.stackTrace = stackTrace
        self.file = file
        self.line = line
    }
}

/// One test's result.
public struct TestResult: Equatable, Sendable {
    public var className: String?
    public var name: String
    public var outcome: TestOutcome
    public var durationSecs: Double?
    public var failure: TestFailure?

    public init(
        className: String? = nil,
        name: String,
        outcome: TestOutcome,
        durationSecs: Double? = nil,
        failure: TestFailure? = nil
    ) {
        self.className = className
        self.name = name
        self.outcome = outcome
        self.durationSecs = durationSecs
        self.failure = failure
    }

    /// Display name joining class and test (`Day01Test > part1()`).
    public var displayName: String {
        if let cls = className, !cls.isEmpty {
            return "\(cls) > \(name)"
        }
        return name
    }

    /// This result as a problems-panel `Problem`.
    public func problem() -> Problem? {
        if !outcome.isFailure { return nil }
        guard let failure else { return nil }
        let message: String
        if let typeName = failure.typeName, typeName == failure.message {
            message = displayName
        } else {
            message = "\(displayName): \(failure.message)"
        }
        var prob: Problem
        if let file = failure.file, let line = failure.line {
            prob = Problem.located(
                severity: .error, message: message, kind: .java,
                file: file, line: line, col: nil)
        } else {
            prob = Problem.make(.error, message, .java)
        }
        prob.code = failure.typeName
        if let trace = failure.stackTrace {
            prob.context = Array(rustLines(trace).prefix(16))
        }
        return prob
    }
}

/// One JUnit `<testsuite>`.
public struct TestSuiteResult: Equatable, Sendable {
    public var name: String?
    public var durationSecs: Double?
    public var results: [TestResult]

    public init(name: String? = nil, durationSecs: Double? = nil, results: [TestResult] = []) {
        self.name = name
        self.durationSecs = durationSecs
        self.results = results
    }

    public var total: Int {
        results.count
    }

    public var passed: Int {
        results.filter { $0.outcome == .passed }.count
    }

    public var failed: Int {
        results.filter { $0.outcome == .failed }.count
    }

    public var errors: Int {
        results.filter { $0.outcome == .error }.count
    }

    public var skipped: Int {
        results.filter { $0.outcome == .skipped }.count
    }

    /// Every failing result as a `Problem`, in test order.
    public func problems() -> [Problem] {
        results.compactMap { $0.problem() }
    }
}

/// A malformed JUnit XML report.
public struct JUnitXmlError: Error, Equatable, CustomStringConvertible, Sendable {
    public let offset: Int
    public let message: String

    public init(offset: Int, message: String) {
        self.offset = offset
        self.message = message
    }

    public var description: String {
        "malformed JUnit XML at byte \(offset): \(message)"
    }
}

func xmlErr(_ offset: Int, _ message: String) -> JUnitXmlError {
    JUnitXmlError(offset: offset, message: message)
}

/// Cap on retained stack-trace text per failure.
let MAX_STACK_CHARS = 64 * 1024
/// Cap on retained console stack/context lines per failure.
let MAX_CONSOLE_STACK_LINES = 32

/// Rust str::lines semantics.
func rustLines(_ s: String) -> [String] {
    if s.isEmpty { return [] }
    var out: [String] = []
    var current = ""
    for scalar in s.unicodeScalars {
        if scalar == "\n" {
            if current.unicodeScalars.last == "\r" {
                current.unicodeScalars.removeLast()
            }
            out.append(current)
            current = ""
        } else {
            current.unicodeScalars.append(scalar)
        }
    }
    if !current.isEmpty {
        out.append(current)
    }
    return out
}

/// Rust str::split('\n') semantics (preserves empty pieces).
func splitScalarNewlines(_ s: String) -> [String] {
    var out: [String] = []
    var current = ""
    for scalar in s.unicodeScalars {
        if scalar == "\n" {
            out.append(current)
            current = ""
        } else {
            current.unicodeScalars.append(scalar)
        }
    }
    out.append(current)
    return out
}

// MARK: - JUnit XML

/// Decodes the five predefined XML entities plus numeric character references.
func decodeEntities(_ text: String) -> String {
    if !text.contains("&") { return text }
    let bytes = Array(text.utf8)
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var i = 0
    while i < bytes.count {
        if bytes[i] != 0x26 {
            out.append(bytes[i])
            i += 1
            continue
        }
        guard let semi = bytes[(i + 1)...].firstIndex(of: 0x3B) else {
            out.append(0x26)
            i += 1
            continue
        }
        let entityBytes = bytes[(i + 1)..<semi]
        let entity = String(decoding: entityBytes, as: UTF8.self)
        var decoded: Unicode.Scalar? = nil
        switch entity {
        case "amp": decoded = "&"
        case "lt": decoded = "<"
        case "gt": decoded = ">"
        case "quot": decoded = "\""
        case "apos": decoded = "'"
        default:
            if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                let hex = String(entity.dropFirst(2))
                if !hex.isEmpty, let v = UInt32(hex, radix: 16), let s = Unicode.Scalar(v) {
                    decoded = s
                }
            } else if entity.hasPrefix("#") {
                let dec = String(entity.dropFirst())
                if !dec.isEmpty, let v = UInt32(dec), let s = Unicode.Scalar(v) {
                    decoded = s
                }
            }
        }
        if let scalar = decoded {
            for b in String(scalar).utf8 { out.append(b) }
            i = semi + 1
        } else {
            out.append(0x26)
            i += 1
        }
    }
    return String(decoding: out, as: UTF8.self)
}

enum JUnitToken {
    case open(name: String, attrs: [(String, String)], selfClosing: Bool)
    case close(String)
    case text(String)
}

struct JUnitScanner {
    let bytes: [UInt8]
    var pos: Int = 0

    init(_ xml: String) {
        bytes = Array(xml.utf8)
    }

    func slice(_ start: Int, _ end: Int) -> String {
        String(decoding: bytes[start..<end], as: UTF8.self)
    }

    func err(_ message: String) -> JUnitXmlError {
        xmlErr(pos, message)
    }

    func findBytes(_ needle: [UInt8], from: Int) -> Int? {
        if needle.isEmpty { return from }
        if from >= bytes.count || needle.count > bytes.count - from { return nil }
        let limit = bytes.count - needle.count
        var i = from
        while i <= limit {
            var matched = true
            for j in 0..<needle.count {
                if bytes[i + j] != needle[j] {
                    matched = false
                    break
                }
            }
            if matched { return i }
            i += 1
        }
        return nil
    }

    mutating func skipUntil(_ marker: String) throws {
        let needle = Array(marker.utf8)
        guard let at = findBytes(needle, from: pos) else {
            throw err("unterminated, expected \"\(marker)\"")
        }
        pos = at + needle.count
    }

    mutating func skipDeclaration() throws {
        var depth = 0
        var quote: UInt8? = nil
        while pos < bytes.count {
            let b = bytes[pos]
            pos += 1
            if let q = quote {
                if b == q { quote = nil }
            } else {
                switch b {
                case 0x22, 0x27:  // " '
                    quote = b
                case 0x5B:  // [
                    depth += 1
                case 0x5D:  // ]
                    depth -= 1
                case 0x3E:  // >
                    if depth <= 0 { return }
                default:
                    break
                }
            }
        }
        throw err("unterminated declaration")
    }

    mutating func nextToken() throws -> JUnitToken? {
        while true {
            if pos >= bytes.count { return nil }
            if bytes[pos] != 0x3C {  // '<'
                let end = findBytes([0x3C], from: pos) ?? bytes.count
                let text = decodeEntities(slice(pos, end))
                pos = end
                return .text(text)
            }
            if startsWith("<?") {
                pos += 2
                try skipUntil("?>")
                continue
            }
            if startsWith("<!--") {
                pos += 4
                try skipUntil("-->")
                continue
            }
            if startsWith("<![CDATA[") {
                let start = pos + 9
                guard let at = findBytes(Array("]]>".utf8), from: start) else {
                    throw err("unterminated CDATA section")
                }
                let text = slice(start, at)
                pos = at + 3
                return .text(text)
            }
            if startsWith("<!") {
                pos += 2
                try skipDeclaration()
                continue
            }
            if startsWith("</") {
                let after = pos + 2
                guard let end = findBytes([0x3E], from: after) else {
                    throw err("unterminated closing tag")
                }
                let name = trimBothWS(slice(after, end))
                pos = end + 1
                return .close(name)
            }
            return try openTag()
        }
    }

    func startsWith(_ s: String) -> Bool {
        let prefix = Array(s.utf8)
        if pos + prefix.count > bytes.count { return false }
        for (i, b) in prefix.enumerated() {
            if bytes[pos + i] != b { return false }
        }
        return true
    }

    func isASCIISpace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C
    }

    mutating func openTag() throws -> JUnitToken {
        var i = pos + 1
        let nameStart = i
        while i < bytes.count && !isASCIISpace(bytes[i]) && bytes[i] != 0x2F
            && bytes[i] != 0x3E
        {
            i += 1
        }
        if i == nameStart {
            throw err("empty tag name")
        }
        let name = slice(nameStart, i)
        var attrs: [(String, String)] = []
        while true {
            while i < bytes.count && isASCIISpace(bytes[i]) {
                i += 1
            }
            if i >= bytes.count {
                pos = i
                throw err("unterminated tag")
            }
            if bytes[i] == 0x3E {
                pos = i + 1
                return .open(name: name, attrs: attrs, selfClosing: false)
            }
            if bytes[i] == 0x2F {
                if i + 1 < bytes.count && bytes[i + 1] == 0x3E {
                    pos = i + 2
                    return .open(name: name, attrs: attrs, selfClosing: true)
                }
                throw err("stray '/' in tag")
            }
            let attrStart = i
            while i < bytes.count && !isASCIISpace(bytes[i]) && bytes[i] != 0x3D
                && bytes[i] != 0x2F && bytes[i] != 0x3E
            {
                i += 1
            }
            if i == attrStart {
                pos = i
                throw err("malformed attribute")
            }
            let attrName = slice(attrStart, i)
            while i < bytes.count && isASCIISpace(bytes[i]) {
                i += 1
            }
            var value = ""
            if i < bytes.count && bytes[i] == 0x3D {
                i += 1
                while i < bytes.count && isASCIISpace(bytes[i]) {
                    i += 1
                }
                guard i < bytes.count else {
                    pos = i
                    throw err("unterminated attribute")
                }
                let quote = bytes[i]
                if quote != 0x22 && quote != 0x27 {
                    pos = i
                    throw err("attribute value must be quoted")
                }
                i += 1
                let valueStart = i
                while i < bytes.count && bytes[i] != quote {
                    if bytes[i] == 0x3C || bytes[i] == 0x0A || bytes[i] == 0x0D {
                        pos = i
                        throw err("invalid character in attribute value")
                    }
                    i += 1
                }
                if i >= bytes.count {
                    pos = i
                    throw err("unterminated attribute value")
                }
                value = decodeEntities(slice(valueStart, i))
                if value.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) {
                    pos = i
                    throw err("invalid character in attribute value")
                }
                i += 1
            }
            attrs.append((attrName, value))
        }
    }
}

func attr(_ attrs: [(String, String)], _ name: String) -> String? {
    for (k, v) in attrs.reversed() where k == name {
        return v
    }
    return nil
}

func parseDurationAttr(_ attrs: [(String, String)], _ name: String) -> Double? {
    guard let v = attr(attrs, name) else { return nil }
    return Double(trimBothWS(v))
}

struct FailureCapture {
    var outcome: TestOutcome
    var messageAttr: String?
    var typeAttr: String?
    var text: String

    func finish() -> TestFailure {
        let trace = dropTrailingWS(text)
        let firstLine = trimBothWS(rustLines(trace).first ?? "")
        let exc = parseJunitException(firstLine)
        let typeName: String? =
            typeAttr.flatMap { $0.isEmpty ? nil : $0 } ?? exc?.0
        let firstExcMessage: String? = exc != nil ? firstLine : nil
        let msgAttr = messageAttr.flatMap { $0.isEmpty ? nil : $0 }
        let msgCandidate = msgAttr ?? firstExcMessage
        let message: String
        if let m = msgCandidate, !m.isEmpty {
            message = m
        } else {
            message = outcome == .error ? "test errored" : "test failed"
        }
        let (file, line) = firstUserFrame(trace)
        return TestFailure(
            message: message,
            typeName: typeName,
            stackTrace: trace.isEmpty ? nil : trace,
            file: file,
            line: line
        )
    }
}

func firstUserFrame(_ stack: String) -> (String?, UInt32?) {
    for raw in rustLines(stack) {
        let trimmed = trimBothWS(raw)
        if let (cls, loc) = parseJavaFrameFull(trimmed), let (file, ln) = loc {
            if !isFrameworkClass(cls) && MatcherKind.fromExtension(file) == .java {
                return (file, ln)
            }
        }
    }
    return (nil, nil)
}

/// Parses a JUnit XML report into its suites.
public func parseJUnitXml(_ xml: String) throws -> [TestSuiteResult] {
    var scanner = JUnitScanner(xml)
    var suites: [TestSuiteResult] = []
    var suite: TestSuiteResult? = nil
    var test: TestResult? = nil
    var capture: FailureCapture? = nil
    var stack: [String] = []

    while let token = try scanner.nextToken() {
        switch token {
        case .text(let text):
            if var cap = capture {
                let room = MAX_STACK_CHARS - cap.text.utf8.count
                if room > 0 {
                    let textBytes = Array(text.utf8)
                    var end = min(textBytes.count, room)
                    while end > 0 && end < textBytes.count && (textBytes[end] & 0xC0) == 0x80 {
                        end -= 1
                    }
                    cap.text += String(decoding: textBytes[0..<end], as: UTF8.self)
                    capture = cap
                }
            }
        case .close(let name):
            if stack.last == name {
                stack.removeLast()
            } else {
                throw xmlErr(scanner.pos, "unexpected closing tag </\(name)>")
            }
            switch name {
            case "failure", "error", "skipped":
                guard let cap = capture else {
                    throw xmlErr(scanner.pos, "</\(name)> without opener")
                }
                capture = nil
                guard var t = test else {
                    throw xmlErr(scanner.pos, "</\(name)> outside testcase")
                }
                t.outcome = cap.outcome
                t.failure = cap.finish()
                test = t
            case "testcase":
                guard let t = test else {
                    throw xmlErr(scanner.pos, "</testcase> without opener")
                }
                test = nil
                guard var s = suite else {
                    throw xmlErr(scanner.pos, "</testcase> outside testsuite")
                }
                s.results.append(t)
                suite = s
            case "testsuite":
                guard let s = suite else {
                    throw xmlErr(scanner.pos, "</testsuite> without opener")
                }
                suite = nil
                suites.append(s)
            default:
                break
            }
        case .open(let name, let attrs, let selfClosing):
            switch name {
            case "testsuite":
                if suite != nil {
                    throw xmlErr(scanner.pos, "nested <testsuite>")
                }
                let suiteName = attr(attrs, "name").flatMap { $0.isEmpty ? nil : $0 }
                suite = TestSuiteResult(
                    name: suiteName,
                    durationSecs: parseDurationAttr(attrs, "time"),
                    results: []
                )
                if selfClosing {
                    suites.append(suite!)
                    suite = nil
                } else {
                    stack.append(name)
                }
            case "testcase":
                if suite == nil {
                    throw xmlErr(scanner.pos, "<testcase> outside <testsuite>")
                }
                if test != nil {
                    throw xmlErr(scanner.pos, "nested <testcase>")
                }
                guard let testName = attr(attrs, "name"), !testName.isEmpty else {
                    throw xmlErr(scanner.pos, "<testcase> without name")
                }
                let className = attr(attrs, "classname").flatMap { $0.isEmpty ? nil : $0 }
                let built = TestResult(
                    className: className,
                    name: testName,
                    outcome: .passed,
                    durationSecs: parseDurationAttr(attrs, "time"),
                    failure: nil
                )
                if selfClosing {
                    suite?.results.append(built)
                } else {
                    test = built
                    stack.append(name)
                }
            case "failure", "error", "skipped":
                if test == nil {
                    throw xmlErr(scanner.pos, "<\(name)> outside <testcase>")
                }
                if capture != nil {
                    throw xmlErr(scanner.pos, "nested failure element")
                }
                let outcome: TestOutcome
                switch name {
                case "error": outcome = .error
                case "skipped": outcome = .skipped
                default: outcome = .failed
                }
                let cap = FailureCapture(
                    outcome: outcome,
                    messageAttr: attr(attrs, "message"),
                    typeAttr: attr(attrs, "type"),
                    text: ""
                )
                if selfClosing {
                    test?.outcome = cap.outcome
                    test?.failure = cap.finish()
                } else {
                    capture = cap
                    stack.append(name)
                }
            default:
                if !selfClosing {
                    stack.append(name)
                }
            }
        }
    }

    if !stack.isEmpty {
        throw xmlErr(xml.utf8.count, "unterminated <\(stack.last!)>")
    }
    if suites.isEmpty {
        throw xmlErr(0, "no <testsuite> found")
    }
    return suites
}

// MARK: - Gradle console test events

func parseConsoleHeader(_ trimmed: String) -> (String, TestOutcome)? {
    let suffixes: [(String, TestOutcome)] = [
        (" PASSED", .passed), (" FAILED", .failed), (" SKIPPED", .skipped),
    ]
    for (suffix, outcome) in suffixes {
        if let display = stripSuffixStr(trimmed, suffix) {
            if display.contains(" > ") && !display.hasPrefix(">") {
                return (trimBothWS(display), outcome)
            }
            return nil
        }
    }
    return nil
}

func splitDisplay(_ display: String) -> (String?, String) {
    if let at = display.range(of: " > ", options: .backwards) {
        let cls = trimBothWS(String(display[..<at.lowerBound]))
        let name = trimBothWS(String(display[at.upperBound...]))
        return (cls, name)
    }
    return (nil, trimBothWS(display))
}

struct ConsoleFailure {
    var result: TestResult
    var stackLines: [String]

    mutating func finish() -> TestResult {
        let existing = result.failure
        let trace: String? = stackLines.isEmpty ? nil : stackLines.joined(separator: "\n")
        let frame: (String?, UInt32?) = trace.map { firstUserFrame($0) } ?? (nil, nil)
        let typeName: String? =
            existing?.typeName
            ?? stackLines.compactMap { line -> String? in
                guard let (cls, _) = parseJunitException(trimBothWS(line)) else { return nil }
                return cls
            }.first
        let message: String
        if let msg = existing?.message, !msg.isEmpty {
            message = msg
        } else {
            message = "\(result.name) failed"
        }
        result.failure = TestFailure(
            message: message,
            typeName: typeName,
            stackTrace: trace,
            file: frame.0,
            line: frame.1
        )
        return result
    }
}

/// Parses Gradle console test events into per-test results.
public func parseGradleConsoleTests(_ text: String) -> [TestResult] {
    var results: [TestResult] = []
    var pending: ConsoleFailure? = nil

    let rawLines = splitScalarNewlines(text)
    for raw in rawLines {
        let stripped = stripAnsi(raw)
        var scalars = Array(stripped.unicodeScalars)
        if scalars.last == "\r" {
            scalars.removeLast()
        }
        let line: String
        if let at = scalars.lastIndex(of: "\r") {
            line = scalarsString(scalars[(at + 1)...])
        } else {
            line = scalarsString(scalars[...])
        }
        let trimmed = trimBothWS(line)

        if let (display, outcome) = parseConsoleHeader(trimmed) {
            if var p = pending {
                pending = nil
                results.append(p.finish())
            }
            let (className, name) = splitDisplay(display)
            let result = TestResult(
                className: className,
                name: name,
                outcome: outcome,
                durationSecs: nil,
                failure: nil
            )
            if outcome == .failed {
                pending = ConsoleFailure(result: result, stackLines: [])
            } else {
                results.append(result)
            }
            continue
        }

        guard var p = pending else { continue }
        if trimmed.isEmpty || trimmed.hasPrefix("> Task") || trimmed.hasPrefix("BUILD ")
            || isJunitSummaryLine(trimmed)
        {
            pending = nil
            results.append(p.finish())
            continue
        }
        if p.result.failure == nil {
            if let (cls, message) = parseJunitException(trimmed) {
                p.result.failure = TestFailure(
                    message: message,
                    typeName: cls,
                    stackTrace: nil,
                    file: nil,
                    line: nil
                )
            }
        }
        if (line.hasPrefix(" ") || line.hasPrefix("\t"))
            && p.stackLines.count < MAX_CONSOLE_STACK_LINES
        {
            p.stackLines.append(trimmed)
        }
        pending = p
    }
    if var p = pending {
        results.append(p.finish())
    }
    return results
}

/// All failing results in `results` as `Problem`s, in order.
public func testResultsToProblems(_ results: [TestResult]) -> [Problem] {
    results.compactMap { $0.problem() }
}

/// All failing results across `suites` as `Problem`s, in order.
public func suitesToProblems(_ suites: [TestSuiteResult]) -> [Problem] {
    suites.flatMap { $0.problems() }
}
