// Port of core/crates/vim/src/state.rs — part 2: insert, visual/select,
// search, ex, macros, undo/redo, macro/easymotion and helper flows.
import Foundation
import KestrelEditor

extension VimState {
    // MARK: - Insert / Replace

    func startInsertSession(
        dot: DotChange?, insertStart: Int, times: Int,
        snapshot: (VChars, Int, Int)
    ) {
        insertSession = InsertSession(
            dot: dot, undoSnapshot: snapshot,
            insertStart: insertStart, times: times, block: nil)
        mode = .insert
    }

    func enterInsertSimple(_ entry: InsertEntry) {
        let cnt = count ?? 1
        count = nil
        let prefix = takeRegisterPrefix()
        let body = entry.key
        let dot = DotChange(prefix: prefix, count: cnt, body: body, insert: "", enterInsert: true)
        let snapshot = (chars, cursor, undoSeq)
        var insertStart = cursor
        switch entry {
        case .beforeCursor:
            insertStart = cursor
        case .afterCursor:
            let le = lineEndContent(chars, cursor)
            cursor = min(cursor + 1, le)
            insertStart = cursor
        case .firstNonBlank:
            let ranges = lineRanges(chars)
            let li = min(lineOf(chars, cursor), ranges.count - 1)
            let (ls, le) = ranges[li]
            cursor = firstNonblank(chars, (ls, contentEnd(chars, le)))
            insertStart = cursor
        case .endOfLine:
            cursor = lineEndContent(chars, cursor)
            insertStart = cursor
        case .newLineBelow:
            let le = lineEnd(chars, cursor)
            let ce = contentEnd(chars, le)
            let ls = lineStart(chars, cursor)
            let indent = suggestedNewlineIndent(at: ce) ?? copiedIndent(from: ls, to: le)
            let term: VChars = ce < le ? ["\r", "\n"] : ["\n"]
            var out = chars
            out.insert(contentsOf: term, at: ce)
            out.insert(contentsOf: indent, at: ce + term.count)
            assignText(out)
            bumpTextVersion()
            cursor = ce + term.count + indent.count
            insertStart = cursor
            modified = true
        case .newLineAbove:
            let ls = lineStart(chars, cursor)
            let le = lineEnd(chars, cursor)
            let copied = copiedIndent(from: ls, to: le)
            let indent: VChars
            if ls == 0 {
                indent = copied
            } else {
                indent = suggestedNewlineIndent(at: ls - 1) ?? copied
            }
            let term: VChars = contentEnd(chars, le) < le ? ["\r", "\n"] : ["\n"]
            var out = chars
            out.insert(contentsOf: indent, at: ls)
            out.insert(contentsOf: term, at: ls + indent.count)
            assignText(out)
            bumpTextVersion()
            cursor = ls + indent.count
            insertStart = cursor
            modified = true
        }
        startInsertSession(dot: dot, insertStart: insertStart, times: cnt, snapshot: snapshot)
    }

    func dispatchInsert(_ key: Key) {
        if pendingInsertRegister {
            pendingInsertRegister = false
            switch key {
            case .char(let c):
                insertRegisterText(c)
                return
            case .esc, .ctrl("c"):
                leaveInsert()
                return
            default:
                return
            }
        }
        switch key {
        case .esc, .ctrl("c"): leaveInsert()
        case .enter: insertNewline(key)
        case .backspace: insertBackspace(key)
        case .char(let c): insertChar(c, key)
        case .tab: insertChar("\t", .tab)
        case .alt(let c): doMoveLineKey(c)
        case .ctrl("h"): insertBackspace(key)
        case .ctrl("w"): insertDeleteWordBefore(key)
        case .ctrl("u"): insertDeleteToLineStart(key)
        case .ctrl("t") where insertSession?.block == nil:
            insertShiftLine(right: true, key: key)
        case .ctrl("d") where insertSession?.block == nil:
            insertShiftLine(right: false, key: key)
        case .ctrl("r"): pendingInsertRegister = true
        case .ctrl("o") where mode == .insert && insertSession?.block == nil:
            insertNormalOnce = true
            ctrlOFresh = true
            mode = .normal
        case .ctrl(let c):
            lastUnconsumedKey = key
            effects.append(.unconsumedKey(.ctrl(c)))
        case .left, .right, .up, .down, .home, .end:
            insertArrowKey(key)
        }
    }

    func insertBackspace(_ key: Key) {
        if insertSession?.block != nil {
            if var session = insertSession {
                if var block = session.block {
                    block.typed = String(block.typed.dropLast())
                    session.block = block
                }
                if var dot = session.dot {
                    dot.insert = String(dot.insert.dropLast())
                    session.dot = dot
                }
                insertSession = session
            }
            return
        }
        if cursor > 0 {
            var delChars = 1
            if cursor >= 2 && chars[cursor - 1] == "\n" && chars[cursor - 2] == "\r" {
                delChars = 2
            }
            withTextEditEdit(start: cursor - delChars, oldLen: delChars, newLen: 0) {
                chars.removeSubrange((cursor - delChars)..<cursor)
            }
            cursor -= delChars
            bumpTextVersion()
        }
        noteInsertKey(key)
    }

    func insertDeleteWordBefore(_ key: Key) {
        if insertSession?.block != nil {
            if let b = insertSession?.block {
                let typedChars = toChars(b.typed)
                let start = wordBeforeStart(typedChars, typedChars.count)
                insertSession?.block?.typed = sliceToString(typedChars, 0..<start)
            }
            noteInsertKey(key)
            return
        }
        let start = wordBeforeStart(chars, cursor)
        if start < cursor {
            withTextEditEdit(start: start, oldLen: cursor - start, newLen: 0) {
                chars.removeSubrange(start..<cursor)
            }
            cursor = start
            bumpTextVersion()
        }
        noteInsertKey(key)
    }

    func insertDeleteToLineStart(_ key: Key) {
        if insertSession?.block != nil {
            if let b = insertSession?.block, let r = b.typed.lastIndex(of: "\n") {
                insertSession?.block?.typed = String(b.typed[..<b.typed.index(after: r)])
            } else {
                insertSession?.block?.typed = ""
            }
            noteInsertKey(key)
            return
        }
        let start = lineStart(chars, cursor)
        if start < cursor {
            withTextEditEdit(start: start, oldLen: cursor - start, newLen: 0) {
                chars.removeSubrange(start..<cursor)
            }
            cursor = start
            bumpTextVersion()
        }
        noteInsertKey(key)
    }

    func insertShiftLine(right: Bool, key: Key) {
        let li = lineOf(chars, cursor)
        let (ls, le) = lineRangeByIndex(chars, li)
        let sw = max(1, shiftwidth)
        let fnb = firstNonblank(chars, (ls, le))
        if right {
            if ls == le { return }
            withTextEditEdit(start: ls, oldLen: 0, newLen: sw) {
                chars.insert(contentsOf: Array(repeating: " ", count: sw), at: ls)
            }
            bumpTextVersion()
            if cursor >= fnb { cursor += sw }
            noteInsertKey(key)
        } else {
            var cols = 0
            var removeEnd = ls
            while removeEnd < le && cols < sw {
                if chars[removeEnd] == " " {
                    cols += 1
                    removeEnd += 1
                } else if chars[removeEnd] == "\t" {
                    cols += sw
                    removeEnd += 1
                } else {
                    break
                }
            }
            if removeEnd == ls { return }
            let removed = removeEnd - ls
            withTextEditEdit(start: ls, oldLen: removed, newLen: 0) {
                chars.removeSubrange(ls..<removeEnd)
            }
            bumpTextVersion()
            if cursor >= fnb {
                cursor -= removed
            } else {
                let remaining = max(0, (fnb - ls) - removed)
                cursor = ls + min(cursor - ls, remaining)
            }
            noteInsertKey(key)
        }
    }

    func insertRegisterText(_ name: Unicode.Scalar) {
        guard let reg = RegisterName.fromChar(name),
            var content = registers.get(reg)
        else { return }
        if content.kind == .linewise && !content.text.isEmpty && !content.text.hasSuffix("\n") {
            content.text += "\n"
        }
        for ch in content.text.unicodeScalars {
            insertChar(ch, .char(ch))
        }
    }

    func insertArrowKey(_ key: Key) {
        if insertSession?.block != nil { return }
        switch key {
        case .left:
            if cursor >= 2 && chars[cursor - 1] == "\n" && chars[cursor - 2] == "\r" {
                cursor -= 2
            } else {
                cursor = max(0, cursor - 1)
            }
        case .right:
            if cursor + 1 < chars.count && chars[cursor] == "\r" && chars[cursor + 1] == "\n" {
                cursor = min(chars.count, cursor + 2)
            } else {
                cursor = min(chars.count, cursor + 1)
            }
        case .home: cursor = lineStart(chars, cursor)
        case .end: cursor = lineEndContent(chars, cursor)
        case .up, .down:
            let line = lineOf(chars, cursor)
            let col = colOf(chars, cursor)
            let target = key == .up ? max(0, line - 1) : line + 1
            let (ls, le) = lineRangeByIndex(chars, target)
            cursor = ls + min(col, le - ls)
        default: break
        }
        syncGoal()
        noteInsertKey(key)
    }

    func insertNewline(_ key: Key) {
        let isBlock = insertSession?.block != nil
        if isBlock || mode != .insert {
            insertChar("\n", key)
            return
        }
        let rawLe = lineEnd(chars, cursor)
        let contentLe = lineEndContent(chars, cursor)
        let at = min(cursor, chars.count)
        if let indent = suggestedNewlineIndent(at: cursor) {
            let term: VChars = contentLe < rawLe ? ["\r", "\n"] : ["\n"]
            let newLen = term.count + indent.count
            withTextEditEdit(start: at, oldLen: 0, newLen: newLen) {
                chars.insert(contentsOf: term + indent, at: at)
            }
            bumpTextVersion()
            cursor += newLen
            noteInsertKey(key)
            return
        }
        let term: VChars = contentLe < rawLe ? ["\r", "\n"] : ["\n"]
        withTextEditEdit(start: at, oldLen: 0, newLen: term.count) {
            chars.insert(contentsOf: term, at: at)
        }
        bumpTextVersion()
        cursor += term.count
        noteInsertKey(key)
    }

    func insertChar(_ c: Unicode.Scalar, _ key: Key) {
        if insertSession?.block != nil {
            insertSession?.block?.typed.append(Character(c))
            noteInsertKey(key)
            return
        }
        if mode == .replace {
            let replacing = cursor < chars.count
            withTextEditEdit(start: cursor, oldLen: replacing ? 1 : 0, newLen: 1) {
                if cursor < chars.count {
                    chars[cursor] = c
                } else {
                    chars.append(c)
                }
            }
            bumpTextVersion()
            cursor += 1
            noteInsertKey(key)
            return
        }
        let at = min(cursor, chars.count)
        withTextEditEdit(start: at, oldLen: 0, newLen: 1) {
            chars.insert(c, at: at)
        }
        bumpTextVersion()
        cursor += 1
        noteInsertKey(key)
    }

