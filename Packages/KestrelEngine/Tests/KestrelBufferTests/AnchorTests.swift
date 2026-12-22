import XCTest
@testable import KestrelBuffer

final class AnchorTests: XCTestCase {
    // Port of anchor.rs hand-computed semantics tests.
    func testInsertBeforeAnchorShiftsBothBiases() {
        var b = Buffer.fromText("abcd")
        let left = b.anchorAt(3, bias: .left)
        let right = b.anchorAt(3, bias: .right)
        b.insert(at: 1, "XY")
        XCTAssertEqual(left.resolve(b), 5)
        XCTAssertEqual(right.resolve(b), 5)
    }

    func testInsertAfterAnchorLeavesIt() {
        var b = Buffer.fromText("abcd")
        let left = b.anchorAt(1, bias: .left)
        let right = b.anchorAt(1, bias: .right)
        b.insert(at: 3, "XY")
        XCTAssertEqual(left.resolve(b), 1)
        XCTAssertEqual(right.resolve(b), 1)
    }

    func testInsertAtAnchorRespectsBias() {
        var b = Buffer.fromText("abcd")
        let left = b.anchorAt(2, bias: .left)
        let right = b.anchorAt(2, bias: .right)
        b.insert(at: 2, "XY")
        XCTAssertEqual(b.text, "abXYcd")
        XCTAssertEqual(left.resolve(b), 2)
        XCTAssertEqual(right.resolve(b), 4)
    }

    func testDeleteBeforeAnchorShiftsItBack() {
        var b = Buffer.fromText("abcdef")
        let left = b.anchorAt(5, bias: .left)
        let right = b.anchorAt(5, bias: .right)
        b.delete(1..<3)
        XCTAssertEqual(left.resolve(b), 3)
        XCTAssertEqual(right.resolve(b), 3)
    }

    func testDeleteAfterAnchorLeavesIt() {
        var b = Buffer.fromText("abcdef")
        let a = b.anchorAt(1, bias: .left)
        b.delete(3..<5)
        XCTAssertEqual(a.resolve(b), 1)
    }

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

    func testReplaceViaDeleteThenInsertUsesBiasAtInsert() {
        var b = Buffer.fromText("hello world")
        let leftAtEnd = b.anchorAt(7, bias: .left)
        let rightAtEnd = b.anchorAt(7, bias: .right)
        b.delete(6..<9)
        b.insert(at: 6, "XY")
        XCTAssertEqual(leftAtEnd.resolve(b), 6)
        XCTAssertEqual(rightAtEnd.resolve(b), 8)
    }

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

    func testAnchorTracksSubstringThroughEdits() {
        var b = Buffer.fromText("hello world, hello kestrel")
        let secondHello = b.anchorAt(13, bias: .left)
        b.insert(at: 0, "say: ")
        b.delete(5..<12)
        let r = secondHello.resolve(b)
        XCTAssertEqual(b.slice(r..<(r + 5)), "hello")
    }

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
            var anchors: [(Anchor, Bias)] = (0...b.lenChars).map { ($0 == 0 ? b.anchorAt(0, bias: .left) : b.anchorAt($0, bias: rng.next() % 2 == 0 ? .left : .right), .left) }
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
}
