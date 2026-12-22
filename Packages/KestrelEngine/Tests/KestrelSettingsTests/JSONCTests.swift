import XCTest
import KestrelSettings
import KestrelTestSupport

final class JSONCTests: XCTestCase {
    // core/crates/settings/src/jsonc.rs::comments_and_trailing_commas
    func testCommentsAndTrailingCommas() throws {
        let src = "{\n  // user prefs\n  \"tab_width\": 2, /* inline */\n  \"theme\": \"Kestrel Night\",\n}\n// trailing"
        let parsed = try JSONC.parse(src)
        XCTAssertEqual(parsed.value.get("tab_width")!.value.asNumber!.asU32(), 2)
        XCTAssertEqual(parsed.value.get("theme")!.value.asString, "Kestrel Night")
        let span = parsed.value.get("theme")!.span
        XCTAssertEqual(span.startLine, 4)
        XCTAssertEqual(sliceUTF8(src, span: span), "\"Kestrel Night\"")
    }

    // core/crates/settings/src/jsonc.rs::block_comments_do_not_nest
    func testBlockCommentsDoNotNest() throws {
        // The first `*/` closes the comment, leaving `2` as the value.
        let parsed = try JSONC.parse("/* outer /* inner */ 2")
        XCTAssertEqual(parsed.value.asNumber!.asU32(), 2)
    }

    // core/crates/settings/src/jsonc.rs::arrays_trailing_comma_and_spans_slice_source
    func testArraysTrailingCommaAndSpansSliceSource() throws {
        let src = "[1, 2, /*x*/ 3,]"
        let parsed = try JSONC.parse(src)
        let items = parsed.value.asArray!
        XCTAssertEqual(items.count, 3)
        for item in items {
            XCTAssertEqual(sliceUTF8(src, span: item.span), item.value.asNumber!.raw)
        }
        XCTAssertEqual(sliceUTF8(src, span: parsed.span), src)
    }