    func noteInsertKey(_ key: Key) {
        guard insertSession?.dot != nil else { return }
        let notation = key.notation
        if notation == "<" {
            insertSession?.dot?.insert += "<lt>"
        } else {
            insertSession?.dot?.insert += notation
        }
    }

    func leaveInsert() {
        lastInsertPos = cursor
        guard let session = insertSession else {
            mode = .normal
            return
        }
        insertSession = nil
        let wasReplace = mode == .replace
        if let block = session.block {
            registers.setInsertText(block.typed)
            applyBlockInsert(block)
            let changed = chars != session.undoSnapshot.0
            if changed {
                recordChange(session.undoSnapshot.1)
                pushUndoSnapshotTaken(session.undoSnapshot)
                modified = true
            }
            mode = .normal
            cursor = clampNormalCursor(chars, cursor)
            syncGoal()
            return
        }
        let segStart = min(session.insertStart, cursor)
        let segment = cursor > segStart ? sliceToString(chars, segStart..<cursor) : ""
        registers.setInsertText(segment)
        if session.times > 1 && !wasReplace {
            let start = min(session.insertStart, cursor)
            if cursor > start {
                let seg = sliceToString(chars, start..<cursor)
                let copies = min(session.times - 1, 4_000_000 / max(1, seg.utf8.count))
                let extra = String(repeating: seg, count: copies)
                let extraChars = toChars(extra)
                withTextEditEdit(start: cursor, oldLen: 0, newLen: extraChars.count) {
                    chars.insert(contentsOf: extraChars, at: cursor)
                }
                if !extra.isEmpty { bumpTextVersion() }
                cursor += extraChars.count
            }
        }
        let changed = chars != session.undoSnapshot.0
        if changed {
            recordChange(session.undoSnapshot.1)
            pushUndoSnapshotTaken(session.undoSnapshot)
            modified = true
        }
        if var dot = session.dot {
            dot.enterInsert = true
            lastChange = dot
        }
        mode = .normal
        let ls = lineStart(chars, cursor)
        if cursor > ls { cursor -= 1 }
        cursor = clampNormalCursor(chars, cursor)
        syncGoal()
    }

    func applyBlockInsert(_ block: BlockInsert) {
        for li in block.lines.reversed() {
            if li > lineOf(chars, chars.count) { continue }
            let (ls, leRaw) = lineRangeByIndex(chars, li)
            let le = min(lineEndContent(chars, ls), leRaw)
            var at = min(ls + block.column, le)
            if block.column > le - ls {
                let pad = toChars(String(repeating: " ", count: block.column - (le - ls)))
                withTextEditEdit(start: le, oldLen: 0, newLen: pad.count) {
                    chars.insert(contentsOf: pad, at: le)
                }
                bumpTextVersion()
                at = ls + block.column
            }
            let insert = toChars(block.typed)
            let at2 = min(at, chars.count)
            withTextEditEdit(start: at2, oldLen: 0, newLen: insert.count) {
                chars.insert(contentsOf: insert, at: at2)
            }
            if !insert.isEmpty { bumpTextVersion() }
        }
    }

    func wordBeforeStart(_ text: VChars, _ cursorIn: Int) -> Int {
        func cls(_ c: Unicode.Scalar) -> Int {
            if c == " " || c == "\t" { return 0 }
            if isAlphanumericScalar(c) || c == "_" { return 1 }
            return 2
        }
        let end = min(max(0, cursorIn), text.count)
        let ls = lineStart(text, end)
        let prefix = Array(text[ls..<end])
        var i = prefix.count
        while i > 0 && cls(prefix[i - 1]) == 0 { i -= 1 }
        if i > 0 {
            let c = cls(prefix[i - 1])
            while i > 0 && cls(prefix[i - 1]) == c { i -= 1 }
        }
        return ls + i
    }

    // MARK: - Visual mode

    func visualMode(_ kind: VisualKind) -> Mode {
        switch kind {
        case .char: return .visual
        case .line: return .visualLine
        case .block: return .visualBlock
        }
    }

    func selectMode(_ kind: VisualKind) -> Mode {
        switch kind {
        case .char: return .select
        case .line: return .selectLine
        case .block: return .selectBlock
        }
    }

    func enterVisual(_ kind: VisualKind) {
        count = nil
        if let v = visual, v.kind == kind {
            exitVisual()
            return
        }
        if var v = visual {
            v.kind = kind
            v.toEol = false
            v.anchor = cursor
            visual = v
        } else {
            visual = VisualState(kind: kind, anchor: cursor)
        }
        mode = visualMode(kind)
    }

    func exitVisual() {
        pendingVisualSurround = false
        pendingGsVisual = false
        if let v = visual {
            noteLastVisual(v)
        }
        visual = nil
        if [.visual, .visualLine, .visualBlock, .select, .selectLine, .selectBlock].contains(mode) {
            mode = .normal
        }
    }

    func noteLastVisual(_ v: VisualState) {
        let lv = LastVisual(
            kind: v.kind, anchor: lineColOf(chars, v.anchor),
            head: lineColOf(chars, cursor), toEol: v.toEol)
        lastVisual = lv
        let lo: (Int, Int)
        let hi: (Int, Int)
        if lv.anchor.0 < lv.head.0 || (lv.anchor.0 == lv.head.0 && lv.anchor.1 <= lv.head.1) {
            lo = lv.anchor
            hi = lv.head
        } else {
            lo = lv.head
            hi = lv.anchor
        }
        motionCtx.marks["<"] = lo
        motionCtx.marks[">"] = hi
    }

    func doGv() {
        guard let last = lastVisual else { return }
        visual = VisualState(
            kind: last.kind, anchor: offsetOfLineCol(chars, last.anchor),
            toEol: last.toEol)
        mode = visualMode(last.kind)
        cursor = offsetOfLineCol(chars, last.head)
        clampCursor()
        syncGoal()
    }

    func visualSwapCorner() {
        guard let v = visual else { return }
        if v.kind != .block {
            let anchor = v.anchor
            visual = VisualState(kind: v.kind, anchor: cursor, toEol: v.toEol)
            cursor = anchor
            syncGoal()
            return
        }
        let anchorCol = colOf(chars, v.anchor)
        let headLs = lineStart(chars, cursor)
        let le = lineEnd(chars, cursor)
        let newAnchor = min(headLs + anchorCol, max(le, headLs))
        visual?.anchor = clampNormalCursor(chars, newAnchor)
        syncGoal()
    }

    func dispatchVisual(_ key: Key) {
        if pendingRegisterName {
            pendingRegisterName = false
            if case .char(let c) = key, let name = RegisterName.fromChar(c) {
                registerPrefix = (name, "\"\(Character(c))")
            }
            return
        }
        if pendingVisualSurround {
            pendingVisualSurround = false
            if case .char(let c) = key {
                if c == "t" {
                    pendingSurround = .visualTag(buf: "")
                } else {
                    doVisualSurround(c)
                }
            }
            return
        }
        if pendingReplace {
            pendingReplace = false
            switch key {
            case .char(let c): doVisualReplace(c)
            case .enter: doVisualReplaceEnter()
            default: break
            }
            return
        }
        if pendingGsVisual {
            pendingGsVisual = false
            if key == .char("a") { pendingVisualSurround = true }
            return
        }
        if let find = pendingFind {
            pendingFind = nil
            if case .char(let c) = key {
                if find.easymotion && find.kind == .toNext && easymotionLabelsActive(true) {
                    beginEasymotionInner(
                        .oneChar, String(Character(c)), find.op, "f\(Character(c))")
                } else {
                    let motion: Motion
                    switch find.kind {
                    case .toNext: motion = .findChar(c)
                    case .toPrev: motion = .findCharBackward(c)
                    case .tillNext: motion = .tillChar(c)
                    case .tillPrev: motion = .tillCharBackward(c)
                    }
                    completeMotion(MotionSpec(motion: motion, count: find.motionCount))
                }
            } else {
                cancelVisualPending()
            }
            return
        }
        if let pm = pendingMark {
            pendingMark = nil
            if case .char(let c) = key, isMarkName(c) {
                let motion: Motion = pm.exact ? .markToExact(c) : .markToLine(c)
                completeMotion(MotionSpec(motion: motion, count: pm.motionCount))
            } else {
                cancelVisualPending()
            }
            return
        }
        if pendingSetMark {
            pendingSetMark = false
            if case .char(let c) = key, isAlphanumericScalar(c) {
                motionCtx.marks[c] = (lineOf(chars, cursor), colOf(chars, cursor))
            }
            return
        }
        if let (outer, _, motionCount) = pendingTextobj {
            pendingTextobj = nil
            if case .char(let c) = key {
                let buf = "\(outer ? "a" : "i")\(Character(c))"
                if let (spec, _) = TextObjectSpec.parse(buf) {
                    selectTextObject(spec, count: motionCount ?? 1)
                }
            }
            return
        }
        if let openB = pendingBracket {
            pendingBracket = nil
            completeBracketMotion(openB, key)
            return
        }
        if pendingG {
            pendingG = false
            if case .char(let c) = key {
                switch c {
                case "g":
                    let spec = MotionSpec(motion: .firstLine, count: count)
                    count = nil
                    completeMotion(spec)
                case "e", "E":
                    let spec = MotionSpec(
                        motion: c == "e" ? .wordEndBackward : .wordEndBackwardBig, count: count)
                    count = nil
                    completeMotion(spec)
                case "_":
                    let spec = MotionSpec(motion: .lastNonBlank, count: count)
                    count = nil
                    completeMotion(spec)
                case "v":
                    count = nil
                    doGv()
                case "t":
                    count = nil
                    effects.append(.command("buffer.nextTab"))
                case "T":
                    count = nil
                    effects.append(.command("buffer.previousTab"))
                case "j": doDisplayMotion(true)
                case "k": doDisplayMotion(false)
                case "q", "w":
                    exitVisual()
                    count = nil
                    effects.append(.command("lsp.format"))
                case "n": doGn(false)
                case "N": doGn(true)
                case "J": doVisualJoin(true)
                case "u": doVisualOperator(.lowercase)
                case "U": doVisualOperator(.uppercase)
                case "~": doVisualOperator(.toggleCase)
                case "f", "F":
                    exitVisual()
                    doGf()
                case "x":
                    exitVisual()
                    doGx()
                case "c" where options.commentary:
                    doVisualCommentary()
                case "s" where options.surround:
                    pendingGsVisual = true
                case "h", "H":
                    let kind: VisualKind = c == "h" ? .char : .line
                    enterSelect(kind)
                default: cancelVisualPending()
                }
            }
            return
        }
        switch key {
        case .esc, .ctrl("c"):
            exitVisual()
            pendingRegisterName = false
            cancelPendingCounts()
        case .ctrl("w"):
            pendingCtrlW = true
        case .ctrl("^"):
            effects.append(.command("buffer.alternate"))
        case .ctrl("v"):
            if var v = visual {
                v.kind = v.kind == .block ? .char : .block
                v.toEol = false
                visual = v
                mode = visualMode(v.kind)
            }
        case .ctrl("g"):
            if let v = visual { mode = selectMode(v.kind) }
        case .ctrl("a"): doAddSubtract(1)
        case .ctrl("x"): doAddSubtract(-1)
        case .ctrl("o"): doJumpList(-1)
        case .ctrl("i"), .tab: doJumpList(1)
        case .ctrl("e"): doScrollViewport(true)
        case .ctrl("y"): doScrollViewport(false)
        case .enter:
            let spec = MotionSpec(motion: .nextLineFirstNonBlank, count: count)
            count = nil
            completeMotion(spec)
        case .alt(let c): doMoveLineKey(c)
        case .char(let c) where c.value >= 48 && c.value <= 57 && (count != nil || c != "0"):
            pushCountDigit(c)
        case .char("\""):
            pendingRegisterName = true
        case .char(let c):
            dispatchVisualChar(c)
        default:
            break
        }
    }

