import KestrelBuffer
import KestrelTestSupport
import XCTest

@testable import KestrelEditor

private let bufferTearAlphabet: [Character] = ["a", "b", " ", "x", "é", "€", "😀", "\n", "\t"]

private func bufferTearText(_ rng: inout SplitMix64, maxChars: Int) -> String {
    let n = Int(rng.next() % UInt64(maxChars + 1))
    var s = ""
    for _ in 0..<n {
        s.append(bufferTearAlphabet[Int(rng.next() % UInt64(bufferTearAlphabet.count))])
    }
    return s
}

private enum BufferTearEdit {
    case insert(at: Int, text: String)
    case delete(at: Int, len: Int)
    case replace(at: Int, len: Int, text: String)
}

private enum BufferTearScript {
    case edit(BufferTearEdit)
    case undo
    case redo
}

private func bufferTearEditOp(_ rng: inout SplitMix64) -> BufferTearEdit {
    switch Int(rng.next() % 3) {
    case 0:
        return .insert(at: Int(rng.next() % 65), text: bufferTearText(&rng, maxChars: 8))
    case 1:
        return .delete(at: Int(rng.next() % 65), len: Int(rng.next() % 17))
    default:
        return .replace(
            at: Int(rng.next() % 65), len: Int(rng.next() % 17),
            text: bufferTearText(&rng, maxChars: 8))
    }
}

private func bufferTearScriptOp(_ rng: inout SplitMix64) -> BufferTearScript {
    switch Int(rng.next() % 3) {
    case 0: return .edit(bufferTearEditOp(&rng))
    case 1: return .undo
    default: return .redo
    }
}

private func bufferTearCharCount(_ s: String) -> Int { s.unicodeScalars.count }

private func bufferTearResolve(_ op: BufferTearEdit, len: Int) -> (Int, Int, String) {
    switch op {
    case .insert(let at, let text):
        let start = min(at, len)
        return (start, start, text)
    case .delete(let at, let del):
        let start = min(at, len)
        let end = min(start + del, len)
        return (start, end, "")
    case .replace(let at, let del, let text):
        let start = min(at, len)
        let end = min(start + del, len)
        return (start, end, text)
    }
}

private func bufferTearOracleReplace(_ s: inout String, _ start: Int, _ end: Int, _ text: String) {
    var scalars = Array(s.unicodeScalars)
    let lo = min(max(0, start), scalars.count)
    let hi = min(max(lo, end), scalars.count)
    scalars.replaceSubrange(lo..<hi, with: text.unicodeScalars)
    s = String(String.UnicodeScalarView(scalars))
}

private func bufferTearEditor(_ initial: String, groupWindowMs: UInt64) -> Editor {
    let config = EditorConfig(
        undo: UndoConfig(
            maxTransactions: 1_000_000, maxEdits: 1_000_000,
            groupWindowMs: groupWindowMs))
    return Editor.withConfig(Buffer.fromText(initial), config)
}

private func bufferTearRunStandalone(initial: String, ops: [BufferTearScript]) throws {
    let editor = bufferTearEditor(initial, groupWindowMs: 1_000_000)
    var oracle = initial
    var undoStack: [String] = []
    var redoStack: [String] = []

    for (i, op) in ops.enumerated() {
        switch op {
        case .edit(let edit):
            let len = bufferTearCharCount(oracle)
            let (start, end, text) = bufferTearResolve(edit, len: len)
            let noop = start == end && text.isEmpty
            let newLen = len - (end - start) + bufferTearCharCount(text)
            let cursor = min(start + bufferTearCharCount(text), newLen)
            let before = oracle
            let outcome = try editor.applyReplaceRange(
                start..<end, text, selectionsAfter: SelectionSet([.cursor(cursor)]),
                groupableTyping: false)
            XCTAssertEqual(
                outcome.bufferChanged, !noop,
                "op \(i) \(edit): buffer_changed must be !noop")
            if noop {
                XCTAssertEqual(oracle, before, "noop must not change the oracle")
                XCTAssertEqual(editor.buffer.text, oracle, "op \(i): noop changed buffer")
            } else {
                undoStack.append(oracle)
                redoStack.removeAll()
                bufferTearOracleReplace(&oracle, start, end, text)
                XCTAssertEqual(
                    editor.buffer.text, oracle,
                    "op \(i) \(edit): buffer diverged from oracle")
                XCTAssertEqual(
                    editor.buffer.lenChars, bufferTearCharCount(oracle),
                    "op \(i): char length diverged from oracle")
            }
        case .undo:
            XCTAssertEqual(
                editor.canUndo, !undoStack.isEmpty,
                "op \(i) Undo: can_undo disagrees with oracle history")
            _ = try editor.handle(.undo)
            if let prev = undoStack.popLast() {
                let cur = oracle
                oracle = prev
                redoStack.append(cur)
            }
            XCTAssertEqual(editor.buffer.text, oracle, "op \(i) Undo: buffer diverged")
        case .redo:
            XCTAssertEqual(
                editor.canRedo, !redoStack.isEmpty,
                "op \(i) Redo: can_redo disagrees with oracle history")
            _ = try editor.handle(.redo)
            if let next = redoStack.popLast() {
                let cur = oracle
                oracle = next
                undoStack.append(cur)
            }
            XCTAssertEqual(editor.buffer.text, oracle, "op \(i) Redo: buffer diverged")
        }
    }

    editor.flushUndoGroup()
    while editor.canRedo {
        _ = try editor.handle(.redo)
        if let next = redoStack.popLast() {
            let cur = oracle
            oracle = next
            undoStack.append(cur)
        }
    }
    let finalText = oracle
    XCTAssertEqual(editor.buffer.text, finalText, "redo-to-tip diverged from oracle")

    var undoSteps = 0
    while editor.canUndo {
        _ = try editor.handle(.undo)
        undoSteps += 1
        XCTAssertLessThanOrEqual(undoSteps, 10_000, "undo-all did not terminate")
        if let prev = undoStack.popLast() {
            let cur = oracle
            oracle = prev
            redoStack.append(cur)
        }
    }
    XCTAssertTrue(undoStack.isEmpty, "undo-all left oracle history behind")
    XCTAssertEqual(editor.buffer.text, initial, "undo-all must restore the initial text")
    XCTAssertEqual(editor.buffer.text, oracle)

    var redoSteps = 0
    while editor.canRedo {
        _ = try editor.handle(.redo)
        redoSteps += 1
        XCTAssertLessThanOrEqual(redoSteps, 10_000, "redo-all did not terminate")
        if let next = redoStack.popLast() {
            let cur = oracle
            oracle = next
            undoStack.append(cur)
        }
    }
    XCTAssertEqual(redoSteps, undoSteps, "redo-all step count must match undo-all")
    XCTAssertEqual(editor.buffer.text, finalText, "redo-all must reproduce final text")
    XCTAssertEqual(editor.buffer.text, oracle)
}

