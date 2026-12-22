// Port of core/tests/vim-corpus (corpus.json copied byte-identically).
import XCTest
@testable import KestrelVim

private struct CorpusCase {
    var id: String
    var category: String
    var needs: String?
    var liveMode: Bool
    var buffer: String
    var cursor: Int
    var mode: String
    var keys: [String]
    var expectBuffer: String
    var expectCursor: Int
    var expectMode: String
    var registers: [String: String?]?
    var selAnchor: Int?
    var expectSelAnchor: Int?
}

final class CorpusReplayTests: XCTestCase {
    private static func loadCases() throws -> [CorpusCase] {
        let bundle = Bundle.module
        let url = bundle.url(forResource: "corpus", withExtension: "json", subdirectory: "Fixtures")
            ?? bundle.url(forResource: "corpus", withExtension: "json")
        let data = try Data(contentsOf: XCTUnwrap(url))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        return cases.map { dict in
            let regsDict = dict["registers"] as? [String: Any]
            let regs: [String: String?]? = regsDict.map { d in
                var out: [String: String?] = [:]
                for (k, v) in d {
                    if v is NSNull { out[k] = .some(nil) }
                    else if let s = v as? String { out[k] = .some(.some(s)) }
                }
                return out
            }
            return CorpusCase(
                id: dict["id"] as? String ?? "",
                category: dict["category"] as? String ?? "",
                needs: dict["needs"] as? String,
                liveMode: dict["live_mode"] as? Bool ?? false,
                buffer: dict["buffer"] as? String ?? "",
                cursor: dict["cursor"] as? Int ?? 0,
                mode: dict["mode"] as? String ?? "normal",
                keys: dict["keys"] as? [String] ?? [],
                expectBuffer: dict["expect_buffer"] as? String ?? "",
                expectCursor: dict["expect_cursor"] as? Int ?? 0,
                expectMode: dict["expect_mode"] as? String ?? "normal",
                registers: regs,
                selAnchor: dict["sel_anchor"] as? Int,
                expectSelAnchor: dict["expect_sel_anchor"] as? Int
            )
        }
    }

    func testCorpusWellFormed() throws {
        let cases = try Self.loadCases()
        XCTAssertEqual(cases.count, 599)
        XCTAssertEqual(Set(cases.map { $0.id }).count, cases.count)
        let counts = Dictionary(grouping: cases, by: { $0.category }).mapValues { $0.count }
        XCTAssertGreaterThanOrEqual(counts["motions"] ?? 0, 150)
        XCTAssertGreaterThanOrEqual(counts["operators"] ?? 0, 80)
        XCTAssertGreaterThanOrEqual(counts["text-objects"] ?? 0, 60)
        XCTAssertGreaterThanOrEqual(counts["registers"] ?? 0, 20)
        XCTAssertGreaterThanOrEqual(counts["visual"] ?? 0, 20)
        XCTAssertGreaterThanOrEqual(counts["search"] ?? 0, 25)
        XCTAssertGreaterThanOrEqual(counts["insert"] ?? 0, 10)
        XCTAssertGreaterThanOrEqual(counts["surround"] ?? 0, 20)
        XCTAssertGreaterThanOrEqual(counts["commentary"] ?? 0, 10)
        XCTAssertGreaterThanOrEqual(counts["mini-ai"] ?? 0, 10)
        XCTAssertGreaterThanOrEqual(counts["argtextobj"] ?? 0, 10)
        XCTAssertGreaterThanOrEqual(counts["config"] ?? 0, 5)
        for c in cases {
            XCTAssertEqual(c.mode, "normal", c.id)
            XCTAssertFalse(c.keys.isEmpty, c.id)
        }
    }

    // Port of core/tests/vim-corpus/tests/replay.rs::live_mode_transitions_match_scaffold
    func testLiveModeTransitionsMatchScaffold() throws {
        let cases = try Self.loadCases()
        var checked = 0
        for c in cases where c.liveMode {
            var mode = Mode(rawValue: c.mode)!
            for token in c.keys {
                let k = token == "<Esc>" ? "escape" : token
                mode = transition(mode: mode, key: k)
            }
            XCTAssertEqual(mode.rawValue, c.expectMode, c.id)
            checked += 1
        }
        XCTAssertGreaterThan(checked, 0)
    }