    func dispatchVisualChar(_ c: Unicode.Scalar) {
        if pendingRegisterName {
            pendingRegisterName = false
            if let name = RegisterName.fromChar(c) {
                registerPrefix = (name, "\"\(Character(c))")
            }
            return
        }
        switch c {
        case "v":
            if visual?.kind == .char {
                exitVisual()
            } else if var v = visual {
                v.kind = .char
                visual = v
                mode = .visual
            }
        case "V":
            if visual?.kind == .line {
                exitVisual()
            } else if var v = visual {
                v.kind = .line
                v.toEol = false
                visual = v
                mode = .visualLine
            }
        case "o":
            if var v = visual {
                swap(&v.anchor, &cursor)
                visual = v
                syncGoal()
            }
        case "O": visualSwapCorner()
        case "d", "x": doVisualOperator(.delete)
        case "y": doVisualOperator(.yank)
        case "c": doVisualOperator(.change)
        case "S" where options.surround:
            count = nil
            pendingVisualSurround = true
        case "s" where sneakEnabled:
            pendingSneak = PendingSneak(
                backward: false, buf: "", op: nil,
                motionCount: count, easymotion: false)
            count = nil
        case ";" where lastSneak != nil:
            let mc = count
            count = nil
            doSneakRepeat(false, op: nil, motionCount: mc)
        case "," where lastSneak != nil:
            let mc = count
            count = nil
            doSneakRepeat(true, op: nil, motionCount: mc)
        case ">": doVisualOperator(.indentRight)
        case "<": doVisualOperator(.indentLeft)
        case "=":
            if indentProvider != nil {
                guard let v = visual else { return }
                let sel = expandVisualSelectionOverFolds(
                    chars, v.selection(chars, cursor), effectiveHiddenLines())
                noteLastVisual(v)
                let pre = (chars, cursor, undoSeq)
                let changed = reindentRangeWithProvider(sel.opRange(chars))
                if changed {
                    bumpTextVersion()
                    modified = true
                    pushUndoSnapshotTaken(pre)
                }
                visual = nil
                mode = .normal
                count = nil
                syncGoal()
                clampCursor()
            } else {
                exitVisual()
                count = nil
                effects.append(.command("lsp.format"))
            }
        case "u": doVisualOperator(.lowercase)
        case "U": doVisualOperator(.uppercase)
        case "~": doVisualOperator(.toggleCase)
        case "J": doVisualJoin(false)
        case "g": pendingG = true
        case "f", "F", "t", "T":
            let kind: FindOf
            switch c {
            case "f": kind = .toNext
            case "F": kind = .toPrev
            case "t": kind = .tillNext
            default: kind = .tillPrev
            }
            pendingFind = PendingFind(kind: kind, op: nil, motionCount: count, easymotion: false)
            count = nil
        case "i", "a":
            pendingTextobj = (outer: c == "a", op: nil, count: count)
            count = nil
        case "m": pendingSetMark = true
        case "'", "`":
            pendingMark = PendingMark(exact: c == "`", op: nil, motionCount: count)
            count = nil
        case "z": pendingZ = true
        case "Z": pendingZZ = true
        case "I", "A": doVisualBlockInsert(right: c == "A")
        case "p": doVisualPut()
        case "r":
            count = nil
            _ = takeRegister()
            pendingReplace = true
        case ":":
            if let v = visual { noteLastVisual(v) }
            count = nil
            pendingEx = "'<,'>"
            pendingExFromVisual = true
        case "/": beginSearch(.forward)
        case "?": beginSearch(.backward)
        case "n": doSearchRepeat(false)
        case "N": doSearchRepeat(true)
        case "[", "]": pendingBracket = c
        case "\r":
            let spec = MotionSpec(motion: .nextLineFirstNonBlank, count: count)
            count = nil
            completeMotion(spec)
        default:
            if let spec = parseMotion("\(countPrefix())\(Character(c))") {
                count = nil
                completeMotion(spec)
            } else {
                cancelPendingCounts()
            }
        }
    }

    func selectTextObject(_ spec: TextObjectSpec, count cnt: Int) {
        guard let range = text_objectRange(spec, cnt) else { return }
        if range.kind == .linewise {
            let firstLine = lineOf(chars, range.start)
            let cursorLine = lineOf(chars, cursor)
            if var v = visual {
                v.kind = .line
                if cursorLine != firstLine { v.anchor = range.start }
                v.toEol = false
                visual = v
            }
            mode = .visualLine
            let last = clampNormalCursor(chars, max(0, range.end - 1))
            cursor = clampNormalCursor(chars, lineStart(chars, last))
        } else {
            if var v = visual {
                v.kind = .char
                v.anchor = range.start
                v.toEol = false
                visual = v
            }
            mode = .visual
            cursor = clampNormalCursor(chars, max(0, range.end - 1))
        }
        syncGoal()
    }

    func doVisualOperator(_ op: Operator) {
        openBlockVisualFolds()
        guard let v = visual else { return }
        let sel = expandVisualSelectionOverFolds(
            chars, v.selection(chars, cursor),
            effectiveHiddenLines())
        let (_, register) = takeRegister()
        noteLastVisual(v)
        let pre = (chars, cursor, undoSeq)
        let out = applyVisualOperator(chars, sel, op, shiftwidth)
        let changed = out.changed || out.text != charsToString(chars)
        assignText(toChars(out.text))
        bumpTextVersion()
        cursor = out.cursor
        if let content = out.content {
            let action: RegisterAction
            switch op {
            case .yank: action = .yank
            case .delete: action = .delete
            default: action = .change
            }
            let large =
                (op == .delete || op == .change)
                && (sel.kind == .line || content.isLarge())
            if op == .delete || op == .change || op == .yank {
                registers.store(register, content, action, large)
            }
        }
        if op == .yank && options.highlightedyank {
            let ranges = sel.ranges.map { $0.lowerBound..<$0.upperBound }
            if ranges.contains(where: { $0.lowerBound < $0.upperBound }) {
                effects.append(.yankHighlight(ranges: ranges))
            }
        }
        if changed && op.modifiesText { modified = true }
        visual = nil
        if out.enterInsert {
            startInsertSession(dot: nil, insertStart: cursor, times: 1, snapshot: pre)
        } else {
            if changed && op.modifiesText { pushUndoSnapshotTaken(pre) }
            mode = .normal
        }
        syncGoal()
        clampCursor()
    }

    func doVisualBlockInsert(right: Bool) {
        openBlockVisualFolds()
        guard let v = visual else { return }
        if v.kind != .block {
            let sel = v.selection(chars, cursor)
            cursor = right ? max(0, sel.ranges[0].upperBound - 1) : sel.ranges[0].lowerBound
            visual = nil
            noteLastVisual(v)
            mode = .normal
            startInsertSession(
                dot: nil, insertStart: cursor, times: 1,
                snapshot: (chars, cursor, undoSeq))
            return
        }
        let sel = v.selection(chars, cursor)
        let lines = sel.ranges.map { lineOf(chars, $0.lowerBound) }
        let column: Int
        if right {
            column =
                sel.ranges.map { r -> Int in
                    let li = lineOf(chars, r.lowerBound)
                    let (_, le) = lineRangeByIndex(chars, li)
                    return contentEnd(chars, le) - lineStart(chars, r.lowerBound)
                }.max() ?? sel.blockLeft
        } else {
            column = sel.blockLeft
        }
        let firstLs = lineStart(chars, sel.ranges[0].lowerBound)
        cursor = min(firstLs + column, lineEndContent(chars, sel.ranges[0].lowerBound))
        visual = nil
        noteLastVisual(v)
        insertSession = InsertSession(
            dot: nil, undoSnapshot: (chars, cursor, undoSeq),
            insertStart: cursor, times: 1,
            block: BlockInsert(column: column, lines: lines, typed: ""))
        mode = .insert
    }

    func doVisualPut() {
        openBlockVisualFolds()
        guard let v = visual else { return }
        let sel = expandVisualSelectionOverFolds(
            chars, v.selection(chars, cursor),
            effectiveHiddenLines())
        let (_, register) = takeRegister()
        let replaced = sel.content(chars)
        let actionLarge = sel.kind == .line || replaced.isLarge()
        pushUndo()
        let out = applyVisualOperator(chars, sel, .delete, shiftwidth)
        assignText(toChars(out.text))
        bumpTextVersion()
        cursor = out.cursor
        if let content = registers.get(register) {
            if chars.isEmpty && content.kind == .linewise {
                assignText(toChars(content.rows().joined(separator: "\n")))
                bumpTextVersion()
                cursor = 0
            } else if content.kind == .charwise && sel.kind == .char {
                let at = sel.ranges.first?.lowerBound ?? cursor
                let (text, newCursor) = applyPut(chars, at, content, after: false, count: 1)
                assignText(text)
                bumpTextVersion()
                cursor = newCursor
            } else {
                let (text, newCursor) = applyPut(chars, cursor, content, after: false, count: 1)
                assignText(text)
                bumpTextVersion()
                cursor = newCursor
            }
        }
        registers.store(register, replaced, .delete, actionLarge)
        modified = true
        exitVisual()
        syncGoal()
        clampCursor()
    }

