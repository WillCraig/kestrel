import KestrelBuffer
import KestrelSyntax
import KestrelTestSupport
import XCTest

@testable import KestrelEditor

private let robustnessAlphabet: [Character] = ["a", "b", " ", "x", "é", "\n", "\t", "e", "€"]

private enum RobustOp {
    case insert(String)
    case paste(String)
    case backspace
    case deleteForward
    case insertNewline
    case move(Motion)
    case setSelections([(UInt16, UInt16)], Bool)
    case undo
    case redo
    case flush
    case reseed(String)
    case highlights([(UInt16, UInt16)])
}

private func robustnessSmallText(_ rng: inout SplitMix64) -> String {
    let n = Int(rng.next() % 24)
    var s = ""
    for _ in 0..<n {
        s.append(robustnessAlphabet[Int(rng.next() % UInt64(robustnessAlphabet.count))])
    }
    return s
}

private func robustnessInsertText(_ rng: inout SplitMix64) -> String {
    let n = Int(rng.next() % 5)
    var s = ""
    for _ in 0..<n {
        s.append(robustnessAlphabet[Int(rng.next() % UInt64(robustnessAlphabet.count))])
    }
    return s
}

private func robustnessMotion(_ rng: inout SplitMix64) -> Motion {
    let kind: WordKind = rng.next() % 2 == 0 ? .word : .subword
    switch Int(rng.next() % 17) {
    case 0: return .graphemeLeft
    case 1: return .graphemeRight
    case 2: return .wordForward(.word)
    case 3: return .wordBackward(.word)
    case 4: return .wordEnd(.word)
    case 5: return .wordForward(kind)
    case 6: return .wordBackward(kind)
    case 7: return .wordEnd(kind)
    case 8: return .lineStart
    case 9: return .smartLineStart
    case 10: return .lineEnd
    case 11: return .paragraphForward
    case 12: return .paragraphBackward
    case 13: return .documentStart
    case 14: return .documentEnd
    case 15: return .up
    default: return .down
    }
}

private func robustnessPairs(_ rng: inout SplitMix64) -> [(UInt16, UInt16)] {
    let n = Int(rng.next() % 4)
    var out: [(UInt16, UInt16)] = []
    for _ in 0..<n {
        let a = UInt16(truncatingIfNeeded: rng.next())
        let b = UInt16(truncatingIfNeeded: rng.next())
        out.append((a, b))
    }
    return out
}

private func robustnessOp(_ rng: inout SplitMix64) -> RobustOp {
    switch Int(rng.next() % 12) {
    case 0: return .insert(robustnessInsertText(&rng))
    case 1: return .paste(robustnessInsertText(&rng))
    case 2: return .backspace
    case 3: return .deleteForward
    case 4: return .insertNewline
    case 5: return .move(robustnessMotion(&rng))
    case 6: return .setSelections(robustnessPairs(&rng), rng.next() % 2 == 1)
    case 7: return .undo
    case 8: return .redo
    case 9: return .flush
    case 10: return .reseed(robustnessSmallText(&rng))
    default: return .highlights(robustnessPairs(&rng))
    }
}

private func robustnessAssertInvariants(
    _ editor: Editor, _ ctx: String,
    file: StaticString = #filePath, line: UInt = #line
) {
    let len = editor.buffer.lenChars
    let sels = editor.selections.asSlice
    var prevEnd: Int? = nil
    for sel in sels {
        XCTAssertTrue(
            sel.anchor <= len && sel.head <= len,
            "\(ctx): selection \(sel) out of bounds for len \(len)", file: file, line: line)
        if let pe = prevEnd {
            XCTAssertGreaterThan(
                sel.start, pe,
                "\(ctx): selections not strictly separated: \(sel) after end \(pe)",
                file: file, line: line)
        }
        prevEnd = sel.end
    }
}

