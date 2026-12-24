import XCTest

@testable import KestrelBuffer

final class AnchorTests: XCTestCase {
    // Port of anchor.rs hand-computed semantics tests.
    // core/crates/buffer/src/anchor.rs::insert_before_anchor_shifts_both_biases
    func testInsertBeforeAnchorShiftsBothBiases() {
        var b = Buffer.fromText("abcd")
        let left = b.anchorAt(3, bias: .left)
        let right = b.anchorAt(3, bias: .right)
        b.insert(at: 1, "XY")
        XCTAssertEqual(left.resolve(b), 5)
        XCTAssertEqual(right.resolve(b), 5)
    }

    // core/crates/buffer/src/anchor.rs::insert_after_anchor_leaves_it
    func testInsertAfterAnchorLeavesIt() {
        var b = Buffer.fromText("abcd")
        let left = b.anchorAt(1, bias: .left)
        let right = b.anchorAt(1, bias: .right)
        b.insert(at: 3, "XY")
        XCTAssertEqual(left.resolve(b), 1)
        XCTAssertEqual(right.resolve(b), 1)
    }

    // core/crates/buffer/src/anchor.rs::insert_at_anchor_respects_bias
    func testInsertAtAnchorRespectsBias() {
        var b = Buffer.fromText("abcd")
        let left = b.anchorAt(2, bias: .left)
        let right = b.anchorAt(2, bias: .right)
        b.insert(at: 2, "XY")
        XCTAssertEqual(b.text, "abXYcd")
        XCTAssertEqual(left.resolve(b), 2)
        XCTAssertEqual(right.resolve(b), 4)
    }

    // core/crates/buffer/src/anchor.rs::delete_before_anchor_shifts_it_back
    func testDeleteBeforeAnchorShiftsItBack() {
        var b = Buffer.fromText("abcdef")
        let left = b.anchorAt(5, bias: .left)
        let right = b.anchorAt(5, bias: .right)
        b.delete(1..<3)
        XCTAssertEqual(left.resolve(b), 3)
        XCTAssertEqual(right.resolve(b), 3)
    }

    // core/crates/buffer/src/anchor.rs::delete_after_anchor_leaves_it
    func testDeleteAfterAnchorLeavesIt() {
        var b = Buffer.fromText("abcdef")
        let a = b.anchorAt(1, bias: .left)
        b.delete(3..<5)
        XCTAssertEqual(a.resolve(b), 1)
    }

    // core/crates/buffer/src/anchor.rs::delete_containing_anchor_collapses_to_deletion_start
    func testDeleteContainingAnchorCollapsesToStart() {
        var b = Buffer.fromText("abcdefgh")
        let insideLeft = b.anchorAt(4, bias: .left)
        let insideRight = b.anchorAt(4, bias: .right)
        let atStart = b.anchorAt(2, bias: .right)
        let atEnd = b.anchorAt(6, bias: .left)
        b.delete(2..<6)
        XCTAssertEqual(b.text, "abgh")
        XCTAssertEqual(insideLeft.resolve(b), 2)
        XCTAssertEqual(insideRight.resolve(b), 2)
        XCTAssertEqual(atStart.resolve(b), 2)
        XCTAssertEqual(atEnd.resolve(b), 2)
    }

    // core/crates/buffer/src/anchor.rs::replace_via_delete_then_insert_uses_bias_at_insert
    func testReplaceViaDeleteThenInsertUsesBiasAtInsert() {
        var b = Buffer.fromText("hello world")
        let leftAtEnd = b.anchorAt(7, bias: .left)
        let rightAtEnd = b.anchorAt(7, bias: .right)
        b.delete(6..<9)
        b.insert(at: 6, "XY")
        XCTAssertEqual(leftAtEnd.resolve(b), 6)
        XCTAssertEqual(rightAtEnd.resolve(b), 8)
    }

    // core/crates/buffer/src/anchor.rs::anchors_at_buffer_edges
    func testAnchorsAtBufferEdges() {
        var b = Buffer.fromText("abc")
        let startLeft = b.anchorAt(0, bias: .left)
        let startRight = b.anchorAt(0, bias: .right)
        let endLeft = b.anchorAt(3, bias: .left)
        let endRight = b.anchorAt(3, bias: .right)
        b.insert(at: 0, "X")
        XCTAssertEqual(startLeft.resolve(b), 0)
        XCTAssertEqual(startRight.resolve(b), 1)
        XCTAssertEqual(endLeft.resolve(b), 4)
        XCTAssertEqual(endRight.resolve(b), 4)
        b.insert(at: 4, "Y")
        XCTAssertEqual(endLeft.resolve(b), 4)
        XCTAssertEqual(endRight.resolve(b), 5)
        XCTAssertEqual(b.text, "XabcY")
    }