    func doVisualReplace(_ c: Unicode.Scalar) {
        guard let v = visual else { return }
        let sel = v.selection(chars, cursor)
        noteLastVisual(v)
        let pre = (chars, cursor, undoSeq)
        var working = chars
        var changed = false
        for range in sel.ranges {
            for i in range.lowerBound..<min(range.upperBound, chars.count) {
                if working[i] != "\n" && working[i] != "\r" && working[i] != c {
                    working[i] = c
                    changed = true
                }
            }
        }
        visual = nil
        mode = .normal
        if changed {
            assignText(working)
            bumpTextVersion()
            modified = true
            pushUndoSnapshotTaken(pre)
        }
        cursor = sel.ranges.first?.lowerBound ?? 0
        clampCursor()
        motionCtx.goalColumn = .column(colOf(chars, cursor))
    }

    func doVisualReplaceEnter() {
        guard let v = visual else { return }
        if v.kind != .block {
            doVisualReplace("\r")
            return
        }
        let sel = v.selection(chars, cursor)
        noteLastVisual(v)
        let pre = (chars, cursor, undoSeq)
        var out: VChars = []
        var pos = 0
        var changed = false
        for range in sel.ranges {
            let s = min(range.lowerBound, chars.count)
            let e = min(max(s, range.upperBound), chars.count)
            if e <= s { continue }
            out.append(contentsOf: chars[pos..<s])
            let le = lineEnd(chars, s)
            if le > 0 && le < chars.count && chars[le - 1] == "\r" && chars[le] == "\n" {
                out.append(contentsOf: ["\r", "\n"])
            } else {
                out.append("\n")
            }
            pos = e
            changed = true
        }
        out.append(contentsOf: chars[min(pos, chars.count)...])
        visual = nil
        mode = .normal
        if changed {
            assignText(out)
            bumpTextVersion()
            modified = true
            pushUndoSnapshotTaken(pre)
        }
        cursor = sel.ranges.first?.lowerBound ?? 0
        clampCursor()
        motionCtx.goalColumn = .column(colOf(chars, cursor))
    }

    func doVisualJoin(_ noSpace: Bool) {
        let sel = visualSelections()
        guard let firstSeg = sel.first, let lastSeg = sel.last else { return }
        let first = lineOf(chars, firstSeg.lowerBound)
        let lastChar = min(chars.count - 1, max(firstSeg.lowerBound, lastSeg.upperBound - 1))
        let last = lineOf(chars, max(0, lastChar))
        if last <= first { return }
        let cnt = last - first + 1
        exitVisual()
        joinLines(first, last, noSpace: noSpace, count: cnt)
    }

    // MARK: - Select mode

    func enterSelect(_ kind: VisualKind) {
        count = nil
        visual = VisualState(kind: kind, anchor: cursor)
        mode = selectMode(kind)
    }

    func dispatchSelect(_ key: Key) {
        switch key {
        case .esc, .ctrl("c"):
            exitVisual()
            cancelPendingCounts()
        case .ctrl("g"):
            if let v = visual { mode = visualMode(v.kind) }
        case .ctrl("v"):
            if var v = visual {
                v.kind = v.kind == .block ? .char : .block
                v.toEol = false
                visual = v
                mode = selectMode(v.kind)
            }
        case .char(let c): selectType(c, key: key)
        case .enter: selectType("\n", key: key)
        case .tab: selectType("\t", key: key)
        case .backspace: selectType(nil, key: key)
        case .alt(let c): doMoveLineKey(c)
        case .ctrl: break
        case .left, .right, .up, .down, .home, .end:
            dispatchVisual(arrowMotionChar(key))
        }
    }

    func selectType(_ typed: Unicode.Scalar?, key: Key) {
        openBlockVisualFolds()
        guard let v = visual else { return }
        let sel = expandVisualSelectionOverFolds(
            chars, v.selection(chars, cursor),
            effectiveHiddenLines())
        let pre = (chars, cursor, undoSeq)
        if sel.ranges.allSatisfy({ $0.isEmpty }) && typed == nil {
            noteLastVisual(v)
            lastChange = nil
            visual = nil
            startInsertSession(dot: nil, insertStart: cursor, times: 1, snapshot: pre)
            return
        }
        noteLastVisual(v)
        let blockCtx: BlockInsert? =
            sel.kind == .block
            ? BlockInsert(
                column: sel.blockLeft,
                lines: sel.ranges.map { lineOf(chars, $0.lowerBound) },
                typed: typed.map { String(Character($0)) } ?? "")
            : nil
        let dotBody: String? = sel.kind == .char ? "gh" : (sel.kind == .line ? "gH" : nil)
        let (_, register) = takeRegister()
        let out = applyVisualOperator(chars, sel, .delete, shiftwidth)
        assignText(toChars(out.text))
        bumpTextVersion()
        cursor = out.cursor
        if out.changed { modified = true }
        if let content = out.content {
            let action: RegisterAction = sel.kind == .line ? .delete : .change
            let large = sel.kind == .line || content.isLarge()
            registers.store(register, content, action, large)
        }
        visual = nil
        if let block = blockCtx {
            let ranges = lineRanges(chars)
            if let first = block.lines.first, first < ranges.count {
                let (ls, le) = ranges[first]
                cursor = min(ls + block.column, le)
            }
            insertSession = InsertSession(
                dot: nil, undoSnapshot: pre,
                insertStart: cursor, times: 1, block: block)
            mode = .insert
            syncGoal()
            return
        }
        let dot = dotBody.map {
            DotChange(prefix: "", count: nil, body: $0, insert: "", enterInsert: true)
        }
        startInsertSession(dot: dot, insertStart: cursor, times: 1, snapshot: pre)
        if let c = typed { insertChar(c, key) }
        syncGoal()
    }

    // MARK: - Search

    func beginSearch(_ dir: SearchDirection) {
        let cnt = count
        count = nil
        _ = takeRegister()
        pendingSearch = SearchInput(
            dir: dir, origin: cursor, buf: "", count: cnt,
            histPos: nil, histSaved: "")
    }

    func refreshSearchPreview(_ input: SearchInput) {
        if input.buf.isEmpty || !search.options.incsearch {
            cursor = input.origin
        } else if let m = search.incsearchMatch(chars, input.origin, input.buf, input.dir) {
            cursor = snapHiddenCursorPos(m.0)
        } else {
            cursor = input.origin
        }
        syncGoal()
    }

    func dispatchSearchInput(_ key: Key) {
        guard var input = pendingSearch else { return }
        pendingSearch = nil
        switch key {
        case .esc, .ctrl("c"):
            cursor = input.origin
            syncGoal()
        case .enter:
            let dir = input.dir
            let cnt = input.count ?? 1
            let pat = input.buf
            input.buf = ""
            if pat.isEmpty {
                if let m = search.nextDir(chars, input.origin, dir, cnt) {
                    recordJump(input.origin)
                    setContextMarkAt(input.origin)
                    cursor = m.0
                    revealCursorIfHidden()
                    syncGoal()
                    adjustViewportForCursor()
                }
            } else {
                do {
                    try search.setPattern(pat, dir)
                    registers.setSearchText(pat)
                    if let m = search.nextDir(chars, input.origin, dir, cnt) {
                        recordJump(input.origin)
                        setContextMarkAt(input.origin)
                        cursor = m.0
                        revealCursorIfHidden()
                        syncGoal()
                        adjustViewportForCursor()
                    } else {
                        effects.append(.message("E486: Pattern not found: \(pat)"))
                        cursor = input.origin
                        syncGoal()
                    }
                } catch {
                    effects.append(.message((error as? VimError)?.message ?? "\(error)"))
                    cursor = input.origin
                    syncGoal()
                }
            }
        case .backspace, .ctrl("h"):
            if !input.buf.isEmpty { input.buf.removeLast() }
            refreshSearchPreview(input)
            pendingSearch = input
        case .char(let c):
            input.buf.append(Character(c))
            refreshSearchPreview(input)
            pendingSearch = input
        case .ctrl("u"):
            input.buf = ""
            refreshSearchPreview(input)
            pendingSearch = input
        case .ctrl("w"):
            deleteWordBeforeCursor(&input.buf)
            refreshSearchPreview(input)
            pendingSearch = input
        case .up, .down:
            let hist = search.history
            if key == .up {
                switch input.histPos {
                case nil:
                    if let last = hist.last {
                        input.histSaved = input.buf
                        input.buf = last
                        input.histPos = hist.count - 1
                    }
                case 0: break
                case let p?:
                    input.histPos = p - 1
                    input.buf = hist[p - 1]
                }
            } else {
                if let p = input.histPos {
                    if p + 1 < hist.count {
                        input.histPos = p + 1
                        input.buf = hist[p + 1]
                    } else {
                        input.histPos = nil
                        input.buf = input.histSaved
                        input.histSaved = ""
                    }
                }
            }
            refreshSearchPreview(input)
            pendingSearch = input
        case .tab:
            pendingSearch = input
        default:
            pendingSearch = input
        }
    }

    func deleteWordBeforeCursor(_ s: inout String) {
        var charsArr = Array(s)
        while let last = charsArr.last, last == " " || last == "\t" { charsArr.removeLast() }
        if let last = charsArr.last {
            if last.isLetter || last.isNumber || last == "_" {
                while let l = charsArr.last, l.isLetter || l.isNumber || l == "_" {
                    charsArr.removeLast()
                }
            } else {
                while let l = charsArr.last,
                    !(l.isLetter || l.isNumber || l == "_" || l == " " || l == "\t")
                {
                    charsArr.removeLast()
                }
            }
        }
        s = String(charsArr)
    }

    func doSearchRepeat(_ reverse: Bool) {
        let cnt = count ?? 1
        count = nil
        let dir = reverse ? search.direction.opposite : search.direction
        let lastDir = search.direction
        let pat = search.pattern
        if let m = search.nextDir(chars, cursor, dir, cnt) {
            recordJump(cursor)
            setContextMark()
            cursor = m.0
            revealCursorIfHidden()
            if !pat.isEmpty { try? search.setPattern(pat, lastDir) }
            syncGoal()
            adjustViewportForCursor()
        } else if !pat.isEmpty {
            effects.append(.message("E486: Pattern not found: \(pat)"))
        }
    }