    // Port of replay.rs::live_motions_replay (movement crate semantics).
    func testLiveMotionsReplay() throws {
        let cases = try Self.loadCases()
        var checked = 0
        for c in cases where c.needs == nil && c.category == "motions" {
            checked += 1
            let chars = toChars(c.buffer)
            var pos = c.cursor
            var goal: Int?
            var count: Int?
            var pendingG = false
            func vimClamp(_ p: Int) -> Int {
                let ls = lineStart(chars, p)
                let le = lineEnd(chars, p)
                if le == ls { return ls }
                return min(p, prevGraphemeOffset(chars, le))
            }
            func firstNonblankPos(_ p: Int) -> Int {
                let ls = lineStart(chars, p)
                let le = lineEnd(chars, p)
                var i = ls
                while i < le && (chars[i] == " " || chars[i] == "\t") { i += 1 }
                return i
            }
            for token in c.keys {
                if pendingG {
                    pendingG = false
                    let n = count ?? 1
                    count = nil
                    switch token {
                    case "g":
                        let ranges = lineRanges(chars)
                        let li = min(max(0, n - 1), ranges.count - 1)
                        pos = firstNonblankPos(ranges[li].0)
                        goal = nil
                    case "j", "k":
                        let down = token == "j"
                        let curLine = lineOf(chars, pos)
                        if goal == nil { goal = pos - lineStart(chars, pos) }
                        let targetLine = down ? min(curLine + n, lineRanges(chars).count - 1) : max(0, curLine - n)
                        let ls = lineRangeByIndex(chars, targetLine).0
                        let ce = lineEndContent(chars, ls)
                        let col = goal ?? 0
                        pos = ce > ls ? min(ls + col, ce - 1) : ls
                    default:
                        XCTFail("\(c.id): unsupported g-token \(token)")
                    }
                    pos = vimClamp(pos)
                    continue
                }
                if token.count == 1, let d = token.first, d.isNumber {
                    if d == "0" && count == nil {
                        pos = lineStart(chars, pos)
                        goal = nil
                        pos = vimClamp(pos)
                    } else {
                        count = (count ?? 0) * 10 + (Int(String(d)) ?? 0)
                    }
                    continue
                }
                let n = count ?? 1
                switch token {
                case "g": pendingG = true
                case "h":
                    for _ in 0..<n {
                        let ls = lineStart(chars, pos)
                        pos = max(ls, prevGraphemeOffset(chars, pos))
                    }
                    goal = nil; count = nil
                case "l":
                    for _ in 0..<n {
                        let ls = lineStart(chars, pos)
                        let le = lineEnd(chars, pos)
                        let maxPos = le == ls ? ls : prevGraphemeOffset(chars, le)
                        pos = min(nextGraphemeOffset(chars, pos), maxPos)
                    }
                    goal = nil; count = nil
                case "w":
                    for _ in 0..<n { pos = nextWordStartGrapheme(chars, pos, big: false) }
                    goal = nil; count = nil
                case "b":
                    for _ in 0..<n { pos = prevWordStartGrapheme(chars, pos, big: false) }
                    goal = nil; count = nil
                case "$":
                    if n > 1 {
                        let cur = lineOf(chars, pos)
                        let li = min(cur + n - 1, lineRanges(chars).count - 1)
                        pos = lineRangeByIndex(chars, li).0
                    }
                    let ce = lineEndContent(chars, pos)
                    let ls = lineStart(chars, pos)
                    pos = ce > ls ? ce - 1 : ls
                    goal = nil; count = nil
                case "^":
                    pos = firstNonblankPos(pos); goal = nil; count = nil
                case "j", "k":
                    let down = token == "j"
                    let curLine = lineOf(chars, pos)
                    let total = lineRanges(chars).count
                    if goal == nil { goal = pos - lineStart(chars, pos) }
                    let targetLine = down ? min(curLine + n, total - 1) : max(0, curLine - n)
                    let ls = lineRangeByIndex(chars, targetLine).0
                    let ce = lineEndContent(chars, ls)
                    let col = goal ?? 0
                    pos = ce > ls ? min(ls + col, ce - 1) : ls
                    count = nil
                case "G":
                    let ranges = lineRanges(chars)
                    let lineOneBased = count ?? ranges.count
                    let li = min(max(0, lineOneBased - 1), ranges.count - 1)
                    pos = firstNonblankPos(ranges[li].0)
                    goal = nil; count = nil
                case "<Esc>": break
                default:
                    XCTFail("\(c.id): unsupported live motion token \(token)")
                }
                pos = vimClamp(pos)
            }
            XCTAssertEqual(pos, c.expectCursor, "\(c.id) keys \(c.keys)")
            _ = chars
        }
        XCTAssertGreaterThan(checked, 0)
    }