    // core/crates/buffer/src/anchor.rs::sequential_edits_replay_in_order
    func testSequentialEditsReplayInOrder() {
        var b = Buffer.fromText("the quick brown fox")
        let fox = b.anchorAt(16, bias: .left)
        b.insert(at: 0, "say: ")
        XCTAssertEqual(fox.resolve(b), 21)
        b.delete(0..<5)
        XCTAssertEqual(fox.resolve(b), 16)
        b.insert(at: 16, "red ")
        XCTAssertEqual(fox.resolve(b), 16)
        XCTAssertEqual(b.slice(16..<b.lenChars), "red fox")
        b.delete(4..<10)
        XCTAssertEqual(fox.resolve(b), 10)
        XCTAssertEqual(b.slice(10..<b.lenChars), "red fox")
    }

    // core/crates/buffer/src/anchor.rs::anchor_created_mid_history_ignores_earlier_edits
    func testAnchorCreatedMidHistoryIgnoresEarlierEdits() {
        var b = Buffer.fromText("abcd")
        b.insert(at: 0, "XYZ")
        let a = b.anchorAt(5, bias: .left)
        XCTAssertEqual(a.version, 1)
        b.insert(at: 0, "q")
        XCTAssertEqual(a.resolve(b), 6)
        b.delete(0..<2)
        XCTAssertEqual(a.resolve(b), 4)
        XCTAssertEqual(b.slice(4..<b.lenChars), "cd")
    }

    // core/crates/buffer/src/anchor.rs::empty_edits_do_not_move_anchors
    func testEmptyEditsDoNotMoveAnchors() {
        var b = Buffer.fromText("abc")
        let a = b.anchorAt(2, bias: .right)
        let v = b.version
        b.insert(at: 2, "")
        b.delete(1..<1)
        XCTAssertEqual(b.version, v + 2)
        XCTAssertEqual(b.editLogLen, 2)
        XCTAssertEqual(a.resolve(b), 2)
    }

    // core/crates/buffer/src/anchor.rs::offsets_are_char_offsets_not_bytes
    func testOffsetsAreCharOffsetsNotBytes() {
        var b = Buffer.fromText("a🦀b")
        XCTAssertEqual(b.lenChars, 3)
        let afterCrab = b.anchorAt(2, bias: .left)
        let crabRight = b.anchorAt(1, bias: .right)
        b.insert(at: 1, "🦀🦀")
        XCTAssertEqual(afterCrab.resolve(b), 4)
        XCTAssertEqual(crabRight.resolve(b), 3)
        XCTAssertEqual(b.text, "a🦀🦀🦀b")
    }

    // core/crates/buffer/src/anchor.rs::resolve_clamps_out_of_range_and_foreign_anchors
    func testResolveClampsOutOfRangeAndForeignAnchors() {
        let b = Buffer.fromText("abc")
        XCTAssertEqual(Anchor(offset: 999, bias: .left).resolve(b), 3)
        XCTAssertEqual(Anchor(offset: Int.max, bias: .right).resolve(b), 3)
        var other = Buffer.fromText("0123456789")
        other.insert(at: 0, "ab")
        let future = other.anchorAt(8, bias: .left)
        XCTAssertEqual(future.resolve(b), 3)
        let clamped = b.anchorAt(999, bias: .left)
        XCTAssertEqual(clamped.offset, 3)
        XCTAssertEqual(clamped.resolve(b), 3)
    }

    // core/crates/buffer/src/anchor.rs::prune_keeps_recent_anchors_exact_and_old_anchors_clamped
    func testPruneKeepsRecentAnchorsExactAndOldAnchorsClamped() {
        var b = Buffer.fromText("abcdefghij")
        let old = b.anchorAt(8, bias: .left)
        b.insert(at: 0, "XYZ")
        let recent = b.anchorAt(11, bias: .left)
        XCTAssertEqual(recent.resolve(b), 11)
        b.pruneEditLog(beforeVersion: 1)
        XCTAssertEqual(b.editLogBaseVersion, 1)
        XCTAssertEqual(b.editLogLen, 0)
        XCTAssertEqual(recent.resolve(b), 11)
        XCTAssertEqual(old.resolve(b), 8)
        b.pruneEditLog(beforeVersion: 999)
        XCTAssertEqual(b.editLogBaseVersion, b.version)
        XCTAssertEqual(recent.resolve(b), 11)
    }