    func doWordSearch(_ anchored: Bool, _ dir: SearchDirection) {
        let cnt = count ?? 1
        count = nil
        guard let (_, _, word) = wordAt(chars, cursor) else { return }
        let pat = wordSearchPattern(word, anchored)
        search.setWordPattern(pat, dir)
        registers.setSearchText(pat)
        if let m = search.nextDir(chars, cursor, dir, cnt) {
            recordJump(cursor)
            setContextMark()
            cursor = m.0
            revealCursorIfHidden()
            syncGoal()
            adjustViewportForCursor()
        }
    }

    func doOperatorSearch(_ reverse: Bool) {
        guard let opCtx = pendingOperator else { return }
        pendingOperator = nil
        let cnt = multiplyCounts(opCtx.opCount, count) ?? 1
        count = nil
        let dir = reverse ? search.direction.opposite : search.direction
        guard let m = search.nextDir(chars, cursor, dir, cnt) else {
            cancelPendingCounts()
            effects.append(.message("E486: Pattern not found: \(search.pattern)"))
            return
        }
        let start = m.0
        if start == cursor {
            cancelPendingCounts()
            return
        }
        let range = OpRange(start: min(cursor, start), end: max(cursor, start), kind: .charwise)
        let body = "\(opCtx.op.keys)\(reverse ? "N" : "n")"
        executeOperator(
            opCtx.op, range, opCtx.register,
            DotParts(prefix: opCtx.prefixKeys, count: opCtx.opCount, bodyAfter: body))
    }

    func doGn(_ backward: Bool) {
        let opCtx = pendingOperator
        pendingOperator = nil
        let cnt = multiplyCounts(opCtx?.opCount, count) ?? 1
        count = nil
        guard let m = gnTarget(backward, cnt) else {
            cancelPendingCounts()
            let pat = search.pattern
            if !pat.isEmpty { effects.append(.message("E486: Pattern not found: \(pat)")) }
            return
        }
        recordJump(cursor)
        setContextMark()
        if let opCtx = opCtx {
            let range = OpRange(start: m.0, end: max(m.1, m.0), kind: .charwise)
            let body = "\(opCtx.op.keys)\(backward ? "gN" : "gn")"
            executeOperator(
                opCtx.op, range, opCtx.register,
                DotParts(
                    prefix: opCtx.prefixKeys,
                    count: cnt > 1 ? cnt : opCtx.opCount,
                    bodyAfter: body))
            return
        }
        let visualChar = mode == .visual && visual?.kind == .char
        if visualChar {
            visual?.kind = .char
            visual?.toEol = false
            mode = .visual
            let head = backward ? m.0 : max(m.0, m.1 - 1)
            cursor = clampNormalCursor(chars, head)
        } else if backward {
            let anchor = clampNormalCursor(chars, max(0, m.1 - 1))
            visual = VisualState(kind: .char, anchor: anchor)
            mode = .visual
            cursor = clampNormalCursor(chars, m.0)
        } else {
            visual = VisualState(kind: .char, anchor: m.0)
            mode = .visual
            cursor = clampNormalCursor(chars, max(m.0, m.1 - 1))
        }
        syncGoal()
    }

    func gnTarget(_ backward: Bool, _ cnt: Int) -> (Int, Int)? {
        let pattern = search.pattern
        if pattern.isEmpty { return nil }
        let currentMatch: (Int, Int)? = {
            guard mode == .visual, let v = visual, v.kind == .char else { return nil }
            let sel = v.selection(chars, cursor)
            guard sel.ranges.count == 1 else { return nil }
            let s = sel.ranges[0].lowerBound
            let e = sel.ranges[0].upperBound
            if let im = search.incsearchMatch(chars, s, pattern, .forward), im.0 == s, im.1 == e {
                return (s, e)
            }
            return nil
        }()
        let visualChar = mode == .visual && visual?.kind == .char
        var result: (Int, Int)?
        for _ in 0..<max(1, min(cnt, 100_000)) {
            let m: (Int, Int)?
            if let cur = result {
                m = search.nextDir(chars, cur.0, backward ? .backward : .forward, 1)
            } else if visualChar && !backward {
                let inside = search.nextDir(chars, cursor, .backward, 1).flatMap { s, e in
                    (s < cursor && e > cursor) ? (s, e) : nil
                }
                if let mIn = inside, cursor + 1 < mIn.1 {
                    m = mIn
                } else {
                    let at = search.incsearchMatch(chars, cursor, pattern, .forward)
                    if let at = at, at.0 == cursor && cursor + 1 < at.1 {
                        m = at
                    } else {
                        m = search.nextDir(chars, cursor, .forward, 1)
                    }
                }
            } else if visualChar {
                m = search.nextDir(chars, cursor, .backward, 1)
            } else if let cur = currentMatch {
                m = search.nextDir(chars, cur.0, backward ? .backward : .forward, 1)
            } else if backward {
                m = search.incsearchMatch(chars, cursor, pattern, .backward)
            } else {
                if let prev = search.nextDir(chars, cursor, .backward, 1),
                    prev.0 < cursor && prev.1 > cursor
                {
                    m = prev
                } else {
                    m = search.incsearchMatch(chars, cursor, pattern, .forward)
                }
            }
            result = m
            if result == nil { break }
        }
        return result
    }

    // MARK: - Sneak / easymotion

    func dispatchSneakInput(_ key: Key) {
        guard var pending = pendingSneak else { return }
        pendingSneak = nil
        switch key {
        case .char(let c):
            pending.buf.append(Character(c))
            if pending.buf.unicodeScalars.count < 2 {
                pendingSneak = pending
                return
            }
            let target = pending.buf
            pending.buf = ""
            completeSneak(
                target, pending.backward, pending.op, pending.motionCount,
                record: true, easymotionOrigin: pending.easymotion)
        case .backspace:
            if !pending.buf.isEmpty { pending.buf.removeLast() }
            pendingSneak = pending
        default:
            cancelPending()
        }
    }

    func doSneakRepeat(_ reverse: Bool, op: OpCtx?, motionCount: Int?) {
        guard let last = lastSneak else {
            cancelPendingCounts()
            return
        }
        let backward = last.backward != reverse
        completeSneak(
            last.target, backward, op, motionCount, record: false, easymotionOrigin: false)
    }

    func completeSneak(
        _ target: String, _ backward: Bool, _ op: OpCtx?, _ motionCount: Int?,
        record: Bool, easymotionOrigin: Bool
    ) {
        let total = multiplyCounts(op?.opCount, motionCount) ?? 1
        let isSurround = op?.surround != nil
        if record && !backward && easymotionLabelsActive(easymotionOrigin) && !isSurround {
            _ = beginEasymotionInner(.twoChar, target, op, "s\(target)")
            return
        }
        guard let start = sneakTarget(charsToString(chars), cursor, target, backward, total) else {
            cancelPendingCounts()
            return
        }
        if record {
            lastSneak = LastSneak(backward: backward, target: target)
        }
        if let opCtx = op {
            let range: OpRange
            if backward {
                range = OpRange(start: start, end: cursor, kind: .charwise)
            } else {
                let targetLen = target.unicodeScalars.count
                range = OpRange(
                    start: cursor, end: min(chars.count, start + targetLen), kind: .charwise)
            }
            let motionDigits = motionCount.map(String.init) ?? ""
            let body = "\(opCtx.op.keys)\(motionDigits)\(backward ? "S" : "s")\(target)"
            executeOperator(
                opCtx.op, range, opCtx.register,
                DotParts(prefix: opCtx.prefixKeys, count: opCtx.opCount, bodyAfter: body))
            return
        }
        cursor = start
        syncGoal()
    }

    func easymotionLabelsActive(_ plugOrigin: Bool) -> Bool {
        easymotionOverlay || (plugOrigin && options.easymotion)
    }

    @discardableResult
    public func beginEasymotion(_ kind: EasymotionKind, _ target: String) -> EasymotionBegin {
        if !easymotionValidTarget(kind, target) { return .noMatch }
        let op = pendingOperator
        pendingOperator = nil
        let bodyAfter = kind == .twoChar ? "s\(target)" : "f\(target)"
        return beginEasymotionInner(kind, target, op, bodyAfter)
    }

    @discardableResult
    func beginEasymotionInner(
        _ kind: EasymotionKind, _ target: String, _ op: OpCtx?,
        _ bodyAfter: String
    ) -> EasymotionBegin {
        cancelPendingCounts()
        let cands = easymotionCandidates(charsToString(chars), cursor, target, kind)
        switch cands.count {
        case 0:
            return .noMatch
        case 1:
            resolveEasymotion(kind, target, cands[0].offset, "", op, bodyAfter)
            return .jumped
        default:
            pendingEasymotion = PendingEasymotion(
                kind: kind, target: target, candidates: cands,
                typed: "", op: op, bodyAfter: bodyAfter)
            return .pending
        }
    }

    func resolveEasymotion(
        _ kind: EasymotionKind, _ target: String, _ offset: Int,
        _ typedLabel: String, _ op: OpCtx?, _ bodyAfter: String
    ) {
        if kind == .twoChar {
            lastSneak = LastSneak(backward: false, target: target)
        }
        if let opCtx = op {
            let range = OpRange(
                start: cursor,
                end: min(chars.count, offset + target.unicodeScalars.count),
                kind: .charwise)
            let body = "\(opCtx.op.keys)\(bodyAfter)\(typedLabel)"
            executeOperator(
                opCtx.op, range, opCtx.register,
                DotParts(prefix: opCtx.prefixKeys, count: opCtx.opCount, bodyAfter: body))
            return
        }
        cursor = offset
        syncGoal()
    }

    func dispatchEasymotionInput(_ key: Key) {
        guard var session = pendingEasymotion else { return }
        pendingEasymotion = nil
        switch key {
        case .esc, .ctrl("c"):
            cancelPendingCounts()
        case .char(let c):
            session.typed.append(Character(c))
            let narrowed = session.candidates.filter { $0.label.hasPrefix(session.typed) }
            if narrowed.isEmpty {
                cancelPendingCounts()
                return
            }
            if narrowed.count == 1 && narrowed[0].label == session.typed {
                let cand = narrowed[0]
                resolveEasymotion(
                    session.kind, session.target, cand.offset,
                    session.typed, session.op, session.bodyAfter)
                return
            }
            session.candidates = narrowed
            pendingEasymotion = session
        default:
            cancelPendingCounts()
        }
    }

    // MARK: - Put / undo / redo / dot

    func doPut(_ after: Bool) {
        doPutInner(after: after, cursorAfter: false, body: after ? "p" : "P")
    }