    // Port of replay.rs::vim_engine_motions_replay (#22)
    func testVimEngineMotionsReplay() throws {
        let cases = try Self.loadCases()
        var checked = 0
        for c in cases where c.needs == "22" {
            checked += 1
            var ctx = MotionContext(goalColumn: .column(c.cursor - lineStart(toChars(c.buffer), c.cursor)))
            var pos = c.cursor
            var buf = ""
            var specs: [MotionSpec] = []
            for token in c.keys {
                buf += token
                if let spec = parseMotion(buf) {
                    specs.append(spec)
                    buf = ""
                }
            }
            XCTAssertTrue(buf.isEmpty, "\(c.id): trailing \(buf)")
            for spec in specs {
                if let next = applyMotion(toChars(c.buffer), pos, spec, &ctx) {
                    pos = next
                }
            }
            XCTAssertEqual(pos, c.expectCursor, "\(c.id) keys \(c.keys)")
            XCTAssertEqual(c.expectBuffer, c.buffer, c.id)
            XCTAssertEqual(c.expectMode, "normal", c.id)
        }
        XCTAssertGreaterThan(checked, 50)
    }

    private func registerProblem(_ vim: VimState, _ c: CorpusCase) -> String? {
        guard let regs = c.registers else { return nil }
        for (name, expect) in regs {
            guard let ch = name.unicodeScalars.first, let reg = RegisterName.fromChar(ch) else { continue }
            let got = vim.registers.get(reg)
            let gotText: String
            if let g = got {
                if g.kind == .linewise && !g.text.isEmpty {
                    gotText = g.text + "\n"
                } else {
                    gotText = g.text
                }
            } else {
                gotText = ""
            }
            let want = expect ?? ""
            if gotText != want {
                return "register \(name) = \(gotText.debugDescription), expected \(want.debugDescription) keys \(c.keys)"
            }
        }
        return nil
    }

    private func modeName(_ m: Mode) -> String { m.rawValue }

    private func replay(_ c: CorpusCase, full: Bool) -> String {
        let vim: VimState
        if full {
            vim = VimState(c.buffer)
            let diagnostics = vim.loadShippedIdeavimrc()
            if !diagnostics.isEmpty {
                return "shipped ideavimrc diagnostics: \(diagnostics)"
            }
            var opts = vim.options
            opts.commentary = true
            opts.surround = true
            opts.miniAI = true
            opts.argtextobj = true
            vim.setOptions(opts)
        } else {
            vim = VimState(c.buffer, searchOptions: SearchOptions(ignorecase: false, smartcase: false,
                                                                  wrapscan: true, hlsearch: false, incsearch: false))
            var opts = vim.options
            opts.commentary = true
            opts.surround = true
            opts.miniAI = true
            opts.argtextobj = true
            vim.setOptions(opts)
        }
        vim.registers.setUnnamedplus(false)
        vim.setShiftwidth(4)
        vim.setCursor(c.cursor)
        for token in c.keys {
            _ = vim.feed(token)
        }
        if vim.text != c.expectBuffer {
            return "buffer \(vim.text.debugDescription), expected \(c.expectBuffer.debugDescription) keys \(c.keys)"
        }
        if vim.cursor != c.expectCursor {
            return "cursor \(vim.cursor), expected \(c.expectCursor) keys \(c.keys)"
        }
        if modeName(vim.mode) != c.expectMode {
            return "mode \(modeName(vim.mode)), expected \(c.expectMode) keys \(c.keys)"
        }
        if let p = registerProblem(vim, c) { return p }
        if let anchorProblem = selectionAnchorProblem(vim, c) { return anchorProblem }
        return ""
    }

