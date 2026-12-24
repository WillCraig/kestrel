import KestrelTestSupport
import XCTest

@testable import KestrelEditor

private enum UndoParityEdit: Equatable, UndoableEdit {
    case insert(pos: Int, ch: Character)
    case delete(pos: Int, ch: Character)
    func inverted() -> UndoParityEdit {
        switch self {
        case .insert(let pos, let ch): return .delete(pos: pos, ch: ch)
        case .delete(let pos, let ch): return .insert(pos: pos, ch: ch)
        }
    }
}

private func applyParityEdit(_ doc: inout [Character], _ edit: UndoParityEdit) {
    switch edit {
    case .insert(let pos, let ch): doc.insert(ch, at: pos)
    case .delete(let pos, let ch):
        let removed = doc.remove(at: pos)
        XCTAssertEqual(removed, ch)
    }
}

/// Ports the remaining branching/undo-tree tests
/// (core/crates/editor/src/undo.rs).
final class UndoParityTests: XCTestCase {
    private typealias Tree = UndoTree<UndoParityEdit, Int>

    private func ins(
        _ tree: inout Tree, _ doc: inout [Character], pos: Int, ch: Character,
        at: UInt64, opts: RecordOptions = .typing
    ) throws {
        let edit = UndoParityEdit.insert(pos: pos, ch: ch)
        applyParityEdit(&doc, edit)
        _ = try tree.record(
            edit, selectionBefore: pos, selectionAfter: pos + 1,
            atMs: at, options: opts)
    }

    private func applyStep(_ doc: inout [Character], _ step: UndoStep<UndoParityEdit, Int>) {
        for e in step.edits { applyParityEdit(&doc, e) }
    }

    // core/crates/editor/src/undo.rs::invert_roundtrips_through_apply
    func testInvertRoundtripsThroughApply() {
        var doc: [Character] = ["a", "b", "c"]
        let edit = UndoParityEdit.delete(pos: 1, ch: "b")
        applyParityEdit(&doc, edit)
        XCTAssertEqual(doc, ["a", "c"])
        applyParityEdit(&doc, edit.inverted())
        XCTAssertEqual(doc, ["a", "b", "c"])
        XCTAssertEqual(edit.inverted().inverted(), edit)
    }

    // core/crates/editor/src/undo.rs::record_inside_explicit_transaction_appends
    func testRecordInsideExplicitTransactionAppends() throws {
        var doc: [Character] = []
        var tree = Tree(initialSelection: 0)
        try tree.beginTransaction(selectionBefore: 0, atMs: 0)
        try ins(&tree, &doc, pos: 0, ch: "a", at: 5000, opts: .typing)
        try ins(&tree, &doc, pos: 1, ch: "b", at: 9000, opts: .standalone)
        let node = try tree.endTransaction(atMs: 9001)
        XCTAssertNotNil(node)
        XCTAssertEqual(tree.transaction(node!)?.edits.count, 2)
        assertTreeInvariants(tree)
    }

    // core/crates/editor/src/undo.rs::jump_earlier_later_and_by_time
    func testJumpEarlierLaterAndByTime() throws {
        var doc: [Character] = []
        var tree = Tree(initialSelection: 0)
        try ins(&tree, &doc, pos: 0, ch: "a", at: 100, opts: .standalone)
        let n1 = tree.currentNode
        try ins(&tree, &doc, pos: 1, ch: "b", at: 200, opts: .standalone)
        let n2 = tree.currentNode
        try ins(&tree, &doc, pos: 2, ch: "c", at: 300, opts: .standalone)
        let n3 = tree.currentNode

        XCTAssertEqual(tree.nodeAtOrBeforeTime(250), n2)
        XCTAssertEqual(tree.nodeAtOrBeforeTime(300), n3)
        XCTAssertEqual(tree.nodeAtOrBeforeTime(99), 0)

        var step = tree.jumpEarlier()!
        applyStep(&doc, step)
        XCTAssertEqual(step.to, n2)
        XCTAssertEqual(doc, ["a", "b"])
        step = tree.jumpToTime(100)!
        applyStep(&doc, step)
        XCTAssertEqual(step.to, n1)
        XCTAssertEqual(doc, ["a"])
        step = tree.jumpLater()!
        applyStep(&doc, step)
        XCTAssertEqual(step.to, n2)
        step = tree.jumpToTime(10_000)!
        applyStep(&doc, step)
        XCTAssertEqual(step.to, n3)
        XCTAssertNil(tree.jumpLater())
        assertTreeInvariants(tree)
    }