    func doPutInner(after: Bool, cursorAfter: Bool, body: String) {
        let cnt = count ?? 1
        count = nil
        let (prefix, register) = takeRegister()
        guard let content = registers.get(register) else { return }
        let curLine = lineOf(chars, cursor)
        let rows = max(1, content.rows().count)
        pushUndo()
        let (text, putCursor) = applyPut(chars, cursor, content, after: after, count: cnt)
        let newCursor: Int
        if !cursorAfter {
            newCursor = putCursor
        } else {
            switch content.kind {
            case .charwise: newCursor = putCursor + 1
            case .linewise:
                let first = after ? curLine + 1 : curLine
                let afterLine = first + rows * cnt
                let lastLine = lineOf(text, text.count)
                let li = afterLine <= lastLine ? afterLine : min(afterLine - 1, lastLine)
                newCursor = lineRangeByIndex(text, li).0
            case .blockwise: newCursor = putCursor
            }
        }
        assignText(text)
        bumpTextVersion()
        cursor = newCursor
        modified = true
        lastChange = DotChange(
            prefix: prefix, count: cnt, body: body, insert: "", enterInsert: false)
        syncGoal()
        clampCursor()
    }

    func doUndo() {
        if let handler = externalUndoHandler, handler(false) { return }
        if let (text, cur, seq) = undoStack.popLast() {
            redoStack.append((chars, cursor, undoSeq))
            undoSeq = seq
            assignText(text)
            bumpTextVersion()
            cursor = cur
            revealCursorIfHidden()
            modified = true
            syncGoal()
            clampCursor()
        }
    }

    func doRedo() {
        if let handler = externalUndoHandler, handler(true) { return }
        if let (text, cur, seq) = redoStack.popLast() {
            undoStack.append((chars, cursor, undoSeq))
            undoSeq = seq
            assignText(text)
            bumpTextVersion()
            cursor = cur
            revealCursorIfHidden()
            modified = true
            syncGoal()
            clampCursor()
        }
    }

    func doUndoLine() {
        // Simplified `U`: undo the latest single-line change run.
        guard !undoStack.isEmpty else { return }
        // Find newest transition that changed exactly one line.
        func singleChanged(_ before: VChars, _ after: VChars) -> Int? {
            let bl = charsToString(before).split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
            let al = charsToString(after).split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
            if bl.count != al.count { return nil }
            var found: Int?
            for i in 0..<bl.count where bl[i] != al[i] {
                if found != nil { return nil }
                found = i
            }
            return found
        }
        let stackLen = undoStack.count
        var target: Int?
        for i in stride(from: stackLen - 1, through: 0, by: -1) {
            let before = undoStack[i].0
            let after = i + 1 < stackLen ? undoStack[i + 1].0 : chars
            if before == after { continue }
            guard let line = singleChanged(before, after) else { return }
            target = line
            break
        }
        guard let t = target else { return }
        var boundary = stackLen
        for i in stride(from: stackLen - 1, through: 0, by: -1) {
            let before = undoStack[i].0
            let after = i + 1 < stackLen ? undoStack[i + 1].0 : chars
            if before == after { continue }
            if singleChanged(before, after) != t { break }
            boundary = i
        }
        if boundary == stackLen { return }
        let snapText = charsToString(undoStack[boundary].0)
        let snapLines = snapText.split(separator: "\n", omittingEmptySubsequences: false).map(
            String.init)
        if t >= snapLines.count { return }
        var lines = charsToString(chars).split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        if t >= lines.count { return }
        if lines[t] == snapLines[t] { return }
        lines[t] = snapLines[t]
        pushUndo()
        assignText(toChars(lines.joined(separator: "\n")))
        bumpTextVersion()
        cursor = undoStack[boundary].1
        revealCursorIfHidden()
        modified = true
        syncGoal()
        clampCursor()
    }

    func doDot() {
        guard let change = lastChange else { return }
        let dotCount = count
        count = nil
        _ = takeRegister()
        let cnt = dotCount ?? change.count
        var notation = ""
        if let n = cnt { notation += String(n) }
        notation += change.prefix
        notation += change.body
        notation += change.insert
        if change.enterInsert { notation += "<Esc>" }
        if dotDepth > 50 {
            effects.append(.message("E223: recursive dot-repeat"))
            return
        }
        if !takeExpansion() {
            expansionExhausted("E223: recursive dot-repeat")
            return
        }
        dotDepth += 1
        for key in parseKeys(notation) {
            if keyBudget == 0 { break }
            feedKeyInner(key)
        }
        dotDepth -= 1
    }

    // MARK: - Pages, jumps, gv/gi, macros

    func doPage(_ down: Bool) {
        let cnt = count ?? 1
        count = nil
        let lines = max(1, multiplyCounts(max(1, pageLines / 2), cnt) ?? Int.max)
        pageMotion(down, lines)
    }

    func doPageFull(_ down: Bool) {
        let cnt = count ?? 1
        count = nil
        let lines = max(1, multiplyCounts(pageLines, cnt) ?? Int.max)
        pageMotion(down, lines)
    }

    func pageMotion(_ down: Bool, _ lines: Int) {
        syncMotionFoldView()
        let motion: Motion = down ? .down : .up
        let spec = MotionSpec(motion: motion, count: lines)
        if let op = pendingOperator {
            pendingOperator = nil
            let eff = effectiveSpec(spec, op.opCount)
            var ctx = motionCtx
            if let range = rangeForMotion(chars, cursor, eff, &ctx) {
                motionCtx = ctx
                let body = "\(op.op.keys)\(down ? "<C-D>" : "<C-U>")"
                executeOperator(
                    op.op, range, op.register,
                    DotParts(prefix: op.prefixKeys, count: op.opCount, bodyAfter: body))
            }
            return
        }
        completeMotion(spec)
    }

    func doGi() {
        if pendingOperator != nil {
            cancelPending()
            return
        }
        guard let pos = lastInsertPos else { return }
        count = nil
        let p = min(max(0, pos), chars.count)
        let lineEndPos = lineEndContent(chars, min(p, max(0, chars.count - 1)))
        cursor = min(p, lineEndPos)
        startInsertSession(
            dot: nil, insertStart: cursor, times: 1, snapshot: (chars, cursor, undoSeq))
    }

    func doJumpList(_ step: Int) {
        let cnt = count ?? 1
        count = nil
        for _ in 0..<cnt {
            let before = cursor
            if VimState.stepPosition(
                &jumpList, &jumpIndex, &cursor,
                backward: step < 0, textLen: chars.count
            ) {
                setContextMarkAt(before)
            }
        }
        clampCursor()
        syncGoal()
    }

    func doChangeList(_ backward: Bool) {
        let cnt = count ?? 1
        count = nil
        for _ in 0..<cnt {
            _ = VimState.stepPosition(
                &changeList, &changeIndex, &cursor,
                backward: backward, textLen: chars.count)
        }
        clampCursor()
        syncGoal()
    }

    func playMacro(_ reg: Unicode.Scalar) {
        if reg == ":" {
            let times = count ?? 1
            count = nil
            if !takeExpansion() {
                expansionExhausted("E223: recursive macro")
                return
            }
            if let cmd = lastExCommand {
                for _ in 0..<times { runEx(cmd) }
            }
            return
        }
        let keys: [Key]
        if reg == "@" {
            keys = lastMacro.flatMap { macros[$0] } ?? []
        } else {
            lastMacro = reg
            keys = macros[reg] ?? []
        }
        if macroDepth > 50 {
            effects.append(.message("E223: recursive macro"))
            return
        }
        if !takeExpansion() {
            expansionExhausted("E223: recursive macro")
            return
        }
        macroDepth += 1
        for k in keys {
            if keyBudget == 0 { break }
            feedKeyInner(k)
        }
        macroDepth -= 1
    }

    // MARK: - Ex command input / execution

    func dispatchExInput(_ key: Key) {
        guard var buf = pendingEx else { return }
        pendingEx = nil
        if pendingExQuote {
            pendingExQuote = false
            switch key {
            case .esc: buf.append("\u{1b}")
            case .enter: buf.append("\r")
            case .char(let c): buf.append(Character(c))
            case .ctrl(let c):
                if let code = Unicode.Scalar(c.value >= 97 ? c.value - 96 : c.value) {
                    buf.append(Character(code))
                }
            case .tab: buf.append("\t")
            default: break
            }
            pendingEx = buf
            return
        }
        switch key {
        case .ctrl("v"):
            pendingExQuote = true
            pendingEx = buf
        case .esc, .ctrl("c"):
            pendingExFromVisual = false
            exHistPos = nil
            exHistSaved = ""
        case .enter:
            if !buf.isEmpty && exHistory.last != buf {
                exHistory.append(buf)
                if exHistory.count > 100 { exHistory.removeFirst() }
            }
            exHistPos = nil
            exHistSaved = ""
            if pendingExFromVisual {
                pendingExFromVisual = false
                exitVisual()
            }
            runEx(buf)
        case .backspace, .ctrl("h"):
            if !buf.isEmpty { buf.removeLast() }
            pendingEx = buf
        case .char(let c):
            buf.append(Character(c))
            pendingEx = buf
        case .ctrl("u"):
            buf = ""
            pendingEx = buf
        case .ctrl("w"):
            deleteWordBeforeCursor(&buf)
            pendingEx = buf
        case .up, .down:
            if key == .up {
                switch exHistPos {
                case nil:
                    if let last = exHistory.last {
                        exHistSaved = buf
                        buf = last
                        exHistPos = exHistory.count - 1
                    }
                case 0: break
                case let p?:
                    exHistPos = p - 1
                    buf = exHistory[p - 1]
                }
            } else if let p = exHistPos {
                if p + 1 < exHistory.count {
                    exHistPos = p + 1
                    buf = exHistory[p + 1]
                } else {
                    exHistPos = nil
                    buf = exHistSaved
                    exHistSaved = ""
                }
            }
            pendingEx = buf
        default:
            pendingEx = buf
        }
    }