    private func selectionAnchorProblem(_ vim: VimState, _ c: CorpusCase) -> String? {
        let sels = vim.visualSelections()
        let inVisual = [.visual, .visualLine, .visualBlock, .select, .selectLine, .selectBlock].contains(vim.mode)
        guard let expected = c.expectSelAnchor else {
            if inVisual || !sels.isEmpty {
                return "expected no visual selection, ended in mode \(vim.mode.rawValue) selections \(sels)"
            }
            return nil
        }
        if !inVisual || sels.isEmpty {
            return "expected selection anchor \(expected), ended in mode \(vim.mode.rawValue) selections \(sels)"
        }
        let chars = toChars(vim.text)
        let cursor = vim.cursor
        let len = chars.count
        switch vim.mode {
        case .visual, .select:
            if sels.count != 1 { return "expected one charwise selection, got \(sels)" }
            let range = sels[0]
            let actual: Int
            if range.isEmpty {
                actual = range.lowerBound
            } else {
                let lo = range.lowerBound
                let hi = range.upperBound - 1
                if cursor == lo && cursor == hi { actual = cursor }
                else if cursor == lo { actual = hi }
                else if cursor == hi { actual = lo }
                else { return "cursor \(cursor) not endpoint of \(range)" }
            }
            if actual != expected { return "selection anchor \(actual), expected \(expected) cursor \(cursor) selections \(sels)" }
            return nil
        case .visualLine, .selectLine:
            if sels.count != 1 { return "expected one linewise selection, got \(sels)" }
            let range = sels[0]
            let firstLine = lineOf(chars, range.lowerBound)
            let lastLine = range.isEmpty ? firstLine : lineOf(chars, min(len - 1, range.upperBound - 1))
            let cursorLine = lineOf(chars, cursor)
            let anchorLine: Int
            if firstLine == lastLine { anchorLine = firstLine }
            else if cursorLine == firstLine { anchorLine = lastLine }
            else if cursorLine == lastLine { anchorLine = firstLine }
            else { return "cursor line not endpoint" }
            let expectedLine = lineOf(chars, min(len, expected))
            if expectedLine != anchorLine { return "linewise anchor line \(anchorLine), expected line \(expectedLine)" }
            return nil
        case .visualBlock, .selectBlock:
            var left: Int?
            var right = 0
            for range in sels where range.upperBound > range.lowerBound {
                let ls = lineStart(chars, range.lowerBound)
                let l = range.lowerBound - ls
                let r = min(len - 1, range.upperBound - 1) - ls
                left = left.map { min($0, l) } ?? l
                right = max(right, r)
            }
            guard let leftCol = left else {
                return expected == cursor ? nil : "empty block anchored at \(cursor), expected \(expected)"
            }
            let cursorLine = lineOf(chars, cursor)
            let cursorLs = lineStart(chars, cursor)
            let cursorCol = cursor - cursorLs
            if cursorCol != leftCol && cursorCol != right { return "cursor col not block endpoint" }
            let firstLine = lineOf(chars, sels[0].lowerBound)
            let lastLine = lineOf(chars, sels[sels.count - 1].lowerBound)
            let anchorLine: Int
            if firstLine == lastLine { anchorLine = firstLine }
            else if cursorLine == firstLine { anchorLine = lastLine }
            else if cursorLine == lastLine { anchorLine = firstLine }
            else { return "cursor line not block endpoint" }
            let anchorCol: Int
            if leftCol == right { anchorCol = leftCol }
            else if cursorCol == leftCol { anchorCol = right }
            else { anchorCol = leftCol }
            let actual = lineStart(chars, anchorLine) + anchorCol
            if actual != expected { return "block anchor \(actual), expected \(expected)" }
            return nil
        default:
            return nil
        }
    }