    // core/crates/editor/src/undo.rs::undo_redo_at_ends_return_none_and_selections_restore
    func testUndoRedoAtEndsReturnNoneAndSelectionsRestore() throws {
        var doc: [Character] = []
        var tree = Tree(initialSelection: 5)
        XCTAssertNil(tree.undo())
        XCTAssertNil(tree.redo())
        let edit = UndoParityEdit.insert(pos: 0, ch: "a")
        applyParityEdit(&doc, edit)
        _ = try tree.record(
            edit, selectionBefore: 5, selectionAfter: 1, atMs: 0,
            options: .standalone)
        try ins(&tree, &doc, pos: 1, ch: "b", at: 10, opts: .standalone)
        XCTAssertFalse(tree.canRedo)
        var step = tree.undo()!
        applyStep(&doc, step)
        XCTAssertEqual(step.selection, 1, "selection before second insert")
        XCTAssertTrue(tree.canRedo)
        step = tree.undo()!
        applyStep(&doc, step)
        XCTAssertEqual(step.selection, 5, "initial selection at root")
        XCTAssertNil(tree.undo())
        assertTreeInvariants(tree)
    }

    // core/crates/editor/src/undo.rs::pruning_by_edit_cap_keeps_single_huge_transaction
    func testPruningByEditCapKeepsSingleHugeTransaction() throws {
        let config = UndoConfig(maxTransactions: 10, maxEdits: 2, groupWindowMs: 300)
        var doc: [Character] = []
        var tree = Tree(initialSelection: 0, config: config)
        try ins(&tree, &doc, pos: 0, ch: "a", at: 0, opts: .standalone)
        try ins(&tree, &doc, pos: 1, ch: "b", at: 10, opts: .standalone)
        XCTAssertEqual(tree.editCount, 2)
        try tree.beginTransaction(selectionBefore: 2, atMs: 20)
        for i in 0..<3 {
            let edit = UndoParityEdit.insert(
                pos: 2 + i, ch: Character(UnicodeScalar(UInt8(ascii: "c") + UInt8(i))))
            applyParityEdit(&doc, edit)
            try tree.recordInTransaction(edit, selectionAfter: 3 + i, atMs: 21)
        }
        _ = try tree.endTransaction(atMs: 22)
        XCTAssertEqual(tree.editCount, 3, "single tx kept whole")
        XCTAssertEqual(tree.transactionCount, 1)
        XCTAssertTrue(tree.canUndo)
        assertTreeInvariants(tree)
    }

    // core/crates/editor/src/undo.rs::generic_over_selection_type
    func testGenericOverSelectionType() throws {
        var doc: [Character] = []
        var tree = UndoTree<UndoParityEdit, Set<Int>>(initialSelection: [0])
        let edit = UndoParityEdit.insert(pos: 0, ch: "a")
        applyParityEdit(&doc, edit)
        _ = try tree.record(
            edit, selectionBefore: [0], selectionAfter: [1], atMs: 0,
            options: .standalone)
        let step = tree.undo()!
        XCTAssertEqual(step.selection, [0])
        assertGenericTreeInvariants(tree)
    }

    // core/crates/editor/src/undo.rs::replay_matches_returned_steps
    func testReplayMatchesReturnedSteps() {
        var rng = SplitMix64(seed: 0xA11C_E5EED)
        for _ in 0..<64 {
            let ops = generateOps(&rng, maxOps: 40)
            let config = UndoConfig(
                maxTransactions: 1_000_000, maxEdits: 1_000_000,
                groupWindowMs: GROUP_WINDOW_MS)
            runUndoModel(ops, config: config, replay: true)
        }
    }

    // core/crates/editor/src/undo.rs::tight_caps_keep_invariants
    func testTightCapsKeepInvariants() {
        var rng = SplitMix64(seed: 0x7194_7CA9_55)
        for _ in 0..<64 {
            let ops = generateOps(&rng, maxOps: 40)
            let config = UndoConfig(
                maxTransactions: 8, maxEdits: 24,
                groupWindowMs: GROUP_WINDOW_MS)
            runUndoModel(ops, config: config, replay: false)
        }
    }