    func runEx(_ input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { lastExCommand = trimmed }
        if runExConfigCommand(input) { return }
        let cmd: ExCommand
        do {
            cmd = try parseEx(input)
        } catch {
            effects.append(.message((error as? VimError)?.message ?? "\(error)"))
            return
        }
        let needsState: Bool
        switch cmd {
        case .normal:
            needsState = true
        case .global(_, _, _, let inner):
            if let parsed = try? parseEx(inner) {
                switch parsed {
                case .normal, .global: needsState = true
                default: needsState = false
                }
            } else {
                needsState = false
            }
        default:
            needsState = false
        }
        if needsState {
            runExGlobalNormal(cmd)
            return
        }
        let preChars = chars
        let preCursor = cursor
        let ctx = ExContext(
            filename: filename, modified: modified,
            lastSubstitute: lastSubstitute, marks: markLines(),
            shiftwidth: shiftwidth)
        var confQueue = confirmations
        confirmations = []
        let out = executeEx(charsToString(chars), cursor, &search, cmd, ctx) { _, _, _ in
            if confQueue.isEmpty { return false }
            return confQueue.removeFirst()
        }
        confirmations = confQueue + confirmations
        registers.setSearchText(search.pattern)
        if charsToString(oChars(out.text)) != charsToString(preChars) {
            pushUndoSnapshot(preChars, preCursor)
            assignText(toChars(out.text))
            bumpTextVersion()
            modified = true
        }
        cursor = out.cursor
        if let header = hiddenHeaderLine(effectiveHiddenLines(), lineOf(chars, cursor)) {
            cursor = firstNonblank(chars, lineRangeByIndex(chars, header))
        }
        syncGoal()
        if let (reg, deletedText) = out.deleted {
            storeDeletedLines(reg, deletedText)
        }
        if let (reg, yankedText) = out.yanked {
            storeYankedLines(reg, yankedText)
        }
        if let body = out.lastSubstitute { lastSubstitute = body }
        for fx in out.effects {
            switch fx {
            case .clearHighlight:
                effects.append(.command("vim.clearSearchHighlight"))
            case .write(let path, let range):
                effects.append(.write(path: path, range: range))
            case .quit:
                effects.append(.quit)
            case .writeQuit(let onlyIfModified, let force, let path, let range):
                effects.append(
                    .writeQuit(
                        onlyIfModified: onlyIfModified, force: force,
                        path: path, range: range))
            case .edit(let path, let force):
                effects.append(.edit(path: path, force: force))
            case .bufferDelete(let range, let name, let force):
                effects.append(.bufferDelete(range: range, name: name, force: force))
            case .bufferSwitch(let range, let name, let force):
                effects.append(.bufferSwitch(range: range, name: name, force: force))
            case .command(let id):
                effects.append(.command(id))
            }
        }
        let wholeBufferWrite: Bool = {
            if case .write(_, let range) = out.effects.first ?? .clearHighlight {
                if let r = range {
                    return r.lowerBound == 0 && r.upperBound == chars.filter { $0 == "\n" }.count
                }
                return true
            }
            if case .writeQuit(_, _, _, let range) = out.effects.first ?? .clearHighlight {
                if let r = range {
                    return r.lowerBound == 0 && r.upperBound == chars.filter { $0 == "\n" }.count
                }
                return true
            }
            return false
        }()
        _ = wholeBufferWrite
        if let first = out.effects.first {
            switch first {
            case .write(_, let range), .writeQuit(_, _, _, let range):
                let newlineCount = chars.filter { $0 == "\n" }.count
                let whole =
                    range == nil || (range!.lowerBound == 0 && range!.upperBound == newlineCount)
                if whole { modified = false }
            default: break
            }
        }
        if let msg = out.message { effects.append(.message(msg)) }
    }

    func oChars(_ s: String) -> VChars { toChars(s) }

    func storeDeletedLines(_ reg: RegisterName, _ text: String) {
        let content = RegisterContent.linewise(text)
        switch reg {
        case .blackHole: break
        case .unnamed:
            registers.store(reg, content, .delete, true)
        default:
            registers.store(reg, content, .delete, true)
            registers.store(.unnamed, content, .delete, true)
        }
    }

    func storeYankedLines(_ reg: RegisterName, _ text: String) {
        let content = RegisterContent.linewise(text)
        switch reg {
        case .blackHole: break
        case .unnamed:
            registers.store(reg, content, .yank, false)
        default:
            registers.store(reg, content, .yank, true)
            registers.store(.unnamed, content, .yank, true)
        }
    }

    func resolveExRange(_ range: AddressRange?) throws -> (Int, Int) {
        let chars = toChars(text)
        let ctx = ExContext(
            filename: filename, modified: modified,
            lastSubstitute: lastSubstitute, marks: markLines(),
            shiftwidth: shiftwidth)
        return try resolveRangeLines(range, chars, cursor, ctx, &search)
    }

    func feedNormalKeysStr(_ keys: String) {
        for var key in parseKeys(keys) {
            if keyBudget == 0 { break }
            if case .char(let c) = key {
                if c == "\u{1b}" {
                    key = .esc
                } else if c == "\r" {
                    key = .enter
                } else if c == "\u{3}" {
                    key = .ctrl("c")
                }
            }
            feedKeyInner(key)
        }
        if mode == .insert || mode == .replace {
            leaveInsert()
        } else if mode == .visual || mode == .visualLine || mode == .visualBlock {
            exitVisual()
        }
        clampCursor()
    }

    func runExGlobalNormal(_ cmd: ExCommand) {
        let pre = (chars, cursor, undoSeq)
        undoSuppress += 1
        switch cmd {
        case .normal(let range, let keys):
            do {
                let (first, last) = try resolveExRange(range)
                var delta = 0
                for li in first...last {
                    let total = max(1, lineRanges(chars).count)
                    let target = min(max(0, li + delta), total - 1)
                    gotoLineStart(target)
                    let before = total
                    feedNormalKeysStr(keys)
                    delta += max(1, lineRanges(chars).count) - before
                }
            } catch {
                effects.append(.message((error as? VimError)?.message ?? "\(error)"))
            }
        case .global(let range, let pattern, let invert, let inner):
            runGlobalLines(range: range, pattern: pattern, invert: invert, inner: inner)
        default: break
        }
        undoSuppress = max(0, undoSuppress - 1)
        if chars != pre.0 {
            pushUndoSnapshotTaken(pre)
            modified = true
        }
        clampCursor()
        syncGoal()
    }

    func runGlobalLines(
        range: AddressRange?, pattern: String, invert: Bool, inner: String
    ) {
        let first: Int
        let last: Int
        if let r = range {
            do {
                let res = try resolveExRange(r)
                first = res.0
                last = res.1
            } catch {
                effects.append(.message((error as? VimError)?.message ?? "\(error)"))
                return
            }
        } else {
            first = 0
            last = max(0, lineRanges(chars).count - 1)
        }
        let pat = pattern.isEmpty ? search.pattern : pattern
        if pat.isEmpty {
            effects.append(.message("E35: No previous regular expression"))
            return
        }
        let caseSens = caseSensitivity(pat, search.options)
        guard let re = try? compileWithCase(pat, caseSens) else {
            effects.append(.message("invalid pattern"))
            return
        }
        try? search.setPattern(pat, .forward)
        registers.setSearchText(pat)
        var matched: [Int] = []
        for li in first...max(first, last) {
            let (ls, le) = lineRangeByIndex(chars, li)
            let line = sliceToString(chars, ls..<le)
            if re.isMatch(in: line) != invert { matched.append(li) }
        }
        if inner.trimmingCharacters(in: .whitespaces).isEmpty {
            if let lastM = matched.last { gotoLineStart(lastM) }
            if !matched.isEmpty {
                let lines = matched.map { li -> String in
                    let (ls, le) = lineRangeByIndex(chars, li)
                    return sliceToString(chars, ls..<le)
                }
                effects.append(.message(lines.joined(separator: "\n")))
            }
            return
        }
        let savedEx = lastExCommand
        var delta = 0
        for li in matched {
            let total = max(1, lineRanges(chars).count)
            let target = min(max(0, li + delta), total - 1)
            gotoLineStart(target)
            let before = total
            let fxBefore = effects.count
            if let parsed = try? parseEx(inner), case .normal(_, let keys) = parsed {
                var stripped = keys.trimmingCharacters(in: .whitespaces)
                if stripped.isEmpty { stripped = keys }
                feedNormalKeysStr(keys)
            } else {
                runEx(inner)
            }
            let tail = effects[fxBefore...].filter { fx in
                if case .message(let m) = fx { return !m.hasPrefix("E") }
                return true
            }
            effects.removeSubrange(fxBefore...)
            effects.append(contentsOf: tail)
            delta += max(1, lineRanges(chars).count) - before
        }
        lastExCommand = savedEx
    }

    func gotoLineStart(_ li: Int) {
        let (ls, _) = lineRangeByIndex(chars, li)
        cursor = ls
        syncGoal()
    }

    func runExConfigCommand(_ input: String) -> Bool {
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return false }
        // Leading digit/range before undo/redo/echo.
        if let nameStart = trimmed.firstIndex(where: { $0.isLetter }) {
            let prefix = String(trimmed[..<nameStart])
            if !prefix.isEmpty && prefix.allSatisfy({ $0.isNumber || "%$.,+-".contains($0) }) {
                let rest = String(trimmed[nameStart...])
                let parts = rest.split(
                    separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                let namePart = String(parts[0])
                let args =
                    parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
                let name = namePart.hasSuffix("!") ? String(namePart.dropLast()) : namePart
                if ["u", "un", "und", "undo"].contains(name) {
                    let jump = prefix.allSatisfy({ $0.isNumber }) ? Int(prefix) : nil
                    execExUndo(args, jump: jump)
                    return true
                }
                if ["redo", "red", "echo", "ech"].contains(name) {
                    effects.append(.message("E481: No range allowed: \(trimmed)"))
                    return true
                }
            }
        }
        if let first = trimmed.unicodeScalars.first,
            (first.value >= 48 && first.value <= 57) || first == "%" || first == "$" || first == "."
        {
            return false
        }
        let firstWS = trimmed.firstIndex(where: { $0.isWhitespace })
        let namePart = firstWS.map { String(trimmed[..<$0]) } ?? trimmed
        let after = firstWS.map { String(trimmed[$0...]) } ?? ""
        let force = namePart.hasSuffix("!")
        let name = force ? String(namePart.dropLast()) : namePart
        let args = after.trimmingCharacters(in: .whitespaces)
        switch name {
        case "set", "setlocal", "setglobal":
            if args.isEmpty {
                effects.append(.message(options.describeAll()))
                return true
            }
            for token in args.split(whereSeparator: { $0.isWhitespace }).map(String.init) {
                if token.hasSuffix("?") {
                    do {
                        effects.append(.message(try options.queryToken(token)))
                    } catch {
                        effects.append(.message((error as? VimError)?.message ?? "\(error)"))
                        return true
                    }
                    continue
                }
                let toggling = token.hasSuffix("!")
                do {
                    try options.applyToken(token)
                } catch {
                    effects.append(.message((error as? VimError)?.message ?? "\(error)"))
                    syncOptions()
                    return true
                }
                if toggling {
                    let base = String(token.dropLast())
                    switch canonicalOption(base) {
                    case "number": effects.append(.command("editor.toggleLineNumbers"))
                    case "relativenumber":
                        effects.append(.command("editor.toggleRelativeLineNumbers"))
                    case "wrap": effects.append(.command("editor.toggleWrap"))
                    default: break
                    }
                }
            }
            syncOptions()
            return true
        case "history":
            effects.append(
                .command(args.hasPrefix("/") ? "vim.searchHistory" : "vim.commandHistory"))
            return true
        case "registers":
            effects.append(.command("vim.showRegisters"))
            return true
        case "jumps":
            effects.append(.command("vim.showJumps"))
            return true
        case "marks":
            effects.append(.command("vim.showMarks"))
            return true
        case "nmap":
            effects.append(.command(after.isEmpty ? "vim.listMappings" : "vim.listLeaderMappings"))
            return true
        case "u", "un", "und", "undo":
            execExUndo(args, jump: nil)
            return true
        case "redo", "red":
            if force {
                effects.append(.message("E477: No ! allowed: \(namePart)"))
            } else if !args.isEmpty {
                effects.append(.message("E488: Trailing characters: \(args)"))
            } else if let handler = externalUndoHandler, handler(true) {
                // Editor-backed undo authority handled the redo.
            } else if redoStack.isEmpty {
                effects.append(.message("Already at newest change"))
            } else {
                doRedo()
            }
            return true
        case "echo", "ech":
            if force {
                effects.append(.message("E477: No ! allowed: \(namePart)"))
            } else {
                effects.append(.message(evalEcho(args)))
            }
            return true
        default:
            return false
        }
    }