    // core/crates/buffer/src/anchor.rs::anchor_tracks_substring_through_edits
    func testAnchorTracksSubstringThroughEdits() {
        var b = Buffer.fromText("hello world, hello kestrel")
        let secondHello = b.anchorAt(13, bias: .left)
        b.insert(at: 0, "say: ")
        b.delete(5..<12)
        let r = secondHello.resolve(b)
        XCTAssertEqual(b.slice(r..<(r + 5)), "hello")
    }

    // core/crates/buffer/src/anchor.rs::edit_transform_boundaries_directly
    func testEditTransformBoundariesDirectly() {
        let del = Edit.delete(start: 2, end: 6)
        for bias in [Bias.left, .right] {
            XCTAssertEqual(del.transform(0, bias), 0)
            XCTAssertEqual(del.transform(2, bias), 2)
            XCTAssertEqual(del.transform(4, bias), 2)
            XCTAssertEqual(del.transform(6, bias), 2)
            XCTAssertEqual(del.transform(9, bias), 5)
        }
        let ins = Edit.insert(at: 3, len: 5)
        XCTAssertEqual(ins.transform(3, .left), 3)
        XCTAssertEqual(ins.transform(3, .right), 8)
        XCTAssertEqual(ins.transform(4, .left), 9)
        XCTAssertEqual(ins.transform(2, .right), 2)
    }

    // core/crates/buffer/src/anchor.rs::batch_resolve_matches_hand_computed_cases
    func testBatchResolveMatchesHandComputedCases() {
        var b = Buffer.fromText("abcdefghij")
        var anchors: [Anchor] = []
        for offset in 0...10 {
            for _ in 0..<7 {
                anchors.append(b.anchorAt(offset, bias: .left))
                anchors.append(b.anchorAt(offset, bias: .right))
            }
        }
        b.insert(at: 3, "XYZ")
        b.delete(5..<8)
        b.insert(at: 0, ">>")
        let expected = anchors.map { $0.resolve(b) }
        XCTAssertEqual(b.resolveAnchors(anchors), expected)
        XCTAssertEqual(b.text, ">>abcXYfghij")
    }

    // core/crates/buffer/src/anchor.rs::batch_resolve_across_versions_and_empty
    func testBatchResolveAcrossVersionsAndEmpty() {
        var b = Buffer.fromText("hello world")
        let early: [Anchor] = (0..<70).map { b.anchorAt($0 % 12, bias: .right) }
        b.insert(at: 0, "say: ")
        let late: [Anchor] = (0..<70).map { b.anchorAt($0 % 18, bias: .left) }
        b.delete(0..<5)
        var mixed: [Anchor] = []
        for (a, l) in zip(early, late) {
            mixed.append(a)
            mixed.append(l)
        }
        let expected = mixed.map { $0.resolve(b) }
        XCTAssertEqual(b.resolveAnchors(mixed), expected)
        XCTAssertEqual(b.resolveAnchors([]), [])
    }

    func testAnchorsTrackRandomEdits() {
        var rng = SplitMix64(seed: 0xABCDEF)
        for _ in 0..<40 {
            var b = Buffer.fromText("abcdefghij")
            var anchors: [(Anchor, Bias)] = (0...b.lenChars).map {
                (
                    $0 == 0
                        ? b.anchorAt(0, bias: .left)
                        : b.anchorAt($0, bias: rng.next() % 2 == 0 ? .left : .right), .left
                )
            }
            let biases: [Bias] = anchors.map { _ in rng.next() % 2 == 0 ? .left : .right }
            var created: [Anchor] = []
            for i in 0..<anchors.count {
                created.append(b.anchorAt(anchors[i].0.offset, bias: biases[i]))
            }
            for _ in 0..<25 {
                let len = b.lenChars
                if rng.next() % 2 == 0 {
                    let at = Int(rng.next() % UInt64(len + 1))
                    let insertText = ["X", "YZ", "\n", "😀"][Int(rng.next() % 4)]
                    b.insert(at: at, insertText)
                } else {
                    let lo = Int(rng.next() % UInt64(len + 1))
                    let hi = lo + Int(rng.next() % UInt64(len - lo + 1))
                    b.delete(lo..<hi)
                }
                for a in created { XCTAssertLessThanOrEqual(a.resolve(b), b.lenChars) }
            }
            let resolved = b.resolveAnchors(created)
            XCTAssertEqual(resolved, created.map { $0.resolve(b) })
        }
    }

