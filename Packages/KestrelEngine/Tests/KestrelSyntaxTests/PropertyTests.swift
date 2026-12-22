// Deterministic SplitMix64 property sweeps ported from the tear-pbt tests.
import XCTest
@testable import KestrelSyntax

final class PropertyTests: XCTestCase {
    private let parseDeadlineSeconds: Double = 5

    private func parseBounded(
        _ parser: Parser,
        _ source: [UInt8],
        oldTree: SyntaxTree? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> SyntaxTree? {
        let deadline = ProcessInfo.processInfo.systemUptime + parseDeadlineSeconds
        do {
            return try parser.parseCancellable(
                source,
                oldTree: oldTree,
                shouldContinue: { ProcessInfo.processInfo.systemUptime < deadline }
            )
        } catch {
            XCTFail("parse exceeded deadline or failed: \(error)", file: file, line: line)
            return nil
        }
    }

    private func assertBracketInvariants(
        _ source: [UInt8],
        _ idx: BracketIndex,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var previousOpen: Int?
        var stack: [BracketPair] = []
        for pair in idx.pairs {
            XCTAssertLessThan(pair.openByte, pair.closeByte, "pair order \(pair)", file: file, line: line)
            guard pair.openByte < source.count, pair.closeByte < source.count else {
                XCTFail("pair escapes source: \(pair)", file: file, line: line)
                continue
            }
            XCTAssertEqual(source[pair.openByte], pair.kind.openByte, file: file, line: line)
            XCTAssertEqual(source[pair.closeByte], pair.kind.closeByte, file: file, line: line)
            if let prev = previousOpen {
                XCTAssertGreaterThan(pair.openByte, prev, "pairs sorted by opener", file: file, line: line)
            }
            previousOpen = pair.openByte
            while let top = stack.last, top.closeByte < pair.openByte {
                stack.removeLast()
            }
            if let top = stack.last {
                XCTAssertTrue(top.openByte < pair.openByte && pair.closeByte < top.closeByte, "crossing pair \(pair) over \(top)", file: file, line: line)
            }
            XCTAssertGreaterThanOrEqual(pair.depth, UInt32(stack.count), file: file, line: line)
            if idx.openEvents.count == idx.closeEvents.count && idx.openEvents.count == idx.pairs.count {
                XCTAssertEqual(pair.depth, UInt32(idx.depthBefore(pair.openByte)), file: file, line: line)
            }
            stack.append(pair)
            XCTAssertEqual(idx.matching(pair.openByte), pair.closeByte, file: file, line: line)
            XCTAssertEqual(idx.matching(pair.closeByte), pair.openByte, file: file, line: line)
            XCTAssertEqual(idx.rainbowDepth(pair.openByte), pair.depth, file: file, line: line)
            XCTAssertEqual(idx.rainbowDepth(pair.closeByte), pair.depth, file: file, line: line)
            XCTAssertNotNil(idx.pairAt(pair.openByte), file: file, line: line)
        }
        for window in idx.openEvents.enumerated().dropFirst() {
            XCTAssertLessThanOrEqual(idx.openEvents[window.offset - 1], window.element, file: file, line: line)
        }
        for window in idx.closeEvents.enumerated().dropFirst() {
            XCTAssertLessThanOrEqual(idx.closeEvents[window.offset - 1], window.element, file: file, line: line)
        }
        XCTAssertTrue(idx.openEvents.allSatisfy { $0 < source.count || source.isEmpty }, file: file, line: line)
    }

    // origin: core/crates/syntax/src/parser.rs::incremental_reparse_matches_fresh_for_random_edits
    func test_incremental_reparse_matches_fresh_for_random_edits() throws {
        var rng = SplitMix64(seed: 0x5EED_0001)
        let registry = LanguageRegistry.builtin()
        let parser = try registry.parser(.rust)
        let highlighter = try registry.highlighter(.rust)
        for run in 0..<64 {
            let prefix = rng.bytes(count: rng.int(0...31), alphabet: soupAlphabet)
            let removed = rng.bytes(count: rng.int(0...31), alphabet: soupAlphabet)
            let suffix = rng.bytes(count: rng.int(0...31), alphabet: soupAlphabet)
            let insertedBytes = rng.bytes(count: rng.int(0...31), alphabet: soupAlphabet)
            let oldSourceBytes = prefix + removed + suffix
            let oldSource = String(decoding: oldSourceBytes, as: UTF8.self)
            let inserted = String(decoding: insertedBytes, as: UTF8.self)
            let range = prefix.count..<(prefix.count + removed.count)
            let newSourceBytes = prefix + insertedBytes + suffix
            let newSource = String(decoding: newSourceBytes, as: UTF8.self)

            guard let oldTree = try parseBounded(parser, Array(oldSource.utf8)) else {
                XCTFail("old parse failed run \(run): old=\(oldSource)")
                continue
            }
            oldTree.editForReplacement(oldSource: Array(oldSource.utf8), range: range, inserted: Array(inserted.utf8))
            guard let incremental = try parseBounded(parser, newSourceBytes, oldTree: oldTree) else {
                XCTFail("incremental parse failed run \(run): new=\(newSource)")
                continue
            }
            guard let fresh = try parseBounded(parser, newSourceBytes) else {
                XCTFail("fresh parse failed run \(run): new=\(newSource)")
                continue
            }
            XCTAssertEqual(incremental.toSexp(), fresh.toSexp(), "run \(run) old=\(oldSource) new=\(newSource)")
            XCTAssertEqual(incremental.hasError, fresh.hasError)
            XCTAssertEqual(
                highlighter.highlightAll(incremental, newSourceBytes),
                highlighter.highlightAll(fresh, newSourceBytes)
            )
        }
    }

    // origin: core/crates/syntax/src/highlight.rs::arbitrary_bytes_keep_span_invariants
    func test_arbitrary_bytes_keep_span_invariants() throws {
        var rng = SplitMix64(seed: 0x5EED_0002)
        let registry = LanguageRegistry.builtin()
        let parser = try registry.parser(.rust)
        let highlighter = try registry.highlighter(.rust)
        for _ in 0..<96 {
            let data = rng.randomBytes(count: rng.int(0...255))
            let tree = try parser.parse(data)
            let spans = highlighter.highlightAll(tree, data)
            assertSpanInvariants(sourceLen: data.count, range: 0..<data.count, spans: spans)
        }
    }

    // origin: core/crates/syntax/src/highlight.rs::arbitrary_subranges_stay_clipped
    func test_arbitrary_subranges_stay_clipped() throws {
        var rng = SplitMix64(seed: 0x5EED_0003)
        let registry = LanguageRegistry.builtin()
        let parser = try registry.parser(.rust)
        let highlighter = try registry.highlighter(.rust)
        for _ in 0..<96 {
            let source = rng.bytes(count: rng.int(0...219), alphabet: soupAlphabet)
            let a = rng.int(0...219)
            let b = rng.int(0...219)
            let range = min(a, b)..<max(a, b)
            let tree = try parser.parse(source)
            let spans = highlighter.highlight(tree, source, range)
            assertSpanInvariants(sourceLen: source.count, range: range, spans: spans)
        }
    }

    // origin: core/crates/syntax/src/highlight.rs::ascii_soup_keeps_span_invariants
    func test_ascii_soup_keeps_span_invariants() throws {
        var rng = SplitMix64(seed: 0x5EED_0004)
        let registry = LanguageRegistry.builtin()
        let parser = try registry.parser(.rust)
        let highlighter = try registry.highlighter(.rust)
        for _ in 0..<96 {
            let source = rng.bytes(count: rng.int(0...199), alphabet: soupAlphabet)
            let tree = try parser.parse(source)
            let spans = highlighter.highlightAll(tree, source)
            assertSpanInvariants(sourceLen: source.count, range: 0..<source.count, spans: spans)
        }
    }

    // origin: core/crates/syntax/src/brackets.rs::arbitrary_bytes_keep_invariants
    func test_arbitrary_bytes_keep_invariants() {
        var rng = SplitMix64(seed: 0x5EED_0005)
        for _ in 0..<128 {
            let data = rng.randomBytes(count: rng.int(0...255))
            for language in Language.all {
                let idx = BracketIndex.build(data, language)
                assertBracketInvariants(data, idx)
            }
        }
    }

    // origin: core/crates/syntax/src/brackets.rs::soup_pairs_are_well_formed
    func test_soup_pairs_are_well_formed() {
        var rng = SplitMix64(seed: 0x5EED_0006)
        for _ in 0..<128 {
            let data = rng.bytes(count: rng.int(0...199), alphabet: bracketSoupAlphabet)
            for language in Language.all {
                let idx = BracketIndex.build(data, language)
                assertBracketInvariants(data, idx)
                for probe in [0, data.count / 2, data.count] {
                    let depth = idx.depthBefore(probe)
                    XCTAssertLessThanOrEqual(depth, idx.openEvents.count)
                }
            }
        }
    }

    // origin: core/crates/syntax/src/brackets.rs::balanced_soup_matches_fully
    func test_balanced_soup_matches_fully() {
        var rng = SplitMix64(seed: 0x5EED_0007)
        let openAlphabet: [UInt8] = [UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{")]
        for _ in 0..<128 {
            let opens = rng.bytes(count: rng.int(0...39), alphabet: openAlphabet)
            var text = "x"
            for open in opens {
                let kind = BracketKind.fromOpen(open)!
                text = String(UnicodeScalar(open)) + text + String(UnicodeScalar(kind.closeByte))
            }
            let idx = BracketIndex.build(Array(text.utf8), .rust)
            XCTAssertEqual(idx.pairs.count, opens.count)
            XCTAssertEqual(idx.openEvents.count, opens.count)
            for (i, pair) in idx.pairs.enumerated() {
                XCTAssertEqual(pair.depth, UInt32(i))
            }
        }
    }

    // origin: core/crates/syntax/src/fold.rs::arbitrary_bytes_keep_fold_invariants
    func test_arbitrary_bytes_keep_fold_invariants() throws {
        var rng = SplitMix64(seed: 0x5EED_0008)
        let registry = LanguageRegistry.builtin()
        let parser = try registry.parser(.rust)
        let folder = try registry.folder(.rust)
        for _ in 0..<64 {
            let data = rng.randomBytes(count: rng.int(0...255))
            for language in Language.all {
                let folds = foldRangesBestEffort(language, tree: nil, source: data)
                var previous: FoldRange?
                for fold in folds {
                    XCTAssertGreaterThan(fold.endRow, fold.startRow)
                    XCTAssertLessThanOrEqual(fold.endByte, data.count)
                    if let p = previous {
                        XCTAssertNotEqual(p, fold)
                    }
                    previous = fold
                }
            }
            let tree = try parser.parse(data)
            let folds = folder.foldRanges(tree, data)
            for fold in folds {
                XCTAssertGreaterThan(fold.endRow, fold.startRow)
                XCTAssertLessThanOrEqual(fold.endByte, data.count)
            }
        }
    }

    // origin: core/crates/syntax/src/indent.rs::arbitrary_text_never_panics
    func test_arbitrary_text_never_panics() {
        var rng = SplitMix64(seed: 0x5EED_0009)
        let textAlphabet = [
            "a", "b", " ", "\t", "{", "}", "(", ")", "[", "]", ":", "\\", "\"", "'", "#", "/",
            "é", "π", "中", "😀", "x", "0", "n", "f", "e", "l", "s", "i",
        ]
        for _ in 0..<96 {
            let length = rng.int(0...40)
            var text = ""
            text.reserveCapacity(length)
            for _ in 0..<length {
                text += textAlphabet[rng.int(0...textAlphabet.count - 1)]
            }
            let offset = rng.int(0...399)
            let language = Language.all[rng.int(0...Language.all.count - 1)]
            let opts = IndentOptions.forLanguage(language)
            let got = suggestIndent(source: text, byteOffset: offset, language: language, options: opts)
            XCTAssertTrue(got.allSatisfy { $0 == " " || $0 == "\t" }, "not indentation: \(got)")
            XCTAssertLessThanOrEqual(
                got.utf8.count,
                text.utf8.count + opts.unit.utf8.count * 4 + 16,
                "suggestion too long for \(text.debugDescription)"
            )
            let li = lineIndent(source: text, lineOffset: offset, language: language, options: opts)
            XCTAssertTrue(li.allSatisfy { $0 == " " || $0 == "\t" }, "line indent not whitespace: \(li)")
        }
    }

    // origin: core/crates/syntax/src/outline.rs::arbitrary_java_soup_keeps_invariants
    func test_arbitrary_java_soup_keeps_invariants() throws {
        var rng = SplitMix64(seed: 0x5EED_000A)
        let registry = LanguageRegistry.builtin()
        let outliner = try registry.outliner(.java)
        let parser = try registry.parser(.java)
        for _ in 0..<64 {
            let data = rng.randomBytes(count: rng.int(0...255))
            let tree = try parser.parse(data)
            let symbols = outliner.symbols(tree, data)
            var previous: (Int, Int)?
            for symbol in symbols {
                XCTAssertLessThanOrEqual(symbol.nameStartByte, symbol.nameEndByte)
                XCTAssertLessThanOrEqual(symbol.nameEndByte, symbol.endByte)
                XCTAssertLessThanOrEqual(symbol.endByte, data.count)
                if let p = previous {
                    XCTAssertTrue(
                        symbol.nameStartByte > p.0 || (symbol.nameStartByte == p.0 && symbol.startByte > p.1),
                        "not strictly sorted: \(symbol) after \(p)"
                    )
                }
                previous = (symbol.nameStartByte, symbol.startByte)
            }
        }
    }

    // origin: core/crates/syntax/src/incremental.rs::edit_sequence_matches_fresh
    func test_edit_sequence_matches_fresh() throws {
        let alphabet: [UInt8] = Array("fnletx01\"()[] \n".utf8)
        var rng = SplitMix64(seed: 0x5EED_000B)

        func check(seedText: [UInt8], edits: [(Int, Int, Int)], file: StaticString = #filePath, line: UInt = #line) throws {
            let initial = String(decoding: seedText, as: UTF8.self)
            let definition = LanguageRegistry.builtin().get(.rust)!
            let probe = try definition.parser()
            guard try parseBounded(probe, Array(initial.utf8)) != nil else {
                return
            }
            let session = try IncrementalSession(definition: definition)
            let parser = try definition.parser()
            try session.parseInitial(parser: parser, source: Array(initial.utf8), version: 0)
            let token = CancellationToken()
            var current = Array(initial.utf8)
            for (version, seeds) in edits.enumerated() {
                if current.isEmpty { break }
                let start = seeds.0 % (current.count + 1)
                let end = min(start + (seeds.1 % 5), current.count)
                if !isUTF8Boundary(current, start) || !isUTF8Boundary(current, end) {
                    continue
                }
                let insertLen = seeds.2 % 6
                var inserted: [UInt8] = []
                for i in 0..<insertLen {
                    inserted.append(alphabet[(seeds.2 + i * 7) % alphabet.count])
                }
                let edit = ByteEdit(range: start..<end, inserted: inserted)
                let newBytes = edit.applyTo(current)
                let job = session
                    .applyEdit(edit: edit, newSource: newBytes, newVersion: UInt64(version + 1), viewport: nil)
                    .withTimeout(.seconds(parseDeadlineSeconds))
                guard let result = job.run(parser: parser, highlighter: session.highlighter, token: token) else {
                    XCTFail("reparse exceeded deadline: new=\(String(decoding: newBytes, as: UTF8.self))", file: file, line: line)
                    return
                }
                XCTAssertEqual(session.commit(result), .applied, file: file, line: line)
                current = newBytes
            }
            guard let fresh = try parseBounded(parser, current) else { return }
            let committed = session.committedTree!
            XCTAssertEqual(committed.toSexp(), fresh.toSexp(), file: file, line: line)
            XCTAssertEqual(
                session.highlighter.highlightAll(committed, current),
                session.highlighter.highlightAll(fresh, current),
                file: file, line: line
            )
            let viaCache = session.highlightViewport(0..<current.count)
            XCTAssertEqual(
                viaCache,
                session.highlighter.highlightAll(fresh, current),
                file: file, line: line
            )
        }

        // Explicit example from the Rust test `.example(...)`.
        let explicitSeed: [UInt8] = [
            41, 32, 34, 34, 102, 48, 110, 108, 123, 40, 120, 61, 120, 48, 93, 61, 10, 32, 116, 34,
            10, 123, 93, 41, 59, 101, 91, 35, 101, 32, 116, 41,
        ]
        try check(seedText: explicitSeed, edits: [(18, 3, 8)])

        for _ in 0..<24 {
            let seedText = rng.bytes(count: rng.int(0...39), alphabet: soupAlphabet)
            let editCount = rng.int(0...5)
            var edits: [(Int, Int, Int)] = []
            for _ in 0..<editCount {
                edits.append((rng.int(0...39), rng.int(0...3), rng.int(0...9)))
            }
            try check(seedText: seedText, edits: edits)
        }
    }

    private func isUTF8Boundary(_ bytes: [UInt8], _ offset: Int) -> Bool {
        if offset <= 0 || offset >= bytes.count { return true }
        return (bytes[offset] & 0xC0) != 0x80
    }
}