    private func assertTreeInvariants(_ tree: Tree) {
        let history = tree.history
        var txs = 0
        var edits = 0
        for id in history {
            guard let info = tree.nodeInfo(id) else { return XCTFail("missing node \(id)") }
            for child in info.children {
                XCTAssertTrue(tree.contains(child))
                XCTAssertEqual(tree.parentOf(child), id, "child parent link")
            }
            if let pref = info.preferredChild {
                XCTAssertTrue(info.children.contains(pref), "preferred is a child")
            }
            if let tx = tree.transaction(id) {
                txs += 1
                edits += tx.edits.count
                XCTAssertEqual(tx.selectionAfter, info.selectionAfter)
                XCTAssertEqual(tx.createdAtMs, info.createdAtMs)
            } else {
                XCTAssertEqual(info.editCount, 0)
            }
            XCTAssertEqual(info.editCount, tree.transaction(id)?.edits.count ?? 0)
        }
        XCTAssertEqual(txs, tree.transactionCount, "tx counter")
        XCTAssertEqual(edits, tree.editCount, "edit counter")
        if let path = tree.pathFromRoot(tree.currentNode) {
            XCTAssertEqual(path.first, tree.rootNode)
            XCTAssertEqual(path.last, tree.currentNode)
        } else {
            XCTFail("current node not on tree")
        }
        XCTAssertEqual(tree.nodeCount, history.count)
        assertGenericTreeInvariants(tree)
    }

    private func assertGenericTreeInvariants<S: Equatable>(_ tree: UndoTree<UndoParityEdit, S>) {
        let history = tree.history
        var txs = 0
        var edits = 0
        for id in history {
            guard let info = tree.nodeInfo(id) else { return XCTFail("missing node \(id)") }
            for child in info.children {
                XCTAssertTrue(tree.contains(child))
                XCTAssertEqual(tree.parentOf(child), id)
            }
            if let pref = info.preferredChild {
                XCTAssertTrue(info.children.contains(pref))
            }
            if let tx = tree.transaction(id) {
                txs += 1
                edits += tx.edits.count
                XCTAssertEqual(tx.selectionAfter, info.selectionAfter)
                XCTAssertEqual(tx.createdAtMs, info.createdAtMs)
            } else {
                XCTAssertEqual(info.editCount, 0)
            }
            XCTAssertEqual(info.editCount, tree.transaction(id)?.edits.count ?? 0)
        }
        XCTAssertEqual(txs, tree.transactionCount)
        XCTAssertEqual(edits, tree.editCount)
        if let path = tree.pathFromRoot(tree.currentNode) {
            XCTAssertEqual(path.first, tree.rootNode)
            XCTAssertEqual(path.last, tree.currentNode)
        } else {
            XCTFail("current node not on tree")
        }
    }

    private enum UndoOp {
        case insert(pos: Int, ch: Int, dt: Int, typing: Bool, jump: Bool)
        case delete(pos: Int, dt: Int)
        case explicit(pos: Int, ch: Int, n: Int, dt: Int)
        case undo
        case redo
        case flush
        case jumpEarlier
        case jumpLater
        case jumpToIndex(Int)
    }

    private func generateOps(_ rng: inout SplitMix64, maxOps: Int) -> [UndoOp] {
        let count = Int(rng.next() % UInt64(maxOps + 1))
        var ops: [UndoOp] = []
        for _ in 0..<count {
            switch Int(rng.next() % 9) {
            case 0:
                ops.append(
                    .insert(
                        pos: Int(rng.next() % 256), ch: Int(rng.next() % 256),
                        dt: Int(rng.next() % 401), typing: rng.next() % 2 == 1,
                        jump: rng.next() % 2 == 1))
            case 1:
                ops.append(.delete(pos: Int(rng.next() % 256), dt: Int(rng.next() % 401)))
            case 2:
                ops.append(
                    .explicit(
                        pos: Int(rng.next() % 256), ch: Int(rng.next() % 256),
                        n: Int(rng.next() % 3) + 1, dt: Int(rng.next() % 401)))
            case 3: ops.append(.undo)
            case 4: ops.append(.redo)
            case 5: ops.append(.flush)
            case 6: ops.append(.jumpEarlier)
            case 7: ops.append(.jumpLater)
            default: ops.append(.jumpToIndex(Int(rng.next() % 256)))
            }
        }
        return ops
    }

    private func charOf(_ byte: Int) -> Character {
        Character(UnicodeScalar(UInt8(ascii: "a") + UInt8(byte % 26)))
    }