    // core/crates/buffer/src/anchor.rs::batch_resolve_large_group_through_many_edits_matches
    func testBatchResolveLargeGroupThroughManyEditsMatches() {
        var b = Buffer.fromText(String(repeating: "a", count: 500))
        let anchors: [Anchor] = (0..<1000).map { i in
            let bias: Bias = i % 2 == 0 ? .left : .right
            return b.anchorAt(i * 500 / 1000, bias: bias)
        }
        var state: UInt64 = 0x853c_49e6_748f_ea9b
        func next() -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33)
        }
        for i in 0..<200 {
            let pos = next() % max(b.lenChars, 1)
            if i % 3 == 2 {
                b.delete(pos..<(pos + 1))
            } else {
                b.insert(at: pos, "xy")
            }
        }
        let expected = anchors.map { $0.resolve(b) }
        XCTAssertEqual(b.resolveAnchors(anchors), expected)
    }

    // core/crates/buffer/src/anchor.rs::resolution_is_monotone_and_bounded
    func testResolutionIsMonotoneAndBounded() {
        var rng = SplitMix64(seed: 0x4D4F_4E4F_544F_4E45)
        let alphabet: [Character] = ["a", "b", "c"]
        for seedCase in 0..<128 {
            let initialLen = Int(rng.next() % 21)
            let initial = String((0..<initialLen).map { _ in alphabet[Int(rng.next() % 3)] })
            var buffer = Buffer.fromText(initial)
            let len = buffer.lenChars
            let lefts = (0...len).map { buffer.anchorAt($0, bias: .left) }
            let rights = (0...len).map { buffer.anchorAt($0, bias: .right) }
            var model = Array(initial)
            let opCount = Int(rng.next() % 41)
            for _ in 0..<opCount {
                let kind = rng.next() % 2
                let at = Int(rng.next() % 30)
                if kind == 0 {
                    let n = Int(rng.next() % 4)
                    let text = String((0..<n).map { _ in alphabet[Int(rng.next() % 3)] })
                    let clamped = min(at, model.count)
                    buffer.insert(at: clamped, text)
                    model.insert(contentsOf: text, at: clamped)
                } else {
                    let requested = Int(rng.next() % 10)
                    let start = min(at, model.count)
                    let count = min(requested, model.count - start)
                    buffer.delete(start..<(start + count))
                    model.removeSubrange(start..<(start + count))
                }
            }
            XCTAssertEqual(buffer.text, String(model), "case \(seedCase)")
            for anchors in [lefts, rights] {
                let resolved = anchors.map { $0.resolve(buffer) }
                for i in 1..<resolved.count {
                    XCTAssertLessThanOrEqual(
                        resolved[i - 1], resolved[i],
                        "case \(seedCase) monotone at \(i)")
                }
                for r in resolved {
                    XCTAssertLessThanOrEqual(r, buffer.lenChars, "case \(seedCase) bounded")
                }
            }
        }
    }

    // core/crates/buffer/src/anchor.rs::batch_resolve_matches_individual_resolve
    func testBatchResolveMatchesIndividualResolve() {
        var rng = SplitMix64(seed: 0xBA7C_485E_501E)
        let alphabet: [Character] = ["a", "b", "c"]
        for seedCase in 0..<128 {
            let initialLen = Int(rng.next() % 21)
            let initial = String((0..<initialLen).map { _ in alphabet[Int(rng.next() % 3)] })
            var buffer = Buffer.fromText(initial)
            let len0 = buffer.lenChars
            var anchors: [Anchor] = []
            for _ in 0..<4 {
                for offset in 0...len0 {
                    anchors.append(buffer.anchorAt(offset, bias: .left))
                    anchors.append(buffer.anchorAt(offset, bias: .right))
                }
            }
            let opCount = Int(rng.next() % 41)
            var ops: [(Bool, Int, Int, String)] = []
            for _ in 0..<opCount {
                let insert = rng.next() % 2 == 0
                let at = Int(rng.next() % 30)
                if insert {
                    let n = Int(rng.next() % 4)
                    let text = String((0..<n).map { _ in alphabet[Int(rng.next() % 3)] })
                    ops.append((true, at, 0, text))
                } else {
                    let n = Int(rng.next() % 10)
                    ops.append((false, at, n, ""))
                }
            }
            var model = Array(initial)
            func apply(_ op: (Bool, Int, Int, String)) {
                if op.0 {
                    let at = min(op.1, model.count)
                    buffer.insert(at: at, op.3)
                    model.insert(contentsOf: op.3, at: at)
                } else {
                    let start = min(op.1, model.count)
                    let count = min(op.2, model.count - start)
                    buffer.delete(start..<(start + count))
                    model.removeSubrange(start..<(start + count))
                }
            }
            let half = ops.count / 2
            for op in ops[..<half] { apply(op) }
            let lenMid = buffer.lenChars
            for _ in 0..<4 {
                for offset in 0...lenMid {
                    anchors.append(buffer.anchorAt(offset, bias: .left))
                    anchors.append(buffer.anchorAt(offset, bias: .right))
                }
            }
            for op in ops[half...] { apply(op) }
            let expected = anchors.map { $0.resolve(buffer) }
            XCTAssertEqual(buffer.resolveAnchors(anchors), expected, "case \(seedCase)")
        }
    }

    // core/crates/buffer/src/anchor.rs::anchors_track_naive_model
    func testAnchorsTrackNaiveModel() {
        var rng = SplitMix64(seed: 0x4E41_4956_45AA_4348)
        let alphabet: [Character] = ["a", "b", "c"]
        for _ in 0..<128 {
            let initialLen = Int(rng.next() % 21)
            let initial = (0..<initialLen).map { _ in alphabet[Int(rng.next() % 3)] }
            let opCount = Int(rng.next() % 41)
            var ops: [NaiveOp] = []
            for _ in 0..<opCount {
                if rng.next() % 2 == 0 {
                    let at = Int(rng.next() % 30)
                    let n = Int(rng.next() % 4)
                    let text = (0..<n).map { _ in alphabet[Int(rng.next() % 3)] }
                    ops.append(.insert(at: at, text: text))
                } else {
                    let start = Int(rng.next() % 30)
                    let len = Int(rng.next() % 10)
                    ops.append(.delete(start: start, len: len))
                }
            }
            let specCount = Int(rng.next() % 11)
            var specs: [(after: Int, offset: Int, rightBias: Bool)] = []
            for _ in 0..<specCount {
                specs.append((Int(rng.next() % 45), Int(rng.next() % 30), rng.next() % 2 == 1))
            }
            assertNaiveModelCase(initial: initial, ops: ops, specs: specs)
        }
        // Explicit Rust example: empty buffer, inserts/deletes at 0/7, no specs.
        assertNaiveModelCase(
            initial: [],
            ops: [
                .insert(at: 0, text: ["a", "a"]),
                .insert(at: 0, text: ["a", "a", "a"]),
                .insert(at: 0, text: ["a", "a"]),
                .insert(at: 0, text: []),
                .insert(at: 0, text: []),
                .delete(start: 7, len: 0),
                .delete(start: 0, len: 0),
                .delete(start: 0, len: 0),
                .insert(at: 0, text: []),
                .delete(start: 0, len: 7),
                .insert(at: 0, text: ["a"]),
                .insert(at: 1, text: ["a"]),
            ],
            specs: [])
    }

    private func assertNaiveModelCase(
        initial: [Character], ops: [NaiveOp],
        specs: [(after: Int, offset: Int, rightBias: Bool)]
    ) {
        let initialText = String(initial)
        var buffer = Buffer.fromText(initialText)
        var model = NaiveModel(initial)
        var created: [(Anchor, NaiveAnchor)] = []

        func createDue(_ step: Int) {
            for spec in specs where spec.after == step {
                let bias: Bias = spec.rightBias ? .right : .left
                let offset = min(spec.offset, model.liveLen)
                created.append(
                    (buffer.anchorAt(offset, bias: bias), model.anchorAt(offset, bias: bias)))
            }
        }
        for (step, op) in ops.enumerated() {
            createDue(step)
            switch op {
            case .insert(let at, let text):
                let clamped = min(at, model.liveLen)
                buffer.insert(at: clamped, String(text))
                model.insert(at: clamped, text)
            case .delete(let start, let len):
                let clampedStart = min(start, model.liveLen)
                let clampedLen = min(len, model.liveLen - clampedStart)
                buffer.delete(clampedStart..<(clampedStart + clampedLen))
                model.delete(start: clampedStart, len: clampedLen)
            }
            XCTAssertEqual(buffer.lenChars, model.liveLen)
            XCTAssertEqual(buffer.text, model.text)
        }
        for spec in specs where spec.after >= ops.count {
            let bias: Bias = spec.rightBias ? .right : .left
            let offset = min(spec.offset, model.liveLen)
            created.append(
                (buffer.anchorAt(offset, bias: bias), model.anchorAt(offset, bias: bias)))
        }
        for (anchor, modelAnchor) in created {
            XCTAssertEqual(anchor.resolve(buffer), model.resolve(modelAnchor))
        }
        XCTAssertEqual(buffer.text, model.text)
    }
}