private func robustnessRunSequence(
    initial: String, ops: [RobustOp], wrap: Bool,
    indent: Language?
) throws {
    let config = EditorConfig(
        undo: UndoConfig(maxTransactions: 1_000_000, maxEdits: 1_000_000, groupWindowMs: 500),
        wrapEnabled: wrap)
    let editor = Editor.withConfig(Buffer.fromText(initial), config)
    if let language = indent { editor.setIndentLanguage(language) }
    var baseline = initial
    let viewport = Viewport(0, 8, 120)
    _ = editor.frame(viewport)
    let widths: [Float] = [90, 0, 1, .nan, .infinity, 1e30, 12.5]

    for (i, op) in ops.enumerated() {
        let ctx = "op \(i): \(op)"
        switch op {
        case .insert(let s):
            _ = try editor.handle(.insertText(s))
        case .paste(let s):
            _ = try editor.handle(.paste(s))
        case .backspace:
            _ = try editor.handle(.backspace)
        case .deleteForward:
            _ = try editor.handle(.deleteForward)
        case .insertNewline:
            _ = try editor.handle(.insertNewline)
        case .move(let motion):
            _ = try editor.handle(.move(motion))
        case .setSelections(let raw, let allowEmpty):
            let len = editor.buffer.lenChars
            var set = SelectionSet()
            for (a, h) in raw {
                set.add(Selection(anchor: Int(a) % (len + 1), head: Int(h) % (len + 1)))
            }
            if set.isEmpty && !allowEmpty { set.add(.cursor(0)) }
            _ = try editor.handle(.setSelections(set))
        case .undo:
            _ = try editor.handle(.undo)
        case .redo:
            _ = try editor.handle(.redo)
        case .flush:
            editor.flushUndoGroup()
        case .highlights(let raw):
            let len = editor.buffer.lenChars
            // Swift Range cannot be reversed; normalize endpoints to keep
            // valid spans while preserving the stale/out-of-range property.
            let spans: [KestrelEditor.HighlightSpan] = raw.map { a, h in
                let lo = Int(a) % (len + 2)
                let hi = Int(h) % (len + 2)
                return KestrelEditor.HighlightSpan.new(min(lo, hi)..<max(lo, hi), 0x1122_3344)
            }
            editor.setHighlights(spans)
        case .reseed(let s):
            baseline = s
            editor.reseed(Buffer.fromText(s))
        }
        robustnessAssertInvariants(editor, ctx)
        let vp = Viewport(i % 3, 6, widths[i % widths.count])
        _ = editor.frame(vp)
        robustnessAssertInvariants(editor, ctx)
    }

    editor.flushUndoGroup()
    while editor.canRedo { _ = try editor.handle(.redo) }
    let finalText = editor.buffer.text

    var guardCount = 0
    while editor.canUndo {
        _ = try editor.handle(.undo)
        guardCount += 1
        XCTAssertLessThanOrEqual(guardCount, 10_000, "undo-all did not terminate")
        robustnessAssertInvariants(editor, "undo-all")
    }
    XCTAssertEqual(editor.buffer.text, baseline, "undo-all must restore the original text")
    guardCount = 0
    while editor.canRedo {
        _ = try editor.handle(.redo)
        guardCount += 1
        XCTAssertLessThanOrEqual(guardCount, 10_000, "redo-all did not terminate")
        robustnessAssertInvariants(editor, "redo-all")
    }
    XCTAssertEqual(editor.buffer.text, finalText, "redo-all must reproduce the final text")
}

/// Ports core/crates/editor/tests/robustness_proptest.rs.
final class RobustnessPropertyTests: XCTestCase {
    // core/crates/editor/tests/robustness_proptest.rs::random_sequences_keep_invariants
    func testRandomSequencesKeepInvariants() throws {
        // Explicit Rust examples.
        try robustnessRunSequence(
            initial: "", ops: [.insert("a"), .undo], wrap: false, indent: nil)
        try robustnessRunSequence(
            initial: "\n\na",
            ops: [
                .insert("a"), .move(.wordEnd(.word)), .move(.graphemeRight), .backspace,
                .backspace, .backspace, .backspace, .insert(""),
            ],
            wrap: false, indent: nil)
        var rng = SplitMix64(seed: 0x5081_15_7EED_0001)
        for _ in 0..<40 {
            let initial = robustnessSmallText(&rng)
            let count = Int(rng.next() % 31)
            var ops: [RobustOp] = []
            for _ in 0..<count { ops.append(robustnessOp(&rng)) }
            try robustnessRunSequence(initial: initial, ops: ops, wrap: false, indent: nil)
        }
    }

    // core/crates/editor/tests/robustness_proptest.rs::random_sequences_with_wrap_keep_invariants
    func testRandomSequencesWithWrapKeepInvariants() throws {
        var rng = SplitMix64(seed: 0x5081_15_7EED_0002)
        for _ in 0..<40 {
            let initial = robustnessSmallText(&rng)
            let count = Int(rng.next() % 31)
            var ops: [RobustOp] = []
            for _ in 0..<count { ops.append(robustnessOp(&rng)) }
            try robustnessRunSequence(initial: initial, ops: ops, wrap: true, indent: nil)
        }
    }

    // core/crates/editor/tests/robustness_proptest.rs::random_sequences_with_indent_language_keep_invariants
    func testRandomSequencesWithIndentLanguageKeepInvariants() throws {
        let languages: [Language] = [
            .rust, .python, .swift, .java, .c, .cpp, .typeScript, .tsx, .blood,
        ]
        var rng = SplitMix64(seed: 0x5081_15_7EED_0003)
        for _ in 0..<40 {
            let initial = robustnessSmallText(&rng)
            let count = Int(rng.next() % 31)
            var ops: [RobustOp] = []
            for _ in 0..<count { ops.append(robustnessOp(&rng)) }
            let language = languages[Int(rng.next() % UInt64(languages.count))]
            let wrap = rng.next() % 2 == 1
            try robustnessRunSequence(initial: initial, ops: ops, wrap: wrap, indent: language)
        }
    }
}