    private func runUndoModel(_ ops: [UndoOp], config: UndoConfig, replay: Bool) {
        var doc: [Character] = []
        var tree = Tree(initialSelection: 0, config: config)
        var sel = 0
        var now: UInt64 = 0

        func applyStep(_ step: UndoStep<UndoParityEdit, Int>) {
            for e in step.edits { applyParityEdit(&doc, e) }
        }
        for (i, op) in ops.enumerated() {
            switch op {
            case .insert(let pos, let ch, let dt, let typing, let jump):
                now += UInt64(dt)
                let p = pos % (doc.count + 1)
                let c = charOf(ch)
                let edit = UndoParityEdit.insert(pos: p, ch: c)
                applyParityEdit(&doc, edit)
                let opts: RecordOptions
                if typing {
                    opts = jump ? .typingAfterJump : .typing
                } else {
                    opts = .standalone
                }
                XCTAssertNoThrow(
                    try tree.record(
                        edit, selectionBefore: sel, selectionAfter: p + 1,
                        atMs: now, options: opts))
                sel = p + 1
            case .delete(let pos, let dt):
                now += UInt64(dt)
                if !doc.isEmpty {
                    let p = pos % doc.count
                    let edit = UndoParityEdit.delete(pos: p, ch: doc[p])
                    applyParityEdit(&doc, edit)
                    XCTAssertNoThrow(
                        try tree.record(
                            edit, selectionBefore: sel, selectionAfter: p,
                            atMs: now, options: .standalone))
                    sel = p
                }
            case .explicit(let pos, let ch, let n, let dt):
                now += UInt64(dt)
                let c = charOf(ch)
                XCTAssertNoThrow(try tree.beginTransaction(selectionBefore: sel, atMs: now))
                for k in 0..<n {
                    let p = (pos + k) % (doc.count + 1)
                    let edit = UndoParityEdit.insert(pos: p, ch: c)
                    applyParityEdit(&doc, edit)
                    XCTAssertNoThrow(
                        try tree.recordInTransaction(
                            edit, selectionAfter: p + 1,
                            atMs: now))
                    sel = p + 1
                }
                _ = try? tree.endTransaction(atMs: now)
            case .undo:
                let docBefore = doc
                let selBefore = sel
                if let step = tree.undo() {
                    applyStep(step)
                    sel = step.selection
                    XCTAssertEqual(sel, tree.selectionAt(step.to), "op \(i): undo selection")
                    if let back = tree.redo() {
                        applyStep(back)
                        XCTAssertEqual(doc, docBefore, "op \(i) redo roundtrip doc")
                        XCTAssertEqual(back.selection, selBefore, "op \(i) redo sel")
                        if let again = tree.undo() {
                            applyStep(again)
                            sel = again.selection
                        }
                    }
                }
            case .redo:
                let docBefore = doc
                if let step = tree.redo() {
                    applyStep(step)
                    sel = step.selection
                    XCTAssertEqual(sel, tree.selectionAt(step.to), "op \(i): redo selection")
                    if let back = tree.undo() {
                        applyStep(back)
                        XCTAssertEqual(doc, docBefore, "op \(i) undo roundtrip doc")
                        if let again = tree.redo() {
                            applyStep(again)
                            sel = again.selection
                        }
                    }
                }
            case .flush:
                _ = tree.flushPending()
            case .jumpEarlier:
                if let step = tree.jumpEarlier() {
                    applyStep(step)
                    sel = step.selection
                }
            case .jumpLater:
                if let step = tree.jumpLater() {
                    applyStep(step)
                    sel = step.selection
                }
            case .jumpToIndex(let idx):
                _ = tree.flushPending()
                let history = tree.history
                if !history.isEmpty {
                    let target = history[idx % history.count]
                    do {
                        let step = try tree.jumpTo(target)
                        applyStep(step)
                        sel = step.selection
                    } catch let error as UndoError {
                        if case UndoError.prunedNode = error {
                            // tolerated under tight caps
                        } else {
                            XCTFail("op \(i): unexpected jump error: \(error)")
                        }
                    } catch {
                        XCTFail("op \(i): unexpected jump error: \(error)")
                    }
                }
            }
            assertTreeInvariants(tree)
            XCTAssertLessThanOrEqual(
                tree.transactionCount, config.maxTransactions,
                "op \(i): tx cap")
            if tree.pendingEditCount == 0 {
                XCTAssertEqual(
                    sel, tree.selectionAt(tree.currentNode),
                    "op \(i): selection at current node")
            }
            if replay {
                let path = tree.pathFromRoot(tree.currentNode)!
                var expected: [Character] = []
                for id in path {
                    if let tx = tree.transaction(id) {
                        for e in tx.edits {
                            applyParityEdit(&expected, e)
                        }
                    }
                }
                for e in tree.pendingEdits {
                    applyParityEdit(&expected, e)
                }
                XCTAssertEqual(doc, expected, "op \(i) replay")
            }
        }
    }
}