private enum NaiveOp {
    case insert(at: Int, text: [Character])
    case delete(start: Int, len: Int)
}

private enum NaiveAnchor {
    case after(Int?)
    case before(Int?)
}

/// Linked-list identity oracle from core/crates/buffer/src/anchor.rs::anchors_track_naive_model.
private struct NaiveModel {
    private struct Cell {
        var ch: Character
        var alive: Bool
        var prev: Int?
        var next: Int?
    }

    private var cells: [Cell] = []
    private var head: Int?
    private var tail: Int?
    private(set) var liveLen = 0

    init(_ text: [Character]) {
        insert(at: 0, text)
    }

    private func liveIDs() -> [Int] {
        var ids: [Int] = []
        var cur = head
        while let id = cur {
            ids.append(id)
            cur = cells[id].next
        }
        return ids
    }

    var text: String {
        String(liveIDs().map { cells[$0].ch })
    }

    private func idAt(_ liveIndex: Int) -> Int? {
        let ids = liveIDs()
        return liveIndex < ids.count ? ids[liveIndex] : nil
    }

    private func indexOf(_ id: Int) -> Int {
        liveIDs().firstIndex(of: id)!
    }

    mutating func insert(at offset: Int, _ text: [Character]) {
        let at = min(offset, liveLen)
        let prevID = at == 0 ? nil : idAt(at - 1)
        let nextID = idAt(at)
        var prev = prevID
        var firstNew: Int? = nil
        for ch in text {
            let id = cells.count
            if firstNew == nil { firstNew = id }
            cells.append(Cell(ch: ch, alive: true, prev: prev, next: nextID))
            if let p = prev { cells[p].next = id }
            prev = id
            liveLen += 1
        }
        if let n = nextID { cells[n].prev = prev }
        if prevID == nil { head = firstNew ?? nextID }
        if nextID == nil { tail = prev }
    }