private func bufferTearRunGrouped(initial: String, edits: [BufferTearEdit]) throws {
    let editor = bufferTearEditor(initial, groupWindowMs: 1_000_000)
    var oracle = initial
    var effective = 0
    for (i, edit) in edits.enumerated() {
        let len = bufferTearCharCount(oracle)
        let (start, end, text) = bufferTearResolve(edit, len: len)
        let noop = start == end && text.isEmpty
        let newLen = len - (end - start) + bufferTearCharCount(text)
        let cursor = min(start + bufferTearCharCount(text), newLen)
        let outcome = try editor.applyReplaceRange(
            start..<end, text, selectionsAfter: SelectionSet([.cursor(cursor)]),
            groupableTyping: true)
        XCTAssertEqual(
            outcome.bufferChanged, !noop,
            "op \(i) \(edit): buffer_changed must be !noop")
        if !noop {
            bufferTearOracleReplace(&oracle, start, end, text)
            effective += 1
        }
        XCTAssertEqual(
            editor.buffer.text, oracle,
            "op \(i) \(edit): buffer diverged from oracle")
        XCTAssertEqual(
            editor.buffer.lenChars, bufferTearCharCount(oracle),
            "op \(i): char length diverged from oracle")
    }
    editor.flushUndoGroup()
    let finalText = oracle

    var undoSteps = 0
    while editor.canUndo {
        _ = try editor.handle(.undo)
        undoSteps += 1
        XCTAssertLessThanOrEqual(undoSteps, 10_000, "undo-all did not terminate")
    }
    XCTAssertEqual(editor.buffer.text, initial, "undo-all must restore the initial text")
    XCTAssertEqual(
        undoSteps, effective > 0 ? 1 : 0,
        "all \(effective) effective groupable edits must coalesce into one transaction")

    var redoSteps = 0
    while editor.canRedo {
        _ = try editor.handle(.redo)
        redoSteps += 1
        XCTAssertLessThanOrEqual(redoSteps, 10_000, "redo-all did not terminate")
    }
    XCTAssertEqual(editor.buffer.text, finalText, "redo-all must reproduce the final text")
    XCTAssertEqual(redoSteps, undoSteps, "redo-all step count must match undo-all")
}

/// Ports core/crates/editor/tests/buffer_undo_tear.rs.
final class BufferUndoTearParityTests: XCTestCase {
    // core/crates/editor/tests/buffer_undo_tear.rs::buffer_edits_and_undo_redo_match_string_oracle
    func testBufferEditsAndUndoRedoMatchStringOracle() throws {
        var rng = SplitMix64(seed: 0xB0FF_E2_50A7_0001)
        for _ in 0..<48 {
            let initial = bufferTearText(&rng, maxChars: 24)
            let count = Int(rng.next() % 25)
            var ops: [BufferTearScript] = []
            for _ in 0..<count { ops.append(bufferTearScriptOp(&rng)) }
            try bufferTearRunStandalone(initial: initial, ops: ops)
        }
    }

    // core/crates/editor/tests/buffer_undo_tear.rs::grouped_typing_edits_match_oracle_and_undo_redo_endpoints
    func testGroupedTypingEditsMatchOracleAndUndoRedoEndpoints() throws {
        var rng = SplitMix64(seed: 0xB0FF_E2_50A7_0002)
        for _ in 0..<48 {
            let initial = bufferTearText(&rng, maxChars: 24)
            let count = Int(rng.next() % 21)
            var ops: [BufferTearEdit] = []
            for _ in 0..<count { ops.append(bufferTearEditOp(&rng)) }
            try bufferTearRunGrouped(initial: initial, edits: ops)
        }
    }
}