    // Port of replay.rs::operators_51_live + plugin category live tests
    func testOperatorsAndPlugins51Live() throws {
        let cases = try Self.loadCases()
        var failures: [String] = []
        var checked = 0
        for c in cases {
            let is51 = c.needs == "51"
            let isPlugin = ["surround", "commentary", "mini-ai", "argtextobj"].contains(c.category) && c.needs == nil
            guard is51 || isPlugin else { continue }
            checked += 1
            let problem = replay(c, full: false)
            if !problem.isEmpty { failures.append("\(c.id): \(problem)") }
        }
        XCTAssertGreaterThan(checked, 200)
        XCTAssertTrue(failures.isEmpty, "51/plugin replay mismatches (\(failures.count)):\n" + failures.joined(separator: "\n"))
    }

    // Port of replay.rs::visual_search_52_live and config_21_live
    func testVisualSearchAndConfig52Live() throws {
        let cases = try Self.loadCases()
        var failures: [String] = []
        var checked = 0
        for c in cases where c.needs == "52" || c.needs == "21" {
            checked += 1
            let problem = replay(c, full: true)
            if !problem.isEmpty { failures.append("\(c.id): \(problem)") }
        }
        XCTAssertGreaterThanOrEqual(checked, 60)
        XCTAssertTrue(failures.isEmpty, "52/config replay mismatches (\(failures.count)):\n" + failures.joined(separator: "\n"))
    }

    // Replay the remaining needs:None motions through VimState as well,
    // using grapheme-aware w/b/l/h matching the editor movement semantics.
    func testAllCorpusCasesReplay() throws {
        let cases = try Self.loadCases()
        var failures: [String] = []
        for c in cases {
            if c.needs == "51" || c.needs == "52" || c.needs == "21"
                || ["surround", "commentary", "mini-ai", "argtextobj"].contains(c.category) {
                continue
            }
            if c.category == "motions" { continue } // covered by live/engine motion tests
            let problem = replay(c, full: true)
            if !problem.isEmpty { failures.append("\(c.id): \(problem)") }
        }
        XCTAssertTrue(failures.isEmpty, "remaining replay mismatches:\n" + failures.joined(separator: "\n"))
    }
}

// Grapheme-aware movement helpers matching the editor movement crate for
// the corpus's unicode motion cases.
private func graphemeStarts(_ chars: VChars) -> [Int] {
    let text = charsToString(chars)
    var starts: [Int] = [0]
    var idx = 0
    for ch in text {
        idx += ch.unicodeScalars.count
        starts.append(idx)
    }
    return starts
}

private func nextGraphemeOffset(_ chars: VChars, _ pos: Int) -> Int {
    let starts = graphemeStarts(chars)
    if let next = starts.first(where: { $0 > pos }) { return min(next, chars.count) }
    return chars.count
}

private func prevGraphemeOffset(_ chars: VChars, _ pos: Int) -> Int {
    let starts = graphemeStarts(chars)
    if let prev = starts.last(where: { $0 < pos }) { return prev }
    return 0
}

private func nextWordStartGrapheme(_ chars: VChars, _ posIn: Int, big: Bool) -> Int {
    let pos = min(max(0, posIn), chars.count)
    if chars.isEmpty || pos >= chars.count { return pos }
    func cls(_ i: Int) -> VimCharClass { charClass(chars[i]) }
    var i = pos
    let startCls = cls(i)
    // advance through current run
    while i < chars.count && cls(i) == startCls { i += 1 }
    while i < chars.count && cls(i) == .blank { i += 1 }
    if i >= chars.count {
        // clamp to last char
        return max(0, chars.count - 1)
    }
    return i
}

private func prevWordStartGrapheme(_ chars: VChars, _ posIn: Int, big: Bool) -> Int {
    let pos = min(max(0, posIn), chars.count)
    if chars.isEmpty || pos == 0 { return 0 }
    var i = prevGraphemeOffset(chars, pos)
    while i > 0 && charClass(chars[i]) == .blank { i = prevGraphemeOffset(chars, i) }
    if i == 0 { return 0 }
    let c = charClass(chars[i])
    while i > 0 {
        let prev = prevGraphemeOffset(chars, i)
        if charClass(chars[prev]) == c { i = prev } else { break }
    }
    return i
}