    // core/crates/settings/src/jsonc.rs::string_escapes_and_surrogate_pairs
    func testStringEscapesAndSurrogatePairs() throws {
        let parsed = try JSONC.parse(#""a\nbé\ud83d\ude00""#)
        XCTAssertEqual(parsed.value.asString, "a\nbé😀")
        let escaped = try JSONC.parse(#""\"\\\/\b\f\r\t""#)
        XCTAssertEqual(escaped.value.asString, "\"\\/\u{8}\u{c}\r\t")
    }

    // core/crates/settings/src/jsonc.rs::numbers
    func testNumbers() throws {
        for (src, expected) in [("0", Int64(0)), ("-17", -17), ("123456789", 123_456_789)] {
            let parsed = try JSONC.parse(src)
            XCTAssertEqual(parsed.value.asNumber!.asI64(), expected)
        }
        XCTAssertEqual(try JSONC.parse("3.5").value.asNumber!.asF64(), 3.5)
        XCTAssertEqual(try JSONC.parse("1e3").value.asNumber!.asI64(), 1000)
        // #836: 2^63 does not fit in i64; it must not saturate.
        XCTAssertNil(try JSONC.parse("9223372036854775808").value.asNumber!.asI64())
        XCTAssertEqual(try JSONC.parse("-9223372036854775808").value.asNumber!.asI64(), Int64.min)
        XCTAssertEqual(try JSONC.parse("-2.5e-2").value.asNumber!.asF64(), -0.025)
    }

    // core/crates/settings/src/jsonc.rs::invalid_numbers_are_rejected
    func testInvalidNumbersAreRejected() {
        for src in ["01", "1.", ".5", "+1", "-", "1e", "1e+", "--1"] {
            XCTAssertThrowsError(try JSONC.parse(src), "expected error for \(src)")
        }
    }

    // core/crates/settings/src/jsonc.rs::error_locations_are_precise
    func testErrorLocationsArePrecise() {
        // Missing comma: error points at the second key on line 3.
        let err = expectingJsoncError { try JSONC.parse("{\n  \"a\": 1\n  \"b\": 2\n}") }
        XCTAssertEqual(err.line(), 3)
        XCTAssertEqual(err.column(), 3)
        XCTAssertTrue(err.message().contains("expected ',' or '}'"), err.message())

        // Unterminated string points at its opening quote.
        let err2 = expectingJsoncError { try JSONC.parse("{\n  \"a\": \"oops\n}") }
        XCTAssertEqual(err2.line(), 2)
        XCTAssertTrue(
            err2.message().contains("control") || err2.message().contains("unterminated"),
            err2.message()
        )
    }

    // core/crates/settings/src/jsonc.rs::unterminated_constructs
    func testUnterminatedConstructs() {
        let err = expectingJsoncError { try JSONC.parse("/* never closed") }
        XCTAssertEqual(err.line(), 1)
        XCTAssertEqual(err.column(), 1)
        XCTAssertTrue(err.message().contains("unterminated block comment"))

        let stringErr = expectingJsoncError { try JSONC.parse("\"abc") }
        XCTAssertTrue(stringErr.message().contains("unterminated string"))

        XCTAssertThrowsError(try JSONC.parse("{"))
        XCTAssertThrowsError(try JSONC.parse(""))
        XCTAssertThrowsError(try JSONC.parse("   // only a comment"))
        let emptyErr = expectingJsoncError { try JSONC.parse("") }
        XCTAssertEqual(emptyErr.line(), 1)
        XCTAssertEqual(emptyErr.column(), 1)
    }

    // core/crates/settings/src/jsonc.rs::duplicate_key_points_at_second_occurrence
    func testDuplicateKeyPointsAtSecondOccurrence() {
        let src = "{\n  \"tab_width\": 2,\n  \"tab_width\": 4\n}"
        let err = expectingJsoncError { try JSONC.parse(src) }
        XCTAssertEqual(err.line(), 3)
        XCTAssertEqual(sliceUTF8(src, span: err.span()), "\"tab_width\"")
        XCTAssertTrue(err.message().contains("duplicate key"), err.message())
        XCTAssertTrue(err.message().contains("line 2"), err.message())
    }

    // core/crates/settings/src/jsonc.rs::rejects_trailing_content_double_commas_and_bad_literals
    func testRejectsTrailingContentDoubleCommasAndBadLiterals() {
        XCTAssertThrowsError(try JSONC.parse("1 2"))
        XCTAssertThrowsError(try JSONC.parse("[1,,2]"))
        XCTAssertThrowsError(try JSONC.parse("[,1]"))
        XCTAssertThrowsError(try JSONC.parse("{,}"))
        XCTAssertThrowsError(try JSONC.parse("tru"))
        XCTAssertThrowsError(try JSONC.parse("nulL"))
        XCTAssertThrowsError(try JSONC.parse("/"))
        XCTAssertThrowsError(try JSONC.parse(#""\x""#))
        XCTAssertThrowsError(try JSONC.parse(#""\ud800""#))
        XCTAssertThrowsError(try JSONC.parse(#""\udc00""#))
        XCTAssertThrowsError(try JSONC.parse(#""\ud800x""#))
        XCTAssertThrowsError(try JSONC.parse("\"\u{1}\""))
    }

    // core/crates/settings/src/jsonc.rs::depth_limit_prevents_stack_overflow
    func testDepthLimitPreventsStackOverflow() {
        let src = String(repeating: "[", count: MAX_DEPTH + 10)
        let err = expectingJsoncError { try JSONC.parse(src) }
        XCTAssertTrue(err.message().contains("too deep"), err.message())
        // A merely deep-but-legal document still parses.
        let ok = String(repeating: "[", count: 50) + "1" + String(repeating: "]", count: 50)
        XCTAssertNoThrow(try JSONC.parse(ok))
    }

    // core/crates/settings/src/jsonc.rs::bom_is_skipped_but_offsets_stay_truthful
    func testBomIsSkippedButOffsetsStayTruthful() throws {
        let src = "\u{FEFF}{\"a\": 1}"
        let parsed = try JSONC.parse(src)
        XCTAssertNotNil(parsed.value.get("a"))
        XCTAssertEqual(sliceUTF8From(src, offset: parsed.span.startOffset), "{\"a\": 1}")
    }

    // core/crates/settings/src/jsonc.rs::crlf_counts_as_one_newline
    func testCrlfCountsAsOneNewline() throws {
        let src = "{\r\n  \"a\": 1,\r\n  \"b\": 2\r\n}"
        let parsed = try JSONC.parse(src)
        XCTAssertEqual(parsed.value.get("b")!.span.startLine, 3)
    }

    // core/crates/settings/src/jsonc.rs::unicode_columns_count_chars_not_bytes
    func testUnicodeColumnsCountCharsNotBytes() {
        // "é" is 2 bytes but 1 char; the error column must count chars.
        let err = expectingJsoncError { try JSONC.parse("{\"éé\" 1}") }
        XCTAssertEqual(err.line(), 1)
        XCTAssertEqual(err.column(), 7) // { " é é " space -> char 7
    }

    // core/crates/settings/src/jsonc.rs::converts_to_serde_value
    func testConvertsToSerdeValue() throws {
        let parsed = try JSONC.parse("{ // c\n\"a\": [1, 2.5, true, null,], }")
        XCTAssertEqual(
            parsed.value.toJSONValue(),
            .object(["a": .array([.int(1), .double(2.5), .bool(true), .null])])
        )
    }

    // core/crates/settings/src/jsonc.rs::span_unknown_and_spanned_new
    func testSpanUnknownAndSpannedNew() throws {
        XCTAssertFalse(Span.unknown.isKnown)
        XCTAssertEqual(Span.unknown.location, "?")
        let span = try JSONC.parse("1").span
        XCTAssertTrue(span.isKnown)
        XCTAssertEqual(span.location, "1:1")
        let spanned = Spanned(value: 42, span: span)
        XCTAssertEqual(spanned.value, 42)
        XCTAssertEqual(spanned.span, span)
    }

    // core/crates/settings/src/jsonc.rs::number_accessors_cover_integral_and_fractional_forms
    func testNumberAccessorsCoverIntegralAndFractionalForms() throws {
        let cases: [(String, Int64?, UInt32?, Bool)] = [
            ("2", 2, 2, true),
            ("2.0", 2, 2, true),
            ("1e2", 100, 100, true),
            ("-3", -3, nil, true),
            ("3.5", nil, nil, false),
            ("1e20", nil, nil, false),
        ]
        for (raw, i64Value, u32Value, integer) in cases {
            let parsed = try JSONC.parse(raw)
            let number = parsed.value.asNumber!
            XCTAssertEqual(number.raw, raw)
            XCTAssertEqual(number.description, raw, raw)
            XCTAssertEqual(number.asI64(), i64Value, raw)
            XCTAssertEqual(number.asU32(), u32Value, raw)
            XCTAssertEqual(number.isInteger(), integer, raw)
        }
        let parsed = try JSONC.parse("2.5")
        XCTAssertEqual(parsed.value.asNumber!.asF64(), 2.5)
    }

    // core/crates/settings/src/jsonc.rs::value_accessors_and_kind_names
    func testValueAccessorsAndKindNames() throws {
        let object = try JSONC.parse(#"{"s": "x", "n": 1, "b": true}"#).value
        XCTAssertEqual(object.kindName, "object")
        XCTAssertEqual(object.asObject!.count, 3)
        XCTAssertNil(object.asArray)
        XCTAssertNil(object.asString)
        XCTAssertNil(object.asBool)
        XCTAssertNil(object.asNumber)
        XCTAssertEqual(object.get("s")!.value.asString, "x")
        XCTAssertNil(object.get("missing"))

        let array = try JSONC.parse("[1]").value
        XCTAssertEqual(array.kindName, "array")
        XCTAssertEqual(array.asArray!.count, 1)
        XCTAssertNil(array.get("s"), "get on a non-object is None")

        for (src, kind) in [
            ("null", "null"),
            ("false", "boolean"),
            ("1", "number"),
            (#""x""#, "string"),
        ] {
            XCTAssertEqual(try JSONC.parse(src).value.kindName, kind, src)
        }
        XCTAssertEqual(try JSONC.parse("true").value.asBool, true)
        XCTAssertNil(try JSONC.parse("1").value.asBool)
    }

    // core/crates/settings/src/jsonc.rs::serde_conversion_keeps_large_integers_and_degrades_overflow
    func testSerdeConversionKeepsLargeIntegersAndDegradesOverflow() throws {
        let parsed = try JSONC.parse("18446744073709551615")
        XCTAssertEqual(parsed.value.toJSONValue(), .uint(UInt64.max))
        let overflow = try JSONC.parse("1e400")
        XCTAssertEqual(
            overflow.value.toJSONValue(),
            .null,
            "non-finite numbers degrade to null"
        )
    }

    // core/crates/settings/src/jsonc.rs::error_accessors_and_display
    func testErrorAccessorsAndDisplay() throws {
        let span = try JSONC.parse("1").span
        let err = JsoncError(message: "boom", span: span)
        XCTAssertEqual(err.message(), "boom")
        XCTAssertEqual(err.span(), span)
        XCTAssertEqual(err.line(), 1)
        XCTAssertEqual(err.column(), 1)
        XCTAssertEqual(err.description, "boom at line 1 column 1")
        XCTAssertNil((err as NSError).userInfo[NSUnderlyingErrorKey])
    }

    // core/crates/settings/src/jsonc.rs::number_accessors_cover_integer_and_overflow_edges
    func testNumberAccessorsCoverIntegerAndOverflowEdges() throws {
        func num(_ src: String) throws -> JsoncNumber {
            try JSONC.parse(src).value.asNumber!
        }

        let two = try num("2.0")
        XCTAssertEqual(two.raw, "2.0")
        XCTAssertEqual(two.description, "2.0")
        XCTAssertEqual(two.asI64(), 2, "2.0 counts as an integer")
        XCTAssertEqual(two.asU32(), 2)
        XCTAssertTrue(two.isInteger())

        let exp = try num("1E2")
        XCTAssertEqual(exp.asI64(), 100)
        XCTAssertEqual(exp.asF64(), 100.0)

        XCTAssertEqual(try num("-0").asI64(), 0)

        let frac = try num("2.5")
        XCTAssertNil(frac.asI64())
        XCTAssertNil(frac.asU32())
        XCTAssertFalse(frac.isInteger())
        XCTAssertEqual(frac.asF64(), 2.5)

        XCTAssertNil(try num("-1").asU32(), "negative does not fit u32")
        let big = try num("4294967296") // 2^32
        XCTAssertEqual(big.asI64(), 4_294_967_296)
        XCTAssertNil(big.asU32(), "2^32 does not fit u32")
        XCTAssertEqual(try num("9223372036854775807").asI64(), Int64.max)
        XCTAssertNil(try num("1e30").asI64(), "integral but beyond i64")
        XCTAssertNil(try num("18446744073709551615").asI64())

        let huge = try num("1e400")
        XCTAssertTrue(huge.asF64().isInfinite, "huge exponents saturate")
        XCTAssertEqual(huge.raw, "1e400")
    }

    // core/crates/settings/src/jsonc.rs::converts_big_numbers_without_losing_u64_or_panicking_on_overflow
    func testConvertsBigNumbersWithoutLosingU64OrPanickingOnOverflow() throws {
        let u64Max = try JSONC.parse("18446744073709551615").value
        XCTAssertEqual(u64Max.toJSONValue().asUInt64, UInt64.max, "u64-range integers stay exact")

        let overU64 = try JSONC.parse("123456789012345678901234567890").value
        let raw = overU64.asNumber!
        let converted = overU64.toJSONValue()
        XCTAssertTrue(converted.isNumber)
        XCTAssertEqual(converted.asDouble, raw.asF64())

        let overflow = try JSONC.parse("1e400").value
        XCTAssertEqual(
            overflow.toJSONValue(),
            .null,
            "a number with no finite f64 form degrades to null"
        )
    }

    // core/crates/settings/src/jsonc.rs::remaining_parse_error_branches_are_reported
    func testRemainingParseErrorBranchesAreReported() {
        let err = expectingJsoncError { try JSONC.parse("{\"a\" 1}") }
        XCTAssertTrue(err.message().contains("expected ':'"), err.message())

        let keyErr = expectingJsoncError { try JSONC.parse("{a: 1}") }
        XCTAssertTrue(keyErr.message().contains("expected a string object key"), keyErr.message())

        let arrayErr = expectingJsoncError { try JSONC.parse("[1 2]") }
        XCTAssertTrue(arrayErr.message().contains("expected ',' or ']'"), arrayErr.message())

        // High surrogate followed by a \u escape that is not a low surrogate.
        let surrogateErr = expectingJsoncError { try JSONC.parse(#""\ud800\u0041""#) }
        XCTAssertTrue(
            surrogateErr.message().contains("not followed by a low surrogate"),
            surrogateErr.message()
        )
        // High surrogate followed by a different escape entirely.
        let loneErr = expectingJsoncError { try JSONC.parse(#""\ud800\n""#) }
        XCTAssertTrue(loneErr.message().contains("lone high surrogate"), loneErr.message())

        let hexErr = expectingJsoncError { try JSONC.parse(#""\u00zz""#) }
        XCTAssertTrue(hexErr.message().contains("invalid hex digit"), hexErr.message())

        // Truncated \u escape and a trailing backslash at end of input.
        XCTAssertThrowsError(try JSONC.parse(#""\u00"#))
        XCTAssertThrowsError(try JSONC.parse("\"abc\\"))

        // Duplicate detection runs on the decoded key, so the escaped
        // spelling of an existing key is still a duplicate.
        let dupErr = expectingJsoncError {
            try JSONC.parse("{\"a\": 1, \"\\u0061\": 2}")
        }
        XCTAssertTrue(dupErr.message().contains("duplicate key"), dupErr.message())
    }

    // core/crates/settings/src/jsonc.rs::depth_boundary_is_exactly_max_depth
    func testDepthBoundaryIsExactlyMaxDepth() throws {
        let atMax = String(repeating: "[", count: MAX_DEPTH)
            + "1"
            + String(repeating: "]", count: MAX_DEPTH)
        let parsed = try JSONC.parse(atMax)
        XCTAssertEqual(parsed.value.kindName, "array")
        let overMax = String(repeating: "[", count: MAX_DEPTH + 1)
            + "1"
            + String(repeating: "]", count: MAX_DEPTH + 1)
        let err = expectingJsoncError { try JSONC.parse(overMax) }
        XCTAssertTrue(err.message().contains("too deep"), err.message())
    }

    // core/crates/settings/src/jsonc.rs::lone_carriage_return_counts_as_newline
    func testLoneCarriageReturnCountsAsNewline() throws {
        let src = "{\r\"a\": 1,\r\"b\": 2\r}"
        let parsed = try JSONC.parse(src)
        XCTAssertEqual(parsed.value.get("b")!.span.startLine, 3)
    }
}

// Property tests ported from core/crates/settings/src/jsonc.rs.
final class JSONCPropertyTests: XCTestCase {
    private indirect enum Simple: Equatable {
        case null
        case bool(Bool)
        case int(Int64)
        case frac(Double)
        case str(String)
        case array([Simple])
        case object([(String, Simple)])

        static func == (lhs: Simple, rhs: Simple) -> Bool {
            switch (lhs, rhs) {
            case (.null, .null): return true
            case (.bool(let a), .bool(let b)): return a == b
            case (.int(let a), .int(let b)): return a == b
            case (.frac(let a), .frac(let b)): return a == b
            case (.str(let a), .str(let b)): return a == b
            case (.array(let a), .array(let b)): return a == b
            case (.object(let a), .object(let b)):
                guard a.count == b.count else { return false }
                return zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
            default: return false
            }
        }
    }

    private func textStrategy(_ rng: inout SplitMix64) -> String {
        let length = Int(rng.next() % 13)
        var out = String()
        for _ in 0..<length {
            out.unicodeScalars.append(randomScalar(&rng))
        }
        return out
    }

    private func simpleStrategy(_ rng: inout SplitMix64, depth: Int) -> Simple {
        let leafKind = Int(rng.next() % 5)
        let leaf: Simple
        switch leafKind {
        case 0: leaf = .null
        case 1: leaf = .bool(rng.bool())
        case 2:
            let value = Int64(rng.next() % 2_000_000_000_001) - 1_000_000_000_000
            leaf = .int(value)
        case 3:
            let value = Int64(rng.next() % 200_000) - 100_000
            leaf = .frac(Double(value) / 16.0)
        default:
            leaf = .str(textStrategy(&rng))
        }
        if depth == 0 {
            return leaf
        }
        // `gens::recursive_with_depth(leaf, 3, ...)`: sometimes stay a leaf,
        // sometimes build an array/object of smaller children.
        if rng.bool() {
            return leaf
        }
        if rng.bool() {
            let count = Int(rng.next() % 5)
            var items: [Simple] = []
            for _ in 0..<count {
                items.append(simpleStrategy(&rng, depth: depth - 1))
            }
            return .array(items)
        }
        let count = Int(rng.next() % 5)
        var seen = Set<String>()
        var pairs: [(String, Simple)] = []
        for _ in 0..<count {
            let key = textStrategy(&rng)
            // The parser rejects duplicate keys, so keep first wins.
            if !seen.insert(key).inserted { continue }
            pairs.append((key, simpleStrategy(&rng, depth: depth - 1)))
        }
        return .object(pairs)
    }

    private func toJSON(_ value: Simple) -> JSONValue {
        switch value {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .int(let i): return .int(i)
        case .frac(let f): return .double(f)
        case .str(let s): return .string(s)
        case .array(let items): return .array(items.map(toJSON))
        case .object(let members):
            var object: [String: JSONValue] = [:]
            for (key, value) in members {
                object[key] = toJSON(value)
            }
            return .object(object)
        }
    }

    private func normalize(_ value: JsoncValue) -> Simple {
        switch value {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .number(let n):
            if n.raw.contains(".") || n.raw.contains("e") || n.raw.contains("E") {
                return .frac(n.asF64())
            }
            return .int(n.asI64()!)
        case .string(let s): return .str(s)
        case .array(let items): return .array(items.map { normalize($0.value) })
        case .object(let members):
            return .object(members.map { ($0.key.value, normalize($0.value.value)) })
        }
    }

    /// `serde_json` without `preserve_order` renders object keys sorted, so
    /// comparison canonicalises member order recursively.
    private func canonical(_ value: Simple) -> Simple {
        switch value {
        case .array(let items):
            return .array(items.map(canonical))
        case .object(let members):
            let sorted = members.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
            return .object(sorted.map { ($0.0, canonical($0.1)) })
        default:
            return value
        }
    }

    // core/crates/settings/src/jsonc.rs::generated_values_roundtrip
    func testGeneratedValuesRoundtrip() throws {
        let harness = PropertyHarness(seed: 0x5EED, runs: 256)
        try harness.check({ rng in simpleStrategy(&rng, depth: 3) }) { value in
            let text = toJSON(value).jsonString()
            let expected = canonical(value)
            let parsed = try JSONC.parse(text)
            XCTAssertEqual(canonical(normalize(parsed.value)), expected)

            let commented = "// heading\n/* block */ \(text) // tail\n"
            let parsedCommented = try JSONC.parse(commented)
            XCTAssertEqual(canonical(normalize(parsedCommented.value)), expected)
        }
    }

    // core/crates/settings/src/jsonc.rs::parsing_arbitrary_text_never_panics
    func testParsingArbitraryTextNeverPanics() {
        let harness = PropertyHarness(seed: 0x5EED, runs: 256)
        harness.check({ rng in randomText(&rng, maxLength: 199) }) { text in
            _ = try? JSONC.parse(text)
        }
    }

    // core/crates/settings/src/jsonc.rs::parsing_token_soup_never_panics
    func testParsingTokenSoupNeverPanics() {
        let tokens = [
            "{", "}", "[", "]", ",", ":", "\"key\"", "\"str\"", "01", "-", "1.5e",
            "\\u00zz", "\\ud800", "true", "nul", "// c\n", "/*", "*/",
        ]
        let harness = PropertyHarness(seed: 0x5EED, runs: 256)
        harness.check({ rng -> String in
            let count = Int(rng.next() % 40)
            var out = ""
            for _ in 0..<count {
                let index = Int(rng.next() % UInt64(tokens.count))
                out += tokens[index]
            }
            return out
        }) { text in
            _ = try? JSONC.parse(text)
        }
    }
}
