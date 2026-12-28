// Structured test results: per-test pass/fail for Gradle runs. The JUnit
// XML scanner and Gradle console parser live in Blood
// (`Packages/KestrelTasksBlood`); this file keeps the public Swift types
// and marshals records across the FFI boundary.
import Foundation
import KestrelTasksBlood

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

/// Decodes the five predefined XML entities plus numeric character
/// references (Swift helper kept for API/test parity; JUnit parsing itself
/// runs in Blood).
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

// MARK: - Blood decoding

private func decodeDuration(_ reader: inout PayloadReader) -> Double? {
    guard let text = reader.optField() else { return nil }
    return Double(text)
}

private func decodeResult(_ reader: inout PayloadReader) -> TestResult {
    let className = reader.optField()
    let name = reader.field()
    let outcomeRaw = reader.u8()
    let outcome: TestOutcome = outcomeRaw == 1 ? .failed : outcomeRaw == 2 ? .error : outcomeRaw == 3 ? .skipped : .passed
    let duration = decodeDuration(&reader)
    var failure: TestFailure?
    if reader.u8() != 0 {
        let message = reader.field()
        let typeName = reader.optField()
        let stackTrace = reader.optField()
        let file = reader.optField()
        let hasLine = reader.u8() != 0
        let lineRaw = hasLine ? reader.u32() : 0
        failure = TestFailure(
            message: message, typeName: typeName, stackTrace: stackTrace,
            file: file, line: hasLine ? lineRaw : nil)
    }
    return TestResult(
        className: className, name: name, outcome: outcome,
        durationSecs: duration, failure: failure)
}

/// Parses a JUnit XML report into its suites.
public func parseJUnitXml(_ xml: String) throws -> [TestSuiteResult] {
    let (status, payload) = TasksBlood.call(
        kestrel_tasks_parse_junit, input: Array(xml.utf8))
    var reader = PayloadReader(bytes: payload)
    if status == 1 {
        let offset = reader.u32()
        let message = reader.field()
        throw JUnitXmlError(offset: Int(offset), message: message)
    }
    let suiteCount = reader.u32()
    var suites: [TestSuiteResult] = []
    suites.reserveCapacity(Int(suiteCount))
    for _ in 0..<suiteCount {
        let name = reader.optField()
        let duration = decodeDuration(&reader)
        let resultCount = reader.u32()
        var results: [TestResult] = []
        results.reserveCapacity(Int(resultCount))
        for _ in 0..<resultCount {
            results.append(decodeResult(&reader))
        }
        suites.append(TestSuiteResult(name: name, durationSecs: duration, results: results))
    }
    return suites
}

/// Parses Gradle console test events into per-test results.
public func parseGradleConsoleTests(_ text: String) -> [TestResult] {
    let (_, payload) = TasksBlood.call(
        kestrel_tasks_parse_gradle_console, input: Array(text.utf8))
    var reader = PayloadReader(bytes: payload)
    let count = reader.u32()
    var results: [TestResult] = []
    results.reserveCapacity(Int(count))
    for _ in 0..<count {
        results.append(decodeResult(&reader))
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