    func execExUndo(_ args: String, jump: Int?) {
        let allDigits = !args.isEmpty && args.allSatisfy { $0.isNumber }
        if !args.isEmpty && !allDigits {
            effects.append(.message("E488: Trailing characters: \(args)"))
            return
        }
        if allDigits || jump != nil {
            let target = Int(args) ?? jump ?? 0
            if !undoToSeq(target) {
                effects.append(.message("E830: Undo number \(target) not found"))
            }
            return
        }
        if let handler = externalUndoHandler, handler(false) {
            // Editor-backed undo authority handled the undo.
        } else if undoStack.isEmpty {
            effects.append(.message("Already at oldest change"))
        } else {
            doUndo()
        }
    }

    func undoToSeq(_ target: Int) -> Bool {
        let savedHandler = externalUndoHandler
        externalUndoHandler = nil
        defer { externalUndoHandler = savedHandler }
        if target == undoSeq { return true }
        let budget = undoStack.count + redoStack.count + 1
        if target < undoSeq {
            if !undoStack.contains(where: { $0.2 == target }) { return false }
            for _ in 0..<budget {
                if undoSeq == target { break }
                doUndo()
            }
        } else {
            if !redoStack.contains(where: { $0.2 == target }) { return false }
            for _ in 0..<budget {
                if undoSeq == target { break }
                doRedo()
            }
        }
        return undoSeq == target
    }

    func evalEcho(_ args: String) -> String {
        let trimmed = args.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "" }
        return evalEchoExpression(args)
    }

    // MARK: - Display motions, add/subtract

    func doDisplayMotion(_ down: Bool) {
        let cnt = count ?? 1
        count = nil
        if !options.wrap || wrapWidth == 0 {
            completeMotion(MotionSpec(motion: down ? .down : .up, count: cnt))
            return
        }
        let target = displayMotionOffset(down, cnt)
        if let plugin = pendingPluginOp {
            pendingPluginOp = nil
            if case .comment(let opCount) = plugin {
                let range = rangeBetweenDisplay(target)
                let body = "gc\(down ? "gj" : "gk")"
                executeCommentary(range, dotBody: body, dotCount: opCount)
                return
            }
        }
        if let ps = pendingSurround, case .motion(let preCount) = ps {
            pendingSurround = nil
            let total = multiplyCounts(preCount, cnt) ?? 1
            let digits = total > 1 ? String(total) : ""
            let range = rangeBetweenDisplay(target)
            pendingSurround = .char(
                .wrapRange(
                    start: range.start, end: range.end,
                    dot: "gsa\(digits)\(down ? "gj" : "gk")"))
            return
        }
        if let op = pendingOperator {
            pendingOperator = nil
            let range = rangeBetweenDisplay(target)
            let body = "\(op.op.keys)\(down ? "gj" : "gk")"
            executeOperator(
                op.op, range, op.register,
                DotParts(prefix: op.prefixKeys, count: op.opCount, bodyAfter: body))
            return
        }
        cursor = target
        clampCursor()
        syncGoal()
    }

    func displaySegments() -> [(Int, Int)] {
        let width = max(1, wrapWidth)
        var segs: [(Int, Int)] = []
        for (ls, le) in lineRanges(chars) {
            if le - ls <= width {
                segs.append((ls, le))
            } else {
                var s = ls
                while s < le {
                    let e = min(s + width, le)
                    segs.append((s, e))
                    s = e
                }
            }
        }
        if segs.isEmpty { segs.append((0, 0)) }
        return segs
    }

    func displayMotionOffset(_ down: Bool, _ cnt: Int) -> Int {
        let segs = displaySegments()
        let cur = min(cursor, chars.count)
        let idx =
            segs.firstIndex { cur >= $0.0 && cur < $0.1 }
            ?? segs.lastIndex { cur >= $0.0 && cur <= $0.1 }
            ?? (segs.count - 1)
        let (segStart, _) = segs[idx]
        let col = cur - segStart
        let targetIdx = down ? min(idx + cnt, segs.count - 1) : max(0, idx - cnt)
        let (ts, te) = segs[targetIdx]
        return te > ts ? min(ts + col, te - 1) : ts
    }

    func rangeBetweenDisplay(_ target: Int) -> OpRange {
        let cur = clampNormalCursor(chars, cursor)
        let tgt = clampNormalCursor(chars, target)
        let cl = lineOf(chars, cur)
        let tl = lineOf(chars, tgt)
        if cl == tl {
            let lo = min(cur, tgt)
            let hi = max(cur, tgt)
            return OpRange(start: lo, end: hi + 1, kind: .charwise)
        }
        let first = min(cl, tl)
        let last = max(cl, tl)
        return OpRange(
            start: lineRangeByIndex(chars, first).0,
            end: lineRangeByIndex(chars, last).1, kind: .linewise)
    }

    func doAddSubtract(_ sign: Int) {
        let typedCount = count
        count = nil
        let capped = min(typedCount ?? 1, Int(Int32.max))
        let delta = capped * sign
        _ = takeRegister()
        let ranges = lineRanges(chars)
        if ranges.isEmpty { return }
        let (firstLine, lastLine, firstFrom): (Int, Int, Int)
        if visual != nil {
            let sels = visualSelections()
            let start = sels.first?.lowerBound ?? cursor
            let end = sels.last.map { max($0.upperBound, $0.lowerBound + 1) } ?? cursor + 1
            firstLine = min(lineOf(chars, start), ranges.count - 1)
            lastLine = min(lineOf(chars, max(0, end - 1)), ranges.count - 1)
            firstFrom = start
        } else {
            let li = min(lineOf(chars, cursor), ranges.count - 1)
            firstLine = li
            lastLine = li
            firstFrom = cursor
        }
        var edits: [(Int, Int, VChars, Int)] = []
        for (off, li) in (firstLine...lastLine).enumerated() {
            let (ls, le) = ranges[li]
            let from = off == 0 ? max(firstFrom, ls) : ls
            if let e = addSubtractEdit(ls, le, from, delta) {
                edits.append(e)
            }
        }
        if edits.isEmpty { return }
        let wasVisual = visual
        pushUndo()
        var out = chars
        var firstStart = edits[0].3
        for (s, e, repl, numStart) in edits.reversed() {
            out.replaceSubrange(min(s, out.count)..<min(max(s, e), out.count), with: repl)
            firstStart = numStart
        }
        assignText(out)
        bumpTextVersion()
        modified = true
        cursor = firstStart
        if let v = wasVisual {
            noteLastVisual(v)
            exitVisual()
        }
        clampCursor()
        lastChange = DotChange(
            prefix: "", count: typedCount, body: sign > 0 ? "<C-a>" : "<C-x>",
            insert: "", enterInsert: false)
    }

    func addSubtractEdit(_ ls: Int, _ le: Int, _ from: Int, _ delta: Int) -> (
        Int, Int, VChars, Int
    )? {
        var i = from
        let contentEnd = contentEnd(chars, le)
        while i < contentEnd {
            let c = chars[i]
            let isMinus =
                c == "-" && i + 1 < contentEnd && chars[i + 1].value >= 48
                && chars[i + 1].value <= 57
                && (i == ls || !(chars[i - 1].value >= 48 && chars[i - 1].value <= 57))
            let isDigit =
                c.value >= 48 && c.value <= 57
                && (i == ls || !(chars[i - 1].value >= 48 && chars[i - 1].value <= 57) || isMinus)
            if isDigit || isMinus {
                let start = i
                let negative = isMinus
                var j = isMinus ? i + 1 : i
                var numText: String
                if !negative && j + 1 < contentEnd && chars[j] == "0"
                    && (chars[j + 1] == "x" || chars[j + 1] == "X")
                {
                    j += 2
                    var hexDigits = ""
                    while j < contentEnd, let sc = Optional(chars[j]), sc.isASCIIHexDigit {
                        hexDigits.append(Character(sc))
                        j += 1
                    }
                    if hexDigits.isEmpty {
                        i += 1
                        continue
                    }
                    let parsed = Int(hexDigits, radix: 16) ?? 0
                    let value = parsed + delta
                    let absVal = abs(value)
                    var hd = String(absVal, radix: 16)
                    if hd.count < hexDigits.count {
                        hd = String(repeating: "0", count: hexDigits.count - hd.count) + hd
                    }
                    if hexDigits.contains(where: { $0.isUppercase }) { hd = hd.uppercased() }
                    numText = (value < 0 ? "-" : "") + "0x" + hd
                } else {
                    var digitRun = ""
                    while j < contentEnd, chars[j].value >= 48, chars[j].value <= 57 {
                        digitRun.append(Character(chars[j]))
                        j += 1
                    }
                    if digitRun.isEmpty {
                        i += 1
                        continue
                    }
                    let octal =
                        digitRun.count > 1 && digitRun.hasPrefix("0")
                        && !digitRun.contains(where: { $0 == "8" || $0 == "9" })
                    let parsed = Int(digitRun, radix: octal ? 8 : 10) ?? 0
                    let value = (negative ? -parsed : parsed) + delta
                    if octal {
                        let absVal = abs(value)
                        var od = String(absVal, radix: 8)
                        if od.count < digitRun.count {
                            od = String(repeating: "0", count: digitRun.count - od.count) + od
                        }
                        numText = (value < 0 ? "-" : "") + od
                    } else {
                        numText = String(value)
                    }
                }
                return (start, j, toChars(numText), start)
            }
            i += 1
        }
        return nil
    }
}