    mutating func delete(start: Int, len: Int) {
        let start = min(start, liveLen)
        let len = min(len, liveLen - start)
        if len == 0 { return }
        let ids = liveIDs()
        let prevID = start == 0 ? nil : ids[start - 1]
        let nextID = start + len < ids.count ? ids[start + len] : nil
        for id in ids[start..<(start + len)] {
            cells[id].alive = false
        }
        if let p = prevID { cells[p].next = nextID } else { head = nextID }
        if let n = nextID { cells[n].prev = prevID } else { tail = prevID }
        liveLen -= len
    }

    func anchorAt(_ offset: Int, bias: Bias) -> NaiveAnchor {
        let offset = min(offset, liveLen)
        switch bias {
        case .left:
            return .after(offset == 0 ? nil : idAt(offset - 1))
        case .right:
            return .before(idAt(offset))
        }
    }

    func resolve(_ anchor: NaiveAnchor) -> Int {
        switch anchor {
        case .after(nil):
            return 0
        case .after(let id?):
            var cur: Int? = id
            while let c = cur {
                if cells[c].alive { return indexOf(c) + 1 }
                cur = cells[c].prev
            }
            return 0
        case .before(nil):
            return liveLen
        case .before(let id?):
            var cur: Int? = id
            while let c = cur {
                if cells[c].alive { return indexOf(c) }
                cur = cells[c].next
            }
            return liveLen
        }
    }
}
