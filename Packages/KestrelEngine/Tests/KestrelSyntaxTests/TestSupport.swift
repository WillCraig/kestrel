// Shared test helpers: fixture loading, Rust-compatible debug rendering,
// deterministic SplitMix64 property RNG and span invariants.
import Foundation
import XCTest
@testable import KestrelSyntax

enum Fixtures {
    static let directory: URL = {
        if let url = Bundle.module.url(forResource: "Fixtures", withExtension: nil) {
            return url
        }
        if let resource = Bundle.module.resourceURL {
            for candidate in ["Fixtures", "Resources/Fixtures", "Fixtures/Fixtures"] {
                let url = resource.appendingPathComponent(candidate)
                if FileManager.default.fileExists(atPath: url.path) {
                    return url
                }
            }
            if let entries = try? FileManager.default.contentsOfDirectory(at: resource, includingPropertiesForKeys: nil),
                let txt = entries.first(where: { $0.lastPathComponent == "rust.txt" })
            {
                return resource
            }
        }
        fatalError("could not locate KestrelSyntaxTests Fixtures resource")
    }()

    static func text(_ name: String) -> String {
        let url = directory.appendingPathComponent("\(name).txt")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            fatalError("missing fixture \(url.path)")
        }
        return text
    }

    static func expected(_ name: String) -> String {
        let url = directory.appendingPathComponent("\(name).expected")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            fatalError("missing golden fixture \(url.path)")
        }
        return text
    }
}

func rustDebugString(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
        switch scalar.value {
        case 0x22:
            out += "\\\""
        case 0x5C:
            out += "\\\\"
        case 0x0A:
            out += "\\n"
        case 0x0D:
            out += "\\r"
        case 0x09:
            out += "\\t"
        case 0x00:
            out += "\\0"
        case 0x08:
            out += "\\u{8}"
        case 0x0C:
            out += "\\u{c}"
        case 0x20...0x7E:
            out.unicodeScalars.append(scalar)
        case 0..<0x20, 0x7F:
            out += String(format: "\\u{%x}", scalar.value)
        default:
            out.unicodeScalars.append(scalar)
        }
    }
    return out + "\""
}

func scopeDebugName(_ scope: Scope) -> String {
    switch scope {
    case .none: return "None"
    case .comment: return "Comment"
    case .string: return "String"
    case .stringEscape: return "StringEscape"
    case .number: return "Number"
    case .character: return "Character"
    case .bool: return "Bool"
    case .keyword: return "Keyword"
    case .keywordControl: return "KeywordControl"
    case .type: return "Type"
    case .typeBuiltin: return "TypeBuiltin"
    case .function: return "Function"
    case .functionCall: return "FunctionCall"
    case .variable: return "Variable"
    case .variableParameter: return "VariableParameter"
    case .property: return "Property"
    case .constant: return "Constant"
    case .macro: return "Macro"
    case .attribute: return "Attribute"
    case .lifetime: return "Lifetime"
    case .module: return "Module"
    case .operator: return "Operator"
    case .punctuation: return "Punctuation"
    }
}

func assertSpanInvariants(
    sourceLen: Int,
    range: Range<Int>,
    spans: [HighlightSpan],
    file: StaticString = #filePath,
    line: UInt = #line
) {
    let start = min(range.lowerBound, sourceLen)
    let end = min(range.upperBound, sourceLen)
    var previousEnd = start
    for span in spans {
        XCTAssertGreaterThanOrEqual(span.startByte, previousEnd, "spans overlap or are unsorted: \(spans)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(span.startByte, start, "span before range: \(span)", file: file, line: line)
        XCTAssertLessThan(span.startByte, span.endByte, "empty span: \(span)", file: file, line: line)
        XCTAssertLessThanOrEqual(span.endByte, end, "span escapes range: \(span)", file: file, line: line)
        XCTAssertFalse(span.scope.isPlain, "plain spans must not be emitted: \(span)", file: file, line: line)
        previousEnd = span.endByte
    }
}

func scopeAt(source: String, spans: [HighlightSpan], needle: String) -> Scope? {
    let needleBytes = Array(needle.utf8)
    let bytes = Array(source.utf8)
    var found: Int?
    if needleBytes.isEmpty {
        found = 0
    } else if bytes.count >= needleBytes.count {
        for i in 0...(bytes.count - needleBytes.count) {
            if Array(bytes[i..<(i + needleBytes.count)]) == needleBytes {
                found = i
                break
            }
        }
    }
    guard let atByte = found else { return nil }
    return spans.first { $0.containsByte(atByte) }?.scope
}

struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(next() % span)
    }

    mutating func bytes(count: Int, alphabet: [UInt8]) -> [UInt8] {
        guard !alphabet.isEmpty else { return [] }
        var out: [UInt8] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            out.append(alphabet[Int(next() % UInt64(alphabet.count))])
        }
        return out
    }

    mutating func randomBytes(count: Int) -> [UInt8] {
        (0..<count).map { _ in UInt8(truncatingIfNeeded: next()) }
    }
}

let soupAlphabet: [UInt8] = Array("fnlet ()\n{};\"01x=/#[]".utf8)
let bracketSoupAlphabet: [UInt8] = Array("()[]{}\"'`#/*a \n\\$<>=;r0".utf8)
let rustFixture = """
// greeting
#[derive(Debug)]
pub struct Counter {
    value: i64,
}
const LIMIT: i64 = 42;
fn add(counter: &mut Counter, delta: i64) -> i64 {
    counter.value += delta;
    let label = format!("value={}", 7);
    if counter.value > LIMIT {
        return counter.value;
    }
    true
}
"""

extension String.Index {
    func utf8Offset(in string: String) -> Int {
        string.utf8.distance(from: string.utf8.startIndex, to: samePosition(in: string.utf8)!)
    }
}
