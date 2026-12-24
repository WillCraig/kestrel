// Port of core/crates/vim/src/state.rs: the Vim replay state machine.
import Foundation
import KestrelEditor

// MARK: - Helper types

struct DotChange {
    var prefix: String
    var count: Int?
    var body: String
    var insert: String
    var enterInsert: Bool
}

struct InsertSession {
    var dot: DotChange?
    var undoSnapshot: (VChars, Int, Int)
    var insertStart: Int
    var times: Int
    var block: BlockInsert?
}

struct BlockInsert {
    var column: Int
    var lines: [Int]
    var typed: String
}

struct LastVisual {
    var kind: VisualKind
    var anchor: (Int, Int)
    var head: (Int, Int)
    var toEol: Bool
}

enum SurroundState {
    case add
    case addAwaitChar(range: OpRange, bodyAfter: String)
    case addAwaitTag(range: OpRange, bodyAfter: String, buf: String)
    case deleteAwaitChar
    case changeAwaitOld
    case changeAwaitNew(old: Unicode.Scalar)
    case changeAwaitNewTag(old: Unicode.Scalar, buf: String)
}

struct OpCtx {
    var op: Operator
    var opCount: Int?
    var register: RegisterName
    var prefixKeys: String
    var surround: SurroundState?
}

enum FindOf { case toNext, toPrev, tillNext, tillPrev }

struct PendingFind {
    var kind: FindOf
    var op: OpCtx?
    var motionCount: Int?
    var easymotion: Bool
}

struct PendingMark {
    var exact: Bool
    var op: OpCtx?
    var motionCount: Int?
}

struct PendingSneak {
    var backward: Bool
    var buf: String
    var op: OpCtx?
    var motionCount: Int?
    var easymotion: Bool
}

struct LastSneak {
    var backward: Bool
    var target: String
}

struct PendingEasymotion {
    var kind: EasymotionKind
    var target: String
    var candidates: [EasymotionCandidate]
    var typed: String
    var op: OpCtx?
    var bodyAfter: String
}

struct SearchInput {
    var dir: SearchDirection
    var origin: Int
    var buf: String
    var count: Int?
    var histPos: Int?
    var histSaved: String
}

enum PluginOp {
    case comment(opCount: Int?)
}

enum SurroundJob: Equatable {
    case wrapRange(start: Int, end: Int, dot: String?)
    case changeNew(old: Unicode.Scalar)
}

enum SurroundPending: Equatable {
    case motion(count: Int?)
    case char(SurroundJob)
    case tag(job: SurroundJob, buf: String)
    case visualChar
    case visualTag(buf: String)
    case deleteChar
    case changeOld
}

enum MacroKind { case record, play }

let MAX_EXPANSIONS_PER_FEED = 512
let MAX_FEED_MAPPED_ROUNDS = 50

public final class VimState {
    var chars: VChars
    var textVersion: UInt64 = 0
    public var cursor: Int = 0
    public var mode: Mode = .normal
    var motionCtx = MotionContext()
    var motionFoldVersion: UInt64 = 0
    var foldHiddenEpoch: UInt64 = 0
    var directHiddenLines: [Range<Int>] = []
    var directHiddenActive = false
    public var registers = Registers()
    public var search: SearchState
    var shiftwidth = 8
    var shiftwidthExplicit = false
    var pageLines = 10
    var viewportTop = 0
    var visual: VisualState?
    var lastVisual: LastVisual?
    var count: Int?
    var opCount: Int?
    var registerPrefix: (RegisterName, String)?
    var pendingOperator: OpCtx?
    var pendingFind: PendingFind?
    var pendingMark: PendingMark?
    var pendingSetMark = false
    var pendingG = false
    var pendingBracket: Unicode.Scalar?
    var pendingTextobj: (outer: Bool, op: OpCtx?, count: Int?)?
    var pendingGsSurround = false
    var pendingVisualSurround = false
    var pendingGsVisual = false
    var sneakEnabled = false
    var pendingSneak: PendingSneak?
    var lastSneak: LastSneak?
    var easymotionOverlay = false
    var pendingEasymotion: PendingEasymotion?
    var pendingSearch: SearchInput?
    var pendingEx: String?
    var pendingExFromVisual = false
    var pendingExQuote = false
    var exHistory: [String] = []
    var exHistPos: Int?
    var exHistSaved = ""
    var undoSuppress = 0
    var pendingRegisterName = false
    var pendingMacro: MacroKind?
    var pendingReplace = false
    var pendingInsertRegister = false
    var insertNormalOnce = false
    var ctrlOFresh = false
    var jumpList: [Int] = []
    var jumpIndex: Int?
    var changeList: [Int] = []
    var changeIndex: Int?
    var insertSession: InsertSession?
    var lastInsertPos: Int?
    var lastChange: DotChange?
    var lastSubstitute: String?
    public var filename: String?
    public var workspaceRoot: String?
    public var commentstring = "// %s"
    var commentstringExplicit = false
    public var modified = false
    var undoStack: [(VChars, Int, Int)] = []
    var redoStack: [(VChars, Int, Int)] = []
    var undoSeq = 0
    var undoSeqHigh = 0
    var recording: Unicode.Scalar?
    var macros: [Unicode.Scalar: [Key]] = [:]
    var lastMacro: Unicode.Scalar?
    var lastExCommand: String?
    var macroDepth = 0
    var dotDepth = 0
    var expansionBudget = MAX_EXPANSIONS_PER_FEED
    var expansionCapped = false
    var keyBudget = 0
    var confirmations: [Bool] = []
    var effects: [VimEffect] = []
    public var options = VimOptions()
    /// Additive per-language indent hook: consulted for newline entry
    /// (`o`/`O`/Insert `<CR>`) and the `=` operator. When unset, the
    /// built-in filename-derived Vim smartindent applies.
    public var indentProvider: VimIndentProvider?
    public var foldState = FoldState()
    public var mappingTable = MappingTable()
    public var whichKeyModel = WhichKeyModel()
    var mappingBuffer: [Key] = []
    var mappingSinceMs: UInt64 = 0
    var nowMs: UInt64 = 0
    var mappingDepth = 0
    public var appliedConfig: VimConfig?
    /// When set by `EditorVimSession`, undo/redo route to the host
    /// `Editor`'s undo tree instead of this state's private snapshot
    /// stacks. The handler returns true when it handled the request.
    var externalUndoHandler: ((Bool) -> Bool)?
    var insertTimeout: Bool?
    var normalTimeout: Bool?
    var pendingCtrlW = false
    var pendingZ = false
    var pendingZZ = false
    var pendingGS = false
    var pendingPluginOp: PluginOp?
    var pendingSurround: SurroundPending?
    var wrapWidth = 0
    public var lastUnconsumedKey: Key?
    var savedTextVersionMark: UInt64 = 0

    public init(_ text: String, searchOptions: SearchOptions = SearchOptions()) {
        self.chars = toChars(text)
        self.search = SearchState(options: searchOptions)
    }

    public convenience init(text: String, options: SearchOptions = SearchOptions()) {
        self.init(text, searchOptions: options)
    }

    public static func withOptions(_ text: String, _ options: SearchOptions) -> VimState {
        VimState(text, searchOptions: options)
    }

    public var text: String {
        get { charsToString(chars) }
        set { chars = toChars(newValue) }
    }

    public func textVersionValue() -> UInt64 { textVersion }

    func bumpTextVersion() {
        textVersion = textVersion &+ 1
    }

    func assignText(_ newChars: VChars) {
        if !foldState.ranges.isEmpty || directHiddenActive {
            remapFoldTextChange(oldText: chars, newText: newChars)
        }
        adjustMarksBetween(&motionCtx.marks, chars, newChars)
        chars = newChars
    }

    func remapDirectHiddenLines(oldText: VChars, newText: VChars) {
        if directHiddenLines.isEmpty || oldText == newText { return }
        let oldStr = charsToString(oldText)
        let newStr = charsToString(newText)
        let oldLines = oldStr.split(separator: "\n", omittingEmptySubsequences: false).map(
            String.init)
        let newLines = newStr.split(separator: "\n", omittingEmptySubsequences: false).map(
            String.init)
        var prefix = 0
        while prefix < oldLines.count && prefix < newLines.count
            && oldLines[prefix] == newLines[prefix]
        {
            prefix += 1
        }
        var suffix = 0
        while suffix < oldLines.count - prefix && suffix < newLines.count - prefix
            && oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix]
        {
            suffix += 1
        }
        let oldMidEnd = oldLines.count - suffix
        let newMidCount = newLines.count - prefix - suffix
        let lineDelta = newMidCount - (oldMidEnd - prefix)
        var mappedLines: [Int] = []
        for range in directHiddenLines {
            for line in range {
                let l = min(max(0, line), max(0, oldLines.count - 1))
                if l < prefix {
                    mappedLines.append(l)
                } else if l >= oldMidEnd {
                    mappedLines.append(max(0, l + lineDelta))
                } else if newMidCount > 0 {
                    mappedLines.append(prefix + min(l - prefix, newMidCount - 1))
                }
            }
        }
        let sorted = Array(Set(mappedLines)).sorted()
        var rebuilt: [Range<Int>] = []
        for line in sorted {
            if let last = rebuilt.last, last.upperBound == line {
                rebuilt[rebuilt.count - 1] = last.lowerBound..<(line + 1)
            } else {
                rebuilt.append(line..<(line + 1))
            }
        }
        directHiddenLines = rebuilt
        motionCtx.hiddenLines = rebuilt
    }

    /// Remaps the fold snapshot through a whole-buffer replacement using
    /// the editor's hunk-level diff (core/crates/editor/src/edit.rs::
    /// remap_fold_text_change and kestrel_vim state.rs::remap_fold_change).
    func remapFoldTextChange(oldText: VChars, newText: VChars) {
        if directHiddenActive {
            remapDirectHiddenLines(oldText: oldText, newText: newText)
        }
        if foldState.ranges.isEmpty || oldText == newText { return }
        let oldStr = charsToString(oldText)
        let newStr = charsToString(newText)
        let hunks = diffHunks(oldStr, newStr)
        var workBytes = Array(oldStr.utf8)
        let oldBytes = Array(oldStr.utf8)
        let newBytes = Array(newStr.utf8)
        func countNewlines(_ bytes: ArraySlice<UInt8>) -> Int {
            bytes.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
        }
        for hunk in hunks.reversed() {
            let oldLo = min(max(hunk.old.lowerBound, 0), oldBytes.count)
            let oldHi = min(max(hunk.old.upperBound, oldLo), oldBytes.count)
            let newLo = min(max(hunk.new.lowerBound, 0), newBytes.count)
            let newHi = min(max(hunk.new.upperBound, newLo), newBytes.count)
            let oldNewlines = oldBytes[oldLo..<oldHi].filter { $0 == 10 }.count
            let replBytes = Array(newBytes[newLo..<newHi])
            let newNewlines = replBytes.filter { $0 == 10 }.count
            let lineDelta = newNewlines - oldNewlines
            workBytes.replaceSubrange(oldLo..<oldHi, with: replBytes)
            let snapshot = workBytes
            foldState.remapEdit(
                replacedBytes: oldLo..<oldHi,
                newByteLen: replBytes.count,
                lineDelta: lineDelta
            ) { byte in
                let end = min(max(0, byte), snapshot.count)
                return snapshot[0..<end].filter { $0 == 10 }.count
            }
        }
    }

    /// Remaps marks this edit changed in place (State.swift mapped_marks_for_edit
    /// / core/crates/vim/src/state.rs). Call before mutating `chars`, then
    /// `installMarksForEdit` after.
    func mappedMarksForEdit(start: Int, oldLen: Int, newLen: Int) -> [(Unicode.Scalar, Int)] {
        mapMarkOffsets(motionCtx.marks, chars, start, oldLen, newLen)
    }

    func installMarksForEdit(_ mapped: [(Unicode.Scalar, Int)]) {
        installMappedMarks(&motionCtx.marks, chars, mapped)
    }

    /// Applies an in-place text mutation while keeping marks and the fold
    /// snapshot coherent (Rust maps marks before mutating and installs them
    /// after, and remaps folds through the edit).
    func withTextEditEdit(start: Int, oldLen: Int, newLen: Int, _ body: () -> Void) {
        let mapped = mappedMarksForEdit(start: start, oldLen: oldLen, newLen: newLen)
        let oldText = chars
        body()
        installMarksForEdit(mapped)
        if !foldState.ranges.isEmpty || directHiddenActive {
            remapFoldTextChange(oldText: oldText, newText: chars)
        }
    }

    func indentContext(at offsetIn: Int, isEqualReindent: Bool) -> VimIndentContext {
        let p = min(max(0, offsetIn), chars.count)
        let ls = lineStart(chars, p)
        let le = lineEnd(chars, p)
        return VimIndentContext(
            text: charsToString(chars), offset: p, line: lineOf(chars, p),
            column: p - ls, linePrefix: sliceToString(chars, ls..<p),
            lineSuffix: sliceToString(chars, p..<le), filename: filename,
            shiftwidth: shiftwidth, isEqualReindent: isEqualReindent)
    }

    func suggestedNewlineIndent(at offset: Int) -> VChars? {
        if let provider = indentProvider {
            let ctx = indentContext(at: offset, isEqualReindent: false)
            if let supplied = provider(ctx) { return toChars(supplied) }
        }
        guard let name = filename, let lang = vimLanguageForPath(name) else { return nil }
        return vimSuggestIndent(text: chars, at: offset, language: lang, shiftwidth: shiftwidth)
    }

    func reindentRangeWithProvider(_ range: OpRange) -> Bool {
        guard let provider = indentProvider else { return false }
        let (first, last) = range.lines(chars)
        var working = chars
        var changed = false
        let lineCount = lineRanges(working).count
        let upper = max(first, last)
        if upper < first { return false }
        for li in stride(from: upper, through: first, by: -1) where li >= 0 && li < lineCount {
            let (ls, le) = lineRangeByIndex(working, li)
            let rawLine = Array(working[ls..<le])
            let isBlankLine = rawLine.allSatisfy { isBlankScalar($0) || $0 == "\r" }
            if isBlankLine { continue }
            let ctx = indentContext(at: ls, isEqualReindent: true)
            guard let desired = provider(ctx) else { continue }
            let existing = leadingWhitespace(rawLine)
            if charsToString(existing) == desired { continue }
            let rest = Array(rawLine.dropFirst(existing.count))
            let newLine = toChars(desired) + rest
            working.replaceSubrange(ls..<le, with: newLine)
            changed = true
        }
        if changed { assignText(working) }
        return changed
    }

    func copiedIndent(from ls: Int, to le: Int) -> VChars {
        var indent: VChars = []
        var i = ls
        while i < le && isBlank(chars[i]) {
            indent.append(chars[i])
            i += 1
        }
        return indent
    }

    func mapMarkOffsets(
        _ marks: [Unicode.Scalar: (Int, Int)], _ oldChars: VChars,
        _ start: Int, _ oldLen: Int, _ newLen: Int
    ) -> [(Unicode.Scalar, Int)] {
        marks.map { name, lineCol in
            let offset = offsetOfLineCol(oldChars, lineCol)
            let mapped: Int
            if offset < start {
                mapped = offset
            } else if offset >= start + oldLen {
                mapped = offset - oldLen + newLen
            } else {
                mapped = start
            }
            return (name, mapped)
        }
    }

    func installMappedMarks(
        _ marks: inout [Unicode.Scalar: (Int, Int)],
        _ newChars: VChars, _ mapped: [(Unicode.Scalar, Int)]
    ) {
        for (name, offset) in mapped {
            marks[name] = lineColOf(newChars, offset)
        }
    }

    func adjustMarksBetween(
        _ marks: inout [Unicode.Scalar: (Int, Int)],
        _ oldChars: VChars, _ newChars: VChars
    ) {
        if marks.isEmpty || oldChars == newChars { return }
        let oldStr = charsToString(oldChars)
        let newStr = charsToString(newChars)
        let oldLines = oldStr.split(separator: "\n", omittingEmptySubsequences: false).map(
            String.init)
        let newLines = newStr.split(separator: "\n", omittingEmptySubsequences: false).map(
            String.init)
        var prefix = 0
        while prefix < oldLines.count && prefix < newLines.count
            && oldLines[prefix] == newLines[prefix]
        {
            prefix += 1
        }
        var suffix = 0
        while suffix < oldLines.count - prefix && suffix < newLines.count - prefix
            && oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix]
        {
            suffix += 1
        }
        let oldMidEnd = oldLines.count - suffix
        let newMidCount = newLines.count - prefix - suffix
        let lineDelta = newMidCount - (oldMidEnd - prefix)
        let lastOldLine = oldLines.count - 1
        let newLineCounts = newLines.map { $0.unicodeScalars.count }
        for (name, mark) in marks {
            let (rawLine, col) = mark
            let line = min(rawLine, lastOldLine)
            let mapped: (Int, Int)
            if line < prefix {
                mapped = (line, col)
            } else if line >= oldMidEnd {
                mapped = (max(0, line + lineDelta), col)
            } else if newMidCount > 0 {
                let rel = min(line - prefix, newMidCount - 1)
                let newLine = prefix + rel
                mapped = (newLine, min(col, newLineCounts[newLine]))
            } else {
                let newLine = min(prefix, max(0, newLines.count - 1))
                mapped = (newLine, min(col, newLineCounts[newLine]))
            }
            marks[name] = mapped
        }
    }

    public func setCursor(_ pos: Int) {
        cursor = snapHiddenCursorPos(clampNormalCursor(chars, pos))
        motionCtx.goalColumn = .column(colOf(chars, cursor))
    }

    public func setCursorExact(_ pos: Int) {
        cursor = snapHiddenCursorPos(min(max(0, pos), chars.count))
        motionCtx.goalColumn = .column(colOf(chars, cursor))
    }

    public func replaceText(_ text: String, cursor: Int) {
        let newChars = toChars(text)
        if newChars != chars {
            modified = true
            bumpTextVersion()
        }
        assignText(newChars)
        self.cursor = min(max(0, cursor), chars.count)
        visual = nil
        lastVisual = nil
        pendingOperator = nil
        pendingFind = nil
        pendingTextobj = nil
        pendingSneak = nil
        pendingEasymotion = nil
        pendingSearch = nil
        pendingEx = nil
        pendingExFromVisual = false
        pendingExQuote = false
        pendingMark = nil
        pendingSetMark = false
        pendingMacro = nil
        pendingReplace = false
        pendingG = false
        pendingGS = false
        pendingGsSurround = false
        pendingGsVisual = false
        pendingVisualSurround = false
        pendingPluginOp = nil
        pendingSurround = nil
        pendingRegisterName = false
        pendingCtrlW = false
        pendingZ = false
        exHistPos = nil
        exHistSaved = ""
        pendingZZ = false
        insertSession = nil
        mappingBuffer = []
        count = nil
        opCount = nil
        registerPrefix = nil
        if mode != .normal && mode != .insert && mode != .replace { mode = .normal }
        syncGoal()
    }

    public func markSaved() { modified = false }
    public func markModified() { modified = true }
    public func lastUnconsumed() -> Key? { lastUnconsumedKey }

    public func setFilename(_ name: String) {
        registers.setFilename(name)
        if !shiftwidthExplicit, let w = vimIndentWidthForPath(name) {
            shiftwidth = w
            options.shiftwidth = w
        }
        filename = name
    }

    public func setIndentProvider(_ provider: VimIndentProvider?) {
        indentProvider = provider
    }

    public func shiftwidthValue() -> Int { shiftwidth }

    public func setWorkspaceRoot(_ root: String) {
        workspaceRoot = root.isEmpty ? nil : root
    }

    public func setShiftwidth(_ n: Int) {
        shiftwidth = min(max(1, n), 1024)
        shiftwidthExplicit = true
    }

    public func setCommentstring(_ v: String) {
        commentstring = v
        commentstringExplicit = true
    }

    public func setSneak(_ on: Bool) {
        sneakEnabled = on
        if !on {
            pendingSneak = nil
            lastSneak = nil
        }
    }

    public func sneakEnabledValue() -> Bool { sneakEnabled }

    public func setEasymotionOverlay(_ on: Bool) {
        easymotionOverlay = on
        if !on { pendingEasymotion = nil }
    }

    public func easymotionOverlayEnabled() -> Bool { easymotionOverlay }
    public func easymotionPending() -> Bool { pendingEasymotion != nil }
    public func easymotionLabels() -> [EasymotionCandidate] { pendingEasymotion?.candidates ?? [] }

    public func setPageLines(_ n: Int) {
        pageLines = max(2, n)
        motionCtx.pageLines = pageLines
    }
    public func pageLinesValue() -> Int { pageLines }
    public func setViewportTop(_ line: Int) {
        let last = max(0, lineRanges(chars).count - 1)
        let normalized = normalizeVisibleLine(effectiveHiddenLines(), line)
        viewportTop = min(max(0, normalized), last)
        motionCtx.viewportTop = viewportTop
    }
    public func viewportTopValue() -> Int { viewportTop }
    public func setWrapWidth(_ columns: Int) { wrapWidth = max(0, columns) }
    public func wrapWidthValue() -> Int { wrapWidth }

    public func setOptions(_ opts: VimOptions) {
        options = opts
        syncOptions()
        if appliedConfig != nil { appliedConfig?.options = options }
    }

    public func applyConfig(_ config: VimConfig) {
        appliedConfig = config
        options = config.options
        mappingTable = config.mappings
        whichKeyModel = config.whichKey
        insertTimeout = config.insertTimeout
        normalTimeout = config.normalTimeout
        mappingBuffer = []
        pendingPluginOp = nil
        pendingSurround = nil
        syncOptions()
    }

    @discardableResult
    public func loadIdeavimrc(_ text: String) -> [Diagnostic] {
        let config = VimConfig.load(text)
        let diag = config.diagnostics
        applyConfig(config)
        return diag
    }

    @discardableResult
    public func loadShippedIdeavimrc() -> [Diagnostic] {
        loadIdeavimrc(shippedIdeavimrc())
    }

    func syncOptions() {
        search.setOptions(options.searchOptions())
        if options.shiftwidthExplicit {
            shiftwidth = min(max(1, options.shiftwidth), 1024)
            shiftwidthExplicit = true
        }
        registers.setUnnamedplus(options.unnamedplus)
        setSneak(options.sneak)
    }

    public func effectiveTimeout() -> Bool {
        switch mode {
        case .insert, .replace: return insertTimeout ?? options.timeout
        default: return normalTimeout ?? options.timeout
        }
    }

    public func pendingMapping() -> [Key] { mappingBuffer }

    public func whichKeyHints() -> [WhichKeyEntry] {
        if !options.whichKey { return [] }
        if mappingBuffer.isEmpty {
            return whichKeyModel.pending(mappingTable.leader)
        }
        return whichKeyModel.pending(mappingBuffer)
    }

    public func whichKeyDelayMs() -> UInt64 { whichKeyModel.defaultDelayMs }

    public func showMode() -> Bool { options.showmode }
    public func showCmd() -> Bool { options.showcmd }
    public func pendingOperatorValue() -> Operator? { pendingOperator?.op }
    public func pendingMarkValue() -> Character? {
        pendingMark.map { $0.exact ? "`" : "'" }
    }
    public func typedCount() -> Int? {
        let value = count ?? opCount
        guard let value, value > 0 else { return nil }
        return value
    }
    public func searchInput() -> (SearchDirection, String)? {
        pendingSearch.map { ($0.dir, $0.buf) }
    }
    public func incsearchPreview() -> (Int, Int)? {
        guard let input = pendingSearch, !input.buf.isEmpty else { return nil }
        return search.incsearchMatch(chars, input.origin, input.buf, input.dir)
    }
    public func exInput() -> String? { pendingEx }
    public func queueSubstituteConfirmations(_ answers: [Bool]) {
        confirmations.append(contentsOf: answers)
    }
    public func markLines() -> [(Character, Int)] {
        motionCtx.marks.map { (Character(String($0.key)), $0.value.0) }
    }
    public func marks() -> [(Character, Int, Int)] {
        motionCtx.marks.map { (Character(String($0.key)), $0.value.0, $0.value.1) }
    }
    public func jumpPositions() -> [Int] { jumpList }
    public func jumpIndexValue() -> Int? { jumpIndex }
    public func changePositions() -> [Int] { changeList }

    public func visualSelections() -> [Range<Int>] {
        switch mode {
        case .visual, .visualLine, .visualBlock, .select, .selectLine, .selectBlock:
            guard let v = visual else { return [] }
            return v.selection(chars, cursor).ranges
        default:
            return []
        }
    }

    public func mapScope() -> Character {
        switch mode {
        case .normal: return pendingOperator != nil ? "o" : "n"
        case .insert, .replace: return "i"
        case .visual, .visualLine, .visualBlock: return "x"
        case .select, .selectLine, .selectBlock: return "s"
        }
    }

    public var statusText: String {
        switch mode {
        case .normal: return pendingOperator.map { "-- \($0.op.keys) --" } ?? ""
        case .insert: return "-- INSERT --"
        case .visual: return "-- VISUAL --"
        case .visualLine: return "-- VISUAL LINE --"
        case .visualBlock: return "-- VISUAL BLOCK --"
        case .select: return "-- SELECT --"
        case .selectLine: return "-- SELECT LINE --"
        case .selectBlock: return "-- SELECT BLOCK --"
        case .replace: return "-- REPLACE --"
        }
    }

    // MARK: - Feeding

    @discardableResult
    public func feed(_ notation: String) -> [VimEffect] {
        feedKeys(parseKeys(notation))
    }

    @discardableResult
    public func feedAt(_ notation: String, _ atMs: UInt64) -> [VimEffect] {
        nowMs = atMs
        return feedKeys(parseKeys(notation))
    }

    @discardableResult
    public func pollAt(_ atMs: UInt64) -> [VimEffect] {
        nowMs = atMs
        resetExpansions()
        if !mappingBuffer.isEmpty && mappingExpired() {
            flushMappingBuffer()
        }
        let out = effects
        effects = []
        return out
    }

    @discardableResult
    public func feedKeys(_ keys: [Key]) -> [VimEffect] {
        keyBudget = 100_000
        resetExpansions()
        for key in keys {
            feedKeyInner(key)
            if keyBudget == 0 { break }
        }
        let out = effects
        effects = []
        return out
    }

    @discardableResult
    public func feedKey(_ key: Key) -> [VimEffect] {
        keyBudget = 100_000
        resetExpansions()
        feedKeyInner(key)
        let out = effects
        effects = []
        return out
    }

    @discardableResult
    public func feedKeyAt(_ key: Key, _ atMs: UInt64) -> [VimEffect] {
        nowMs = atMs
        return feedKey(key)
    }

    func resetExpansions() {
        expansionBudget = MAX_EXPANSIONS_PER_FEED
        expansionCapped = false
    }

    func takeExpansion() -> Bool {
        if macroDepth == 0 && dotDepth == 0 && mappingDepth == 0 { return true }
        if expansionBudget == 0 { return false }
        expansionBudget -= 1
        return true
    }

    func expansionExhausted(_ message: String) {
        if !expansionCapped {
            expansionCapped = true
            effects.append(.message(message))
        }
    }

    func feedKeyInner(_ key: Key) {
        if keyBudget == 0 { return }
        keyBudget -= 1
        syncMotionFoldView()
        let watch =
            (mappingDepth == 0 && macroDepth == 0 && dotDepth == 0)
            ? (textVersion, cursor, mode) : nil
        lastUnconsumedKey = nil
        let recordingTerminates =
            recording != nil && macroDepth == 0 && mappingDepth == 0
            && mode == .normal && key == .char("q") && pendingSearch == nil && pendingEx == nil
            && insertSession == nil
        if let reg = recording, macroDepth == 0, mappingDepth == 0, !recordingTerminates {
            macros[reg, default: []].append(key)
        }
        feedMapped(key)
        maybeResumeInsertAfterCtrlO()
        if let (ver, cur, startMode) = watch,
            startMode != .insert && startMode != .replace && textVersion != ver
        {
            recordChange(cur)
        }
    }

    func maybeResumeInsertAfterCtrlO() {
        if !insertNormalOnce || mappingDepth > 0 || macroDepth > 0 || dotDepth > 0 { return }
        if ctrlOFresh {
            ctrlOFresh = false
            return
        }
        if mode != .normal {
            insertNormalOnce = false
            return
        }
        let busy =
            pendingOperator != nil || pendingPluginOp != nil || pendingSurround != nil
            || pendingSneak != nil || pendingReplace || pendingCtrlW || pendingZ || pendingGS
            || pendingG || pendingBracket != nil || pendingRegisterName || pendingMacro != nil
            || pendingFind != nil || pendingTextobj != nil || pendingSearch != nil
            || pendingEx != nil || count != nil || !mappingBuffer.isEmpty
        if !busy {
            insertNormalOnce = false
            mode = .insert
        }
    }

    // MARK: - Mapping layer

    func mappingBypass() -> Bool {
        if let surround = pendingOperator?.surround {
            switch surround {
            case .addAwaitTag, .changeAwaitNewTag: return true
            default: break
            }
        }
        return pendingSearch != nil || pendingEx != nil || pendingMacro != nil
            || pendingRegisterName
            || pendingEasymotion != nil || pendingFind != nil || pendingTextobj != nil
            || pendingReplace || pendingG || pendingPluginOp != nil || pendingSurround != nil
            || pendingCtrlW || pendingZ || pendingGS || pendingInsertRegister
            || pendingSneak != nil || pendingBracket != nil || pendingMark != nil
            || pendingSetMark || pendingZZ
    }

    func currentScope() -> UInt8 {
        switch mode {
        case .insert, .replace: return SCOPE_INSERT
        case .visual, .visualLine, .visualBlock: return SCOPE_VISUAL
        case .select, .selectLine, .selectBlock: return SCOPE_SELECT
        case .normal: return pendingOperator != nil ? SCOPE_OPERATOR : SCOPE_NORMAL
        }
    }

    func mappingExpired() -> Bool {
        effectiveTimeout() && nowMs >= mappingSinceMs &+ options.timeoutlen
    }

    func flushMappingBuffer() {
        let buffered = mappingBuffer
        mappingBuffer = []
        if buffered.isEmpty { return }
        let scope = currentScope()
        if let mapping = mappingTable.exact(scope, buffered) {
            executeMapping(mapping)
        } else {
            for k in buffered { dispatch(k) }
        }
    }

    func feedMapped(_ key: Key) {
        if mappingTable.isEmpty || mappingBypass() {
            dispatch(key)
            return
        }
        for _ in 0..<MAX_FEED_MAPPED_ROUNDS {
            if mappingBypass() {
                dispatch(key)
                return
            }
            if !mappingBuffer.isEmpty && mappingExpired() {
                flushMappingBuffer()
                if mappingBypass() {
                    dispatch(key)
                    return
                }
            }
            let scope = currentScope()
            var candidate = mappingBuffer
            candidate.append(key)
            if mappingTable.hasLonger(scope, candidate) {
                mappingBuffer = candidate
                mappingSinceMs = nowMs
                return
            }
            if let mapping = mappingTable.exact(scope, candidate) {
                mappingBuffer = []
                executeMapping(mapping)
                return
            }
            if mappingBuffer.isEmpty {
                dispatch(key)
                return
            }
            if let mapping = mappingTable.exact(scope, mappingBuffer) {
                mappingBuffer = []
                executeMapping(mapping)
                continue
            }
            let buffered = mappingBuffer
            mappingBuffer = []
            for k in buffered { dispatch(k) }
            continue
        }
        effects.append(.message("E223: recursive mapping"))
        dispatch(key)
    }

    func executeMapping(_ mapping: Mapping) {
        if mappingDepth > 50 {
            effects.append(.message("E223: recursive mapping"))
            return
        }
        if !takeExpansion() {
            expansionExhausted("E223: recursive mapping")
            return
        }
        mappingDepth += 1
        let tokens: [RhsToken]
        if let expr = mapping.expr {
            let countVal = count ?? opCount ?? 0
            tokens = expr.evaluate(countVal, search.direction == .forward)
        } else {
            tokens = mapping.rhs
        }
        for token in tokens {
            switch token {
            case .nop: break
            case .action(let id): emitAction(id)
            case .plug(let name): enterPlug(name)
            case .key(let k):
                if mapping.recursive {
                    feedKeyInner(k)
                } else {
                    dispatch(k)
                }
            }
        }
        mappingDepth -= 1
    }

    func emitAction(_ actionID: String) {
        if actionID == "MoveLineDown" {
            doMoveLineKey("j")
            return
        }
        if actionID == "MoveLineUp" {
            doMoveLineKey("k")
            return
        }
        if let info = actionToCommand(actionID) {
            if info.stub {
                effects.append(.message("Not available yet: \(info.title)"))
            } else {
                effects.append(.command(info.commandID))
            }
        } else {
            effects.append(.message("Unknown IntelliJ action: \(actionID)"))
        }
    }

    func enterPlug(_ name: String) {
        if !options.surround && ["YSurround", "VSurround", "DSurround", "CSurround"].contains(name)
        {
            return
        }
        switch name {
        case "YSurround":
            pendingSurround = .motion(count: count)
            count = nil
        case "VSurround":
            if mode == .visual || mode == .visualLine || mode == .visualBlock {
                pendingSurround = .visualChar
            } else {
                effects.append(.message("VSurround requires Visual mode"))
            }
        case "DSurround":
            pendingSurround = .deleteChar
        case "CSurround":
            pendingSurround = .changeOld
        case "(easymotion-s)":
            let op = pendingOperator
            pendingOperator = nil
            let motionCount = count
            count = nil
            pendingSneak = PendingSneak(
                backward: false, buf: "", op: op,
                motionCount: motionCount, easymotion: true)
        case "(easymotion-f)":
            let op = pendingOperator
            pendingOperator = nil
            let motionCount = count
            count = nil
            pendingFind = PendingFind(
                kind: .toNext, op: op, motionCount: motionCount, easymotion: true)
        default:
            if name.hasPrefix("(easymotion-") {
                effects.append(
                    .message(
                        "Unsupported <Plug> mapping: <Plug>\(name) (easymotion label jumps are not available yet; use <Plug>(easymotion-s) or f instead)"
                    ))
            } else {
                effects.append(.message("Unknown <Plug> mapping: <Plug>\(name)"))
            }
        }
    }

    func arrowMotionChar(_ key: Key) -> Key {
        switch key {
        case .left: return .char("h")
        case .right: return .char("l")
        case .up: return .char("k")
        case .down: return .char("j")
        case .home: return .char("0")
        case .end: return .char("$")
        default: return key
        }
    }

    // MARK: - Main dispatch

    func dispatch(_ keyIn: Key) {
        if pendingSearch != nil {
            dispatchSearchInput(keyIn)
            return
        }
        if pendingEx != nil {
            dispatchExInput(keyIn)
            return
        }
        if pendingCtrlW {
            pendingCtrlW = false
            handleCtrlW(keyIn)
            return
        }
        if pendingZ {
            pendingZ = false
            if case .char(let c) = keyIn {
                if c == "t" || c == "z" || c == "b" {
                    doZScroll(c)
                } else if let action = foldActionForChar(c) {
                    doZFold(action)
                }
            }
            return
        }
        if pendingZZ {
            pendingZZ = false
            count = nil
            if case .char(let c) = keyIn {
                if c == "Z" {
                    effects.append(
                        .writeQuit(
                            onlyIfModified: true, force: false,
                            path: filename, range: nil))
                } else if c == "Q" {
                    effects.append(.quit)
                }
            }
            return
        }
        if pendingGS {
            pendingGS = false
            handleGsAlias(keyIn)
            return
        }
        if let po = pendingPluginOp, mode == .normal, pendingOperator == nil,
            pendingFind == nil, pendingTextobj == nil, !pendingG,
            keyIn == .char("c"), case .comment(let opCount) = po
        {
            pendingPluginOp = nil
            let total = multiplyCounts(opCount, count) ?? 1
            count = nil
            let range = linewiseRange(chars, cursor, total)
            executeCommentary(range, dotBody: "gcc", dotCount: total)
            return
        }
        if pendingSurround != nil {
            var delegate = false
            if case .motion = pendingSurround! {
                delegate = pendingFind != nil || pendingTextobj != nil || pendingG
            }
            if !delegate {
                dispatchSurround(keyIn)
                return
            }
        }
        if pendingSneak != nil {
            dispatchSneakInput(keyIn)
            return
        }
        if pendingEasymotion != nil {
            dispatchEasymotionInput(keyIn)
            return
        }
        var key = keyIn
        if mode == .normal, [Key.left, .right, .up, .down, .home, .end].contains(key),
            pendingFind == nil, pendingTextobj == nil, !pendingReplace,
            pendingMacro == nil, !pendingRegisterName, !pendingG, !pendingGsSurround
        {
            key = arrowMotionChar(key)
        } else if mode == .visual || mode == .visualLine || mode == .visualBlock,
            [Key.left, .right, .up, .down, .home, .end].contains(key),
            pendingFind == nil, pendingTextobj == nil, !pendingRegisterName,
            !pendingG, !pendingVisualSurround, !pendingReplace, !pendingGsVisual
        {
            key = arrowMotionChar(key)
        }
        switch mode {
        case .insert, .replace: dispatchInsert(key)
        case .visual, .visualLine, .visualBlock: dispatchVisual(key)
        case .select, .selectLine, .selectBlock: dispatchSelect(key)
        case .normal: dispatchNormal(key)
        }
    }

    // MARK: - Normal mode

    func dispatchNormal(_ key: Key) {
        if let kind = pendingMacro {
            pendingMacro = nil
            if case .char(let reg) = key {
                switch kind {
                case .record:
                    recording = reg
                    macros[reg] = []
                case .play:
                    playMacro(reg)
                }
            }
            return
        }
        if pendingRegisterName {
            pendingRegisterName = false
            if case .char(let c) = key {
                if let name = RegisterName.fromChar(c) {
                    registerPrefix = (name, "\"\(Character(c))")
                } else {
                    effects.append(.message("E354: Invalid register name: '\(Character(c))'"))
                }
            }
            return
        }
        if pendingSetMark {
            pendingSetMark = false
            if case .char(let c) = key,
                c.properties.isASCIIHexDigit || (c.value >= 65 && c.value <= 90)
                    || (c.value >= 97 && c.value <= 122)
            {
                motionCtx.marks[c] = (lineOf(chars, cursor), colOf(chars, cursor))
            }
            count = nil
            return
        }
        if let pm = pendingMark {
            pendingMark = nil
            if case .char(let c) = key, isMarkName(c) {
                let motion: Motion = pm.exact ? .markToExact(c) : .markToLine(c)
                let spec = MotionSpec(motion: motion, count: pm.motionCount)
                pendingOperator = pm.op
                completeMotion(spec)
            } else {
                cancelPending()
            }
            return
        }
        if let openB = pendingBracket {
            pendingBracket = nil
            completeBracketMotion(openB, key)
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
                    let spec = MotionSpec(motion: motion, count: find.motionCount)
                    pendingOperator = find.op
                    completeMotion(spec)
                }
            } else {
                cancelPending()
            }
            return
        }
        if let (outer, op, motionCount) = pendingTextobj {
            pendingTextobj = nil
            if case .char(let c) = key {
                var buf = outer ? "a" : "i"
                buf.append(Character(c))
                if let (spec, _) = TextObjectSpec.parse(buf) {
                    pendingOperator = op
                    let saved = motionCount
                    completeTextObject(spec, motionCount: saved)
                } else {
                    cancelPending()
                }
            } else {
                cancelPending()
            }
            return
        }
        if pendingGsSurround {
            pendingGsSurround = false
            var gesture: (Operator, SurroundState)?
            if options.surround, case .char(let c) = key {
                switch c {
                case "a": gesture = (.yank, .add)
                case "d": gesture = (.delete, .deleteAwaitChar)
                case "r": gesture = (.change, .changeAwaitOld)
                default: gesture = nil
                }
            }
            if let (op, surround) = gesture {
                let (prefix, register) = takeRegister()
                let opCount = count
                count = nil
                pendingOperator = OpCtx(
                    op: op, opCount: opCount, register: register,
                    prefixKeys: prefix, surround: surround)
            } else {
                cancelPending()
            }
            return
        }
        if pendingG {
            dispatchGNormal(key)
            return
        }
        if pendingReplace {
            pendingReplace = false
            switch key {
            case .char(let c): doReplaceChar(c)
            case .enter: doReplaceEnter()
            default: break
            }
            return
        }
        switch key {
        case .ctrl("d"):
            doPage(true)
            return
        case .ctrl("u"):
            doPage(false)
            return
        case .ctrl("f"):
            doPageFull(true)
            return
        case .ctrl("b"):
            doPageFull(false)
            return
        case .ctrl("v"):
            enterVisual(.block)
            return
        case .ctrl("w"):
            pendingCtrlW = true
            return
        case .ctrl("^"):
            effects.append(.command("buffer.alternate"))
            return
        default: break
        }
        if pendingOperator != nil {
            dispatchOperatorPending(key)
            return
        }
        switch key {
        case .esc, .ctrl("c"): cancelPending()
        case .ctrl("r"):
            count = nil
            doRedo()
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
        case .char(let c): dispatchNormalChar(c)
        case .alt(let c): doMoveLineKey(c)
        default: break
        }
    }

    func dispatchNormalChar(_ c: Unicode.Scalar) {
        if c.value >= 48 && c.value <= 57 && (count != nil || c != "0") {
            pushCountDigit(c)
            return
        }
        if recording != nil && c == "q" {
            recording = nil
            cancelPendingCounts()
            return
        }
        if sneakEnabled && (c == "s" || c == "S") {
            pendingSneak = PendingSneak(
                backward: c == "S", buf: "", op: nil,
                motionCount: count, easymotion: false)
            count = nil
            return
        }
        if (c == ";" || c == ",") && lastSneak != nil {
            let motionCount = count
            count = nil
            doSneakRepeat(c == ",", op: nil, motionCount: motionCount)
            return
        }
        switch c {
        case "\"":
            pendingRegisterName = true
        case "m":
            pendingSetMark = true
        case "'", "`":
            pendingMark = PendingMark(exact: c == "`", op: nil, motionCount: count)
            count = nil
        case "q":
            if recording == nil { pendingMacro = .record }
        case "@":
            pendingMacro = .play
        case "g":
            pendingG = true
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
        case "d", "c", "y", ">", "<", "=":
            if let op = Operator.fromChar(c) { beginOperator(op) }
        case "~":
            doToggleChars()
        case "v": enterVisual(.char)
        case "V": enterVisual(.line)
        case "i" where pendingPluginOp != nil:
            pendingTextobj = (outer: false, op: nil, count: count)
            count = nil
        case "a" where pendingPluginOp != nil:
            pendingTextobj = (outer: true, op: nil, count: count)
            count = nil
        case "i": enterInsertSimple(.beforeCursor)
        case "a": enterInsertSimple(.afterCursor)
        case "I": enterInsertSimple(.firstNonBlank)
        case "A": enterInsertSimple(.endOfLine)
        case "o": enterInsertSimple(.newLineBelow)
        case "O": enterInsertSimple(.newLineAbove)
        case "R":
            let cnt = count
            count = nil
            let dot = DotChange(
                prefix: takeRegisterPrefix(), count: cnt, body: "R",
                insert: "", enterInsert: true)
            startInsertSession(
                dot: dot, insertStart: cursor, times: 1,
                snapshot: (chars, cursor, undoSeq))
            mode = .replace
        case "x": doX(false)
        case "X": doX(true)
        case "s": doSubstituteChar()
        case "S": doChangeLines()
        case "D": doDollarChange(false)
        case "C": doDollarChange(true)
        case "Y": doYankLines()
        case "p": doPut(true)
        case "P": doPut(false)
        case "u":
            count = nil
            doUndo()
        case "U":
            count = nil
            doUndoLine()
        case ".": doDot()
        case "r": pendingReplace = true
        case "J": doJoin(false)
        case ":":
            registerPrefix = nil
            let prefilled: String
            if let n = count, n > 1 { prefilled = ".,.+\(n - 1)" } else { prefilled = "" }
            count = nil
            pendingEx = prefilled
        case "/": beginSearch(.forward)
        case "?": beginSearch(.backward)
        case "n": doSearchRepeat(false)
        case "N": doSearchRepeat(true)
        case "*": doWordSearch(true, .forward)
        case "#": doWordSearch(true, .backward)
        case "z": pendingZ = true
        case "Z": pendingZZ = true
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

    func dispatchGNormal(_ key: Key) {
        pendingG = false
        guard case .char(let c) = key else {
            cancelPending()
            return
        }
        if pendingOperator == nil && (c == "~" || c == "u" || c == "U" || c == "q" || c == "w") {
            let op: Operator
            switch c {
            case "~": op = .toggleCase
            case "u": op = .lowercase
            case "U": op = .uppercase
            default: op = .format
            }
            beginOperator(op)
            return
        }
        if c == "n" || c == "N" {
            doGn(c == "N")
            return
        }
        switch c {
        case "t":
            pendingOperator = nil
            count = nil
            effects.append(.command("buffer.nextTab"))
            return
        case "T":
            pendingOperator = nil
            count = nil
            effects.append(.command("buffer.previousTab"))
            return
        case "f", "F":
            if pendingOperator == nil { doGf() } else { cancelPending() }
            return
        case "x":
            if pendingOperator == nil { doGx() } else { cancelPending() }
            return
        case "j":
            doDisplayMotion(true)
            return
        case "k":
            doDisplayMotion(false)
            return
        case "c" where options.commentary && pendingSurround == nil && pendingOperator == nil:
            pendingPluginOp = .comment(opCount: count)
            count = nil
            return
        case "s" where options.surround && pendingSurround == nil && pendingOperator == nil:
            pendingGS = true
            return
        default:
            break
        }
        switch c {
        case "g":
            let spec = MotionSpec(motion: .firstLine, count: count)
            count = nil
            completeMotion(spec)
        case "_":
            let spec = MotionSpec(motion: .lastNonBlank, count: count)
            count = nil
            completeMotion(spec)
        case ";": doChangeList(true)
        case ",": doChangeList(false)
        case "e", "E":
            let spec = MotionSpec(
                motion: c == "e" ? .wordEndBackward : .wordEndBackwardBig, count: count)
            count = nil
            completeMotion(spec)
        case "h":
            if pendingOperator == nil { enterSelect(.char) } else { cancelPending() }
        case "H":
            if pendingOperator == nil { enterSelect(.line) } else { cancelPending() }
        case "v":
            count = nil
            doGv()
        case "i": doGi()
        case "*": doWordSearch(false, .forward)
        case "#": doWordSearch(false, .backward)
        case "s":
            if pendingOperator == nil && options.surround {
                pendingGsSurround = true
            } else {
                cancelPending()
            }
        case "p", "P":
            if pendingOperator == nil {
                doPutInner(after: c == "p", cursorAfter: true, body: c == "p" ? "gp" : "gP")
            } else {
                cancelPending()
            }
        case "J": doJoin(true)
        case "U", "u", "~", "q": cancelPending()
        default: cancelPending()
        }
    }

    // MARK: - Operator pending

    func dispatchOperatorPending(_ key: Key) {
        if let s = pendingOperator?.surround {
            switch s {
            case .addAwaitTag, .changeAwaitNewTag:
                dispatchSurroundTagInput(key)
                return
            case .addAwaitChar, .deleteAwaitChar, .changeAwaitOld, .changeAwaitNew:
                if case .char(let c) = key {
                    completeSurroundChar(c)
                } else {
                    cancelPending()
                }
                return
            default:
                break
            }
        }
        if let openB = pendingBracket {
            pendingBracket = nil
            completeBracketMotion(openB, key)
            return
        }
        switch key {
        case .esc, .ctrl("c"):
            cancelPending()
        case .enter:
            let spec = MotionSpec(motion: .nextLineFirstNonBlank, count: count)
            count = nil
            completeMotion(spec)
        case .char(let c) where c.value >= 48 && c.value <= 57 && (count != nil || c != "0"):
            pushCountDigit(c)
        case .char("g"):
            pendingG = true
        case .char("["), .char("]"):
            if case .char(let c) = key { pendingBracket = c }
        case .char("f"), .char("F"), .char("t"), .char("T"):
            if case .char(let c) = key {
                let kind: FindOf
                switch c {
                case "f": kind = .toNext
                case "F": kind = .toPrev
                case "t": kind = .tillNext
                default: kind = .tillPrev
                }
                let op = pendingOperator
                pendingOperator = nil
                pendingFind = PendingFind(kind: kind, op: op, motionCount: count, easymotion: false)
                count = nil
            }
        case .char("i"), .char("a"):
            let op = pendingOperator
            pendingOperator = nil
            let outer: Bool
            if case .char(let c) = key, c == "a" { outer = true } else { outer = false }
            pendingTextobj = (outer: outer, op: op, count: count)
            count = nil
        case .char(let c) where c == "'" || c == "`":
            let op = pendingOperator
            pendingOperator = nil
            pendingMark = PendingMark(exact: c == "`", op: op, motionCount: count)
            count = nil
        case .char("s"):
            if let ctx = pendingOperator, case .add = ctx.surround {
                let motionCount = count
                count = nil
                let total = multiplyCounts(ctx.opCount, motionCount) ?? 1
                let range = linewiseRange(chars, cursor, total)
                let motionDigits = motionCount.map(String.init) ?? ""
                let bodyAfter = "ys\(motionDigits)s"
                pendingOperator = OpCtx(
                    op: ctx.op, opCount: ctx.opCount,
                    register: ctx.register, prefixKeys: ctx.prefixKeys,
                    surround: .addAwaitChar(range: range, bodyAfter: bodyAfter))
            } else if options.surround, let ctx = pendingOperator, ctx.surround == nil,
                ctx.op == .yank || !sneakEnabled
            {
                let s: SurroundState?
                switch ctx.op {
                case .yank: s = .add
                case .delete: s = .deleteAwaitChar
                case .change: s = .changeAwaitOld
                default: s = nil
                }
                if let s = s {
                    pendingOperator = OpCtx(
                        op: ctx.op, opCount: ctx.opCount,
                        register: ctx.register, prefixKeys: ctx.prefixKeys,
                        surround: s)
                } else {
                    cancelPending()
                }
            } else if sneakEnabled {
                let op = pendingOperator
                pendingOperator = nil
                pendingSneak = PendingSneak(
                    backward: false, buf: "", op: op,
                    motionCount: count, easymotion: false)
                count = nil
            } else {
                cancelPending()
            }
        case .char("S") where sneakEnabled:
            let op = pendingOperator
            pendingOperator = nil
            pendingSneak = PendingSneak(
                backward: true, buf: "", op: op,
                motionCount: count, easymotion: false)
            count = nil
        case .char(let c) where (c == "n" || c == "N") && !search.pattern.isEmpty:
            doOperatorSearch(c == "N")
        case .char(let c) where (c == ";" || c == ",") && lastSneak != nil:
            let op = pendingOperator
            pendingOperator = nil
            let motionCount = count
            count = nil
            doSneakRepeat(c == ",", op: op, motionCount: motionCount)
        case .char(let c):
            guard let opCtx = pendingOperator else { return }
            if case .add = opCtx.surround, c == "s" || c == "S" {
                let motionCount = count
                count = nil
                let total = multiplyCounts(opCtx.opCount, motionCount) ?? 1
                let range = linewiseRange(chars, cursor, total)
                let motionDigits = motionCount.map(String.init) ?? ""
                let bodyAfter = "ys\(motionDigits)\(Character(c))"
                pendingOperator = OpCtx(
                    op: opCtx.op, opCount: opCtx.opCount,
                    register: opCtx.register, prefixKeys: opCtx.prefixKeys,
                    surround: .addAwaitChar(range: range, bodyAfter: bodyAfter))
                return
            }
            if isDoubled(opCtx.op, c) {
                pendingOperator = nil
                let total = multiplyCounts(opCtx.opCount, count)
                count = nil
                let range = linewiseRange(chars, cursor, total ?? 1)
                let body = opCtx.op.keys + opCtx.op.charKey
                executeOperator(
                    opCtx.op, range, opCtx.register,
                    DotParts(
                        prefix: opCtx.prefixKeys, count: opCtx.opCount,
                        bodyAfter: body))
                return
            }
            if let parsed = parseMotion(String(Character(c))) {
                let spec = MotionSpec(motion: parsed.motion, count: count)
                count = nil
                completeMotion(spec)
            } else {
                cancelPending()
            }
        default:
            cancelPending()
        }
    }

    // MARK: - Completing motions / text objects

    func completeBracketMotion(_ open: Unicode.Scalar, _ key: Key) {
        guard case .char(let c2) = key else {
            cancelPending()
            return
        }
        if let spec = parseMotion("\(countPrefix())\(Character(open))\(Character(c2))") {
            completeMotion(spec)
        } else {
            cancelPending()
        }
    }

    func completeMotion(_ rawSpecIn: MotionSpec) {
        syncMotionFoldView()
        let rawSpec = rawSpecIn
        if let plugin = pendingPluginOp {
            pendingPluginOp = nil
            if case .comment(let opCount) = plugin {
                let motionDigits = rawSpec.count.map(String.init) ?? ""
                let body = "gc\(motionDigits)\(rawSpec.motion.bodyKeys)"
                let spec = effectiveSpec(rawSpec, opCount)
                var ctx = motionCtx
                if let range = rangeForMotion(chars, cursor, spec, &ctx) {
                    motionCtx = ctx
                    executeCommentary(range, dotBody: body, dotCount: opCount)
                } else {
                    cancelPendingCounts()
                }
                return
            }
        }
        if let ps = pendingSurround, case .motion(let preCount) = ps {
            pendingSurround = nil
            let spec = effectiveSpec(rawSpec, preCount)
            var ctx = motionCtx
            if var range = rangeForMotion(chars, cursor, spec, &ctx) {
                motionCtx = ctx
                if range.kind == .charwise {
                    while range.end > range.start
                        && (chars[range.end - 1] == " " || chars[range.end - 1] == "\t")
                    {
                        range.end -= 1
                    }
                }
                let total = multiplyCounts(preCount, rawSpec.count) ?? 1
                let digits = total > 1 ? String(total) : ""
                let dot = "gsa\(digits)\(rawSpec.motion.bodyKeys)"
                pendingSurround = .char(.wrapRange(start: range.start, end: range.end, dot: dot))
            } else {
                cancelPendingCounts()
            }
            return
        }
        switch rawSpec.motion {
        case .findChar, .findCharBackward, .tillChar, .tillCharBackward,
            .repeatFind, .repeatFindReverse:
            lastSneak = nil
        default: break
        }
        if let opCtx = pendingOperator {
            pendingOperator = nil
            if case .add = opCtx.surround {
                let motion = rawSpec.motion
                let motionDigits = rawSpec.count.map(String.init) ?? ""
                let spec = effectiveSpec(rawSpec, opCtx.opCount)
                var ctx = motionCtx
                guard var range = rangeForMotion(chars, cursor, spec, &ctx) else {
                    cancelPendingCounts()
                    return
                }
                motionCtx = ctx
                if range.kind == .charwise {
                    while range.end > range.start
                        && (chars[range.end - 1] == " " || chars[range.end - 1] == "\t")
                    {
                        range.end -= 1
                    }
                }
                let bodyAfter = "ys\(motionDigits)\(motion.bodyKeys)"
                pendingOperator = OpCtx(
                    op: opCtx.op, opCount: opCtx.opCount,
                    register: opCtx.register, prefixKeys: opCtx.prefixKeys,
                    surround: .addAwaitChar(range: range, bodyAfter: bodyAfter))
                return
            }
            var specMotion = rawSpec.motion
            if opCtx.op == .change {
                if specMotion == .wordForward {
                    specMotion = .wordEndForward
                } else if specMotion == .wordForwardBig {
                    specMotion = .wordEndForwardBig
                }
            }
            let adjustedRaw = MotionSpec(motion: specMotion, count: rawSpec.count)
            let spec = effectiveSpec(adjustedRaw, opCtx.opCount)
            var ctx = motionCtx
            guard let range = rangeForMotion(chars, cursor, spec, &ctx) else {
                cancelPendingCounts()
                return
            }
            motionCtx = ctx
            let motionDigits = rawSpec.count.map(String.init) ?? ""
            let bodyAfter = "\(opCtx.op.keys)\(motionDigits)\(specMotion.bodyKeys)"
            executeOperator(
                opCtx.op, range, opCtx.register,
                DotParts(
                    prefix: opCtx.prefixKeys, count: opCtx.opCount,
                    bodyAfter: bodyAfter))
            return
        }
        let goalBefore = motionCtx.goalColumn
        let target = applyMotion(chars, cursor, rawSpec, &motionCtx)
        let moved = target != nil
        if var finalTarget = target {
            if visual?.kind == .block {
                switch rawSpec.motion {
                case .firstLine, .lastLine, .screenTop, .screenMiddle, .screenBottom:
                    let ls = lineStart(chars, finalTarget)
                    let ce = lineEndContent(chars, finalTarget)
                    switch goalBefore {
                    case .endOfLine:
                        finalTarget = ce > ls ? ce - 1 : ls
                    case .column(let c):
                        finalTarget = ce > ls ? min(ls + c, ce - 1) : ls
                    }
                    motionCtx.goalColumn = goalBefore
                default: break
                }
            }
            switch rawSpec.motion {
            case .firstLine, .lastLine, .screenTop, .screenMiddle, .screenBottom,
                .percent, .sentenceForward, .sentenceBackward, .sectionOpenBackward,
                .sectionOpenForward, .sectionCloseForward, .sectionCloseBackward,
                .unmatchedBraceBackward, .unmatchedBraceForward, .markToLine, .markToExact:
                recordJump(cursor)
                setContextMark()
            default: break
            }
            cursor = finalTarget
            if opensFoldsOnLand(rawSpec.motion) {
                revealCursorIfHidden()
            }
            if let v = visual, v.kind == .block {
                switch rawSpec.motion {
                case .lineEnd: visual?.toEol = true
                case .left, .right, .wordForward, .wordForwardBig, .wordBackward,
                    .wordBackwardBig, .wordEndForward, .wordEndForwardBig,
                    .wordEndBackward, .wordEndBackwardBig, .lineStart,
                    .lastNonBlank, .firstNonBlank:
                    visual?.toEol = false
                default: break
                }
            }
        }
        if visual?.kind == .block {
            openBlockVisualFolds()
        }
        clampCursor()
        if moved { adjustViewportForCursor() }
    }

    func text_objectRange(_ spec: TextObjectSpec, _ count: Int) -> OpRange? {
        var s = spec
        switch spec.kind {
        case .anyQuote where !options.miniAI: return nil
        case .argument where !options.argtextobj: return nil
        case .anyBracket where !options.miniAI:
            s = TextObjectSpec(kind: .bracket("("), outer: spec.outer)
        default: break
        }
        return rangeForTextObject(chars, cursor, s, count)
    }

    func completeTextObject(_ spec: TextObjectSpec, motionCount: Int?) {
        if let plugin = pendingPluginOp {
            pendingPluginOp = nil
            if case .comment(let opCount) = plugin {
                let count = multiplyCounts(opCount, motionCount) ?? 1
                let body = "gc\(spec.keys)"
                if let range = text_objectRange(spec, count) {
                    executeCommentary(range, dotBody: body, dotCount: opCount)
                } else {
                    cancelPendingCounts()
                }
                return
            }
        }
        if let ps = pendingSurround, case .motion(let preCount) = ps {
            pendingSurround = nil
            let total = multiplyCounts(preCount, motionCount) ?? 1
            guard let range = text_objectRange(spec, total) else {
                cancelPendingCounts()
                return
            }
            let digits = total > 1 ? String(total) : ""
            let dot = "gsa\(digits)\(spec.keys)"
            pendingSurround = .char(.wrapRange(start: range.start, end: range.end, dot: dot))
            return
        }
        if let opCtx = pendingOperator {
            pendingOperator = nil
            if case .add = opCtx.surround {
                let count = multiplyCounts(opCtx.opCount, motionCount) ?? 1
                guard let range = text_objectRange(spec, count) else {
                    cancelPendingCounts()
                    return
                }
                let digits = motionCount.map(String.init) ?? ""
                let bodyAfter = "ys\(digits)\(spec.keys)"
                pendingOperator = OpCtx(
                    op: opCtx.op, opCount: opCtx.opCount,
                    register: opCtx.register, prefixKeys: opCtx.prefixKeys,
                    surround: .addAwaitChar(range: range, bodyAfter: bodyAfter))
                return
            }
            let count = multiplyCounts(opCtx.opCount, motionCount) ?? 1
            guard let range = text_objectRange(spec, count) else {
                cancelPendingCounts()
                return
            }
            var bodyAfter = opCtx.op.keys
            if let mc = motionCount { bodyAfter += String(mc) }
            bodyAfter += spec.keys
            executeOperator(
                opCtx.op, range, opCtx.register,
                DotParts(
                    prefix: opCtx.prefixKeys, count: opCtx.opCount,
                    bodyAfter: bodyAfter))
            if opCtx.op == .yank && range.kind == .linewise {
                cursor = clampNormalCursor(chars, range.start)
            }
        }
    }

    // MARK: - Operators and small commands

    func executeOperator(
        _ op: Operator, _ rangeIn: OpRange, _ register: RegisterName, _ dot: DotParts
    ) {
        syncMotionFoldView()
        let range = expandRangeOverFolds(chars, rangeIn, effectiveHiddenLines())
        let large = range.isLarge(chars)
        let pre: (VChars, Int, Int)? = op.modifiesText ? (chars, cursor, undoSeq) : nil
        var working = chars
        var out: OpApply
        if op == .equal, indentProvider != nil {
            let preText = working
            if reindentRangeWithProvider(range) {
                working = chars
                chars = preText
                let (first, _) = range.lines(chars)
                let cur = firstNonblank(chars, lineRangeByIndex(chars, first))
                out = OpApply(cursor: cur, content: nil, enterInsert: false, changed: true)
            } else {
                out = applyOperatorInPlace(&working, cursor, op, range, shiftwidth)
            }
        } else {
            out = applyOperatorInPlace(&working, cursor, op, range, shiftwidth)
        }
        let changed = out.changed
        if changed {
            bumpTextVersion()
            assignText(working)
        }
        cursor = out.cursor
        if op == .format || op == .equal {
            effects.append(.command("lsp.format"))
        }
        if op.modifiesText && changed { modified = true }
        if op == .delete || op == .change || op == .yank, let content = out.content {
            let action: RegisterAction = op == .yank ? .yank : (op == .delete ? .delete : .change)
            registers.store(register, content, action, large)
        }
        if op == .yank && options.highlightedyank && range.end > range.start {
            effects.append(.yankHighlight(ranges: [range.start..<range.end]))
        }
        if op.modifiesText && changed, let snap = pre {
            if op.entersInsert {
                let dotChange = DotChange(
                    prefix: dot.prefix, count: dot.count,
                    body: dot.bodyAfter, insert: "", enterInsert: true)
                startInsertSession(dot: dotChange, insertStart: cursor, times: 1, snapshot: snap)
            } else {
                pushUndoSnapshotTaken(snap)
                lastChange = DotChange(
                    prefix: dot.prefix, count: dot.count,
                    body: dot.bodyAfter, insert: "", enterInsert: false)
            }
        }
        syncGoal()
        clampCursor()
    }

    func doX(_ backward: Bool) {
        let cnt = count ?? 1
        count = nil
        let (prefix, register) = takeRegister()
        let range: OpRange
        if backward {
            let ls = lineStart(chars, cursor)
            let start = max(satSub(cursor, cnt), ls)
            if start == cursor { return }
            range = OpRange(start: start, end: cursor, kind: .charwise)
        } else {
            let le = lineEndContent(chars, cursor)
            let end = min(satAdd(cursor, cnt), le)
            if end == cursor { return }
            range = OpRange(start: cursor, end: end, kind: .charwise)
        }
        executeOperator(
            .delete, range, register,
            DotParts(prefix: prefix, count: cnt, bodyAfter: backward ? "X" : "x"))
    }

    func doSubstituteChar() {
        let cnt = count ?? 1
        count = nil
        let le = lineEndContent(chars, cursor)
        if cursor >= le && !chars.isEmpty { return }
        let end = min(satAdd(cursor, cnt), le)
        let (prefix, register) = takeRegister()
        let range = OpRange(
            start: cursor, end: min(max(satAdd(cursor, 1), end), chars.count), kind: .charwise)
        executeOperator(
            .change, range, register,
            DotParts(prefix: prefix, count: cnt, bodyAfter: "s"))
    }

    func doChangeLines() {
        let cnt = count ?? 1
        count = nil
        let (prefix, register) = takeRegister()
        let range = linewiseRange(chars, cursor, cnt)
        executeOperator(
            .change, range, register,
            DotParts(prefix: prefix, count: cnt, bodyAfter: "S"))
    }

    func doDollarChange(_ change: Bool) {
        syncMotionFoldView()
        let (prefix, register) = takeRegister()
        let op: Operator = change ? .change : .delete
        var ctx = motionCtx
        guard let range = rangeForMotion(chars, cursor, MotionSpec(motion: .lineEnd), &ctx) else {
            return
        }
        motionCtx = ctx
        executeOperator(
            op, range, register,
            DotParts(prefix: prefix, count: nil, bodyAfter: change ? "C" : "D"))
    }

    func doYankLines() {
        let cnt = count ?? 1
        count = nil
        let (_, register) = takeRegister()
        let range = linewiseRange(chars, cursor, cnt)
        executeOperator(.yank, range, register, DotParts(prefix: "", count: nil, bodyAfter: ""))
    }

    func doToggleChars() {
        let cnt = count ?? 1
        count = nil
        let le = lineEndContent(chars, cursor)
        let end = min(
            min(satAdd(cursor, cnt), le), max(satAdd(cursor, 1), min(satAdd(cursor, cnt), le)))
        let finalEnd = max(
            satAdd(cursor, 1), min(max(satAdd(cursor, cnt), satAdd(cursor, 1)), chars.count))
        _ = end
        let e = min(finalEnd, chars.count)
        var working = chars
        var changed = false
        if cursor < e {
            for i in cursor..<e {
                let m = mapCase(working[i], .toggleCase)
                if m != working[i] { changed = true }
                working[i] = m
            }
        }
        if changed {
            pushUndo()
            assignText(working)
            bumpTextVersion()
            modified = true
            cursor = min(satAdd(cursor, cnt), max(cursor, le - 1))
            clampCursor()
            lastChange = DotChange(
                prefix: "", count: cnt, body: "~", insert: "", enterInsert: false)
        }
        syncGoal()
    }

    func doReplaceChar(_ c: Unicode.Scalar) {
        let cnt = count ?? 1
        count = nil
        let le = lineEndContent(chars, cursor)
        if cursor >= le || satAdd(cursor, cnt) > le { return }
        pushUndo()
        let end = min(satAdd(cursor, cnt), chars.count)
        withTextEditEdit(start: cursor, oldLen: end - cursor, newLen: end - cursor) {
            for i in cursor..<end { chars[i] = c }
        }
        bumpTextVersion()
        modified = true
        cursor = end - 1
        lastChange = DotChange(
            prefix: "", count: cnt, body: "r\(Character(c))",
            insert: "", enterInsert: false)
        syncGoal()
        clampCursor()
    }

    func doReplaceEnter() {
        let cnt = count ?? 1
        count = nil
        let le = lineEndContent(chars, cursor)
        if cursor >= le || satAdd(cursor, cnt) > le { return }
        let rawLe = lineEnd(chars, cursor)
        let term: VChars = le < rawLe ? ["\r", "\n"] : ["\n"]
        pushUndo()
        let end = min(satAdd(cursor, cnt), chars.count)
        withTextEditEdit(start: cursor, oldLen: end - cursor, newLen: term.count) {
            chars.replaceSubrange(cursor..<end, with: term)
        }
        bumpTextVersion()
        modified = true
        cursor += term.count
        lastChange = DotChange(
            prefix: "", count: cnt, body: "r<CR>", insert: "", enterInsert: false)
        syncGoal()
        clampCursor()
    }

    func doJoin(_ noSpace: Bool) {
        let cnt = count ?? 2
        count = nil
        let ranges = lineRanges(chars)
        let first = min(lineOf(chars, cursor), ranges.count - 1)
        let last = min(satAdd(first, max(1, cnt) - 1), ranges.count - 1)
        if last == first { return }
        joinLines(first, last, noSpace: noSpace, count: cnt)
    }

    func joinLines(_ first: Int, _ last: Int, noSpace: Bool, count cnt: Int) {
        let ranges = lineRanges(chars)
        pushUndo()
        var joined: VChars = []
        var joinedCursor = 0
        for (i, li) in (first...last).enumerated() {
            let (ls, le) = ranges[li]
            let seg = Array(chars[ls..<contentEnd(chars, le)])
            if i == 0 {
                joined.append(contentsOf: seg)
            } else {
                var trimIdx = 0
                while trimIdx < seg.count && isBlank(seg[trimIdx]) { trimIdx += 1 }
                let trimmed = Array(seg[trimIdx...])
                if options.ideajoin {
                    while let lastC = joined.last, isBlank(lastC) { joined.removeLast() }
                }
                let joinPos = joined.count
                if !noSpace && !joined.isEmpty && !isBlank(joined.last!) && !trimmed.isEmpty {
                    joined.append(" ")
                }
                joined.append(contentsOf: trimmed)
                joinedCursor = trimmed.isEmpty ? max(0, joinPos - 1) : joinPos
            }
        }
        let start = ranges[first].0
        let deleteEnd = contentEnd(chars, ranges[last].1)
        var out = Array(chars[..<start])
        out.append(contentsOf: joined)
        out.append(contentsOf: chars[deleteEnd...])
        assignText(out)
        bumpTextVersion()
        modified = true
        cursor = start + joinedCursor
        clampCursor()
        lastChange = DotChange(
            prefix: "", count: cnt, body: noSpace ? "gJ" : "J",
            insert: "", enterInsert: false)
        syncGoal()
    }

    func doMoveLineKey(_ c: Unicode.Scalar) {
        let down: Bool
        if c == "j" { down = true } else if c == "k" { down = false } else { return }
        let cnt = count ?? 1
        count = nil
        let plainNormal = mode == .normal && visual == nil
        let prefix = takeRegisterPrefix()
        if moveLines(down: down, count: cnt) && plainNormal {
            lastChange = DotChange(
                prefix: prefix, count: cnt, body: down ? "<A-j>" : "<A-k>",
                insert: "", enterInsert: false)
        }
    }

    func moveLines(down: Bool, count cnt: Int) -> Bool {
        let ranges = lineRanges(chars)
        if ranges.count <= 1 { return false }
        let first: Int
        var last: Int
        if let v = visual,
            [.visual, .visualLine, .visualBlock, .select, .selectLine, .selectBlock].contains(mode)
        {
            let sel = v.selection(chars, cursor)
            first = sel.ranges.map { lineOf(chars, $0.lowerBound) }.min() ?? 0
            if v.kind == .line && !sel.ranges.isEmpty {
                last = lineOf(chars, max(0, sel.ranges[0].upperBound - 1))
            } else {
                last = sel.ranges.map { lineOf(chars, $0.lowerBound) }.max() ?? first
            }
            last = max(first, last)
        } else {
            let li = min(lineOf(chars, cursor), ranges.count - 1)
            first = li
            last = li
        }
        let shift = down ? min(cnt, ranges.count - 1 - last) : min(cnt, first)
        if shift == 0 { return false }
        let anchorLC = visual.map { lineColOf(chars, $0.anchor) }
        let cursorLC: (Int, Int)
        if mode == .insert || mode == .replace {
            cursorLC = (lineOf(chars, cursor), cursor - lineStart(chars, cursor))
        } else {
            cursorLC = lineColOf(chars, cursor)
        }
        func mapLine(_ li: Int) -> Int {
            if li < first || li > last { return li }
            return down ? li + shift : li - shift
        }
        var lines = ranges.map { sliceToString(chars, $0.0..<$0.1) }
        let block = Array(lines[first...last])
        lines.removeSubrange(first...last)
        let insertAt = down ? first + shift : first - shift
        lines.insert(contentsOf: block, at: insertAt)
        pushUndo()
        let newChars = toChars(lines.joined(separator: "\n"))
        assignText(newChars)
        bumpTextVersion()
        let newLine = mapLine(cursorLC.0)
        if mode == .insert || mode == .replace {
            let nr = lineRanges(chars)
            if newLine < nr.count {
                let (ls, le) = nr[newLine]
                cursor = min(ls + cursorLC.1, le)
            }
        } else {
            cursor = offsetOfLineCol(chars, (newLine, cursorLC.1))
        }
        if visual != nil, let (al, ac) = anchorLC {
            visual?.anchor = offsetOfLineCol(chars, (mapLine(al), ac))
        }
        modified = true
        syncGoal()
        clampCursor()
        return true
    }

    // MARK: - Surround dispatch

    func dispatchSurround(_ key: Key) {
        guard let pending = pendingSurround else { return }
        switch pending {
        case .motion(let preCount):
            switch key {
            case .esc, .ctrl("c"):
                pendingSurround = nil
                cancelPendingCounts()
            case .char("s") where pendingFind == nil && pendingTextobj == nil && !pendingG:
                let total = multiplyCounts(preCount, count) ?? 1
                count = nil
                let range = linewiseRange(chars, cursor, total)
                pendingSurround = .char(
                    .wrapRange(
                        start: range.start, end: range.end,
                        dot: "yss"))
            case .char("i"), .char("a"):
                if case .char(let c) = key {
                    pendingTextobj = (outer: c == "a", op: nil, count: count)
                    count = nil
                }
            case .char("g") where !pendingG:
                pendingG = true
            case .char("f"), .char("F"), .char("t"), .char("T"):
                if case .char(let c) = key {
                    let kind: FindOf
                    switch c {
                    case "f": kind = .toNext
                    case "F": kind = .toPrev
                    case "t": kind = .tillNext
                    default: kind = .tillPrev
                    }
                    pendingFind = PendingFind(
                        kind: kind, op: nil, motionCount: count, easymotion: false)
                    count = nil
                }
            case .char(let c) where c.value >= 48 && c.value <= 57 && (count != nil || c != "0"):
                pushCountDigit(c)
            case .char(let c):
                let spec = MotionSpec(
                    motion: parseMotion(String(Character(c)))?.motion ?? .left,
                    count: count)
                count = nil
                let totalSpec = effectiveSpec(spec, preCount)
                var ctx = motionCtx
                if var range = rangeForMotion(chars, cursor, totalSpec, &ctx) {
                    motionCtx = ctx
                    if range.kind == .charwise {
                        while range.end > range.start && isBlank(chars[range.end - 1]) {
                            range.end -= 1
                        }
                    }
                    let total = multiplyCounts(preCount, spec.count) ?? 1
                    let digits = total > 1 ? String(total) : ""
                    let dot = "gsa\(digits)\(spec.motion.bodyKeys)"
                    pendingSurround = .char(
                        .wrapRange(start: range.start, end: range.end, dot: dot))
                } else {
                    cancelPendingCounts()
                }
            default:
                cancelPendingCounts()
            }
        case .char(let job):
            if key == .esc || key == .ctrl("c") {
                pendingSurround = nil
                cancelPendingCounts()
            } else if key == .char("t") {
                pendingSurround = .tag(job: job, buf: "")
            } else if case .char(let c) = key {
                finishSurroundChar(job, c)
            } else {
                pendingSurround = nil
                cancelPendingCounts()
            }
        case .tag(let job, var buf):
            switch key {
            case .esc, .ctrl("c"):
                pendingSurround = nil
                cancelPendingCounts()
            case .char(">"), .enter:
                pendingSurround = nil
                finishSurroundTag(job, buf)
            case .backspace:
                if !buf.isEmpty { buf.removeLast() }
                pendingSurround = .tag(job: job, buf: buf)
            case .char(let c):
                buf.append(Character(c))
                pendingSurround = .tag(job: job, buf: buf)
            default:
                break
            }
        case .visualChar:
            switch key {
            case .esc, .ctrl("c"):
                pendingSurround = nil
                cancelPendingCounts()
            case .char("t"):
                pendingSurround = .visualTag(buf: "")
            case .char(let c):
                pendingSurround = nil
                doVisualSurround(c)
            default:
                pendingSurround = nil
                cancelPendingCounts()
            }
        case .visualTag(var buf):
            switch key {
            case .esc, .ctrl("c"):
                pendingSurround = nil
                cancelPendingCounts()
            case .char(">"), .enter:
                pendingSurround = nil
                if validTagInput(buf) {
                    wrapVisualSelectionTag(buf)
                } else {
                    effects.append(.message("Invalid tag name: \(buf)"))
                }
            case .backspace:
                if !buf.isEmpty { buf.removeLast() }
                pendingSurround = .visualTag(buf: buf)
            case .char(let c):
                buf.append(Character(c))
                pendingSurround = .visualTag(buf: buf)
            default:
                break
            }
        case .deleteChar:
            if key == .esc || key == .ctrl("c") {
                pendingSurround = nil
                cancelPendingCounts()
            } else if case .char(let c) = key {
                pendingSurround = nil
                executeSurroundDelete(c)
            } else {
                pendingSurround = nil
                cancelPendingCounts()
            }
        case .changeOld:
            if key == .esc || key == .ctrl("c") {
                pendingSurround = nil
                cancelPendingCounts()
            } else if key == .char("t") {
                pendingSurround = .tag(job: .changeNew(old: "t"), buf: "")
            } else if case .char(let c) = key {
                pendingSurround = .char(.changeNew(old: c))
            } else {
                pendingSurround = nil
                cancelPendingCounts()
            }
        }
    }

    func finishSurroundChar(_ job: SurroundJob, _ c: Unicode.Scalar) {
        pendingSurround = nil
        switch job {
        case .wrapRange(let start, let end, let dot):
            guard let newText = wrapRange(charsToString(chars), start, end, .single(c)) else {
                effects.append(.message("Invalid surround target: \(Character(c))"))
                return
            }
            let dotBody = dot.map { $0 + String(Character(c)) }
            let delims = surroundTargetDelimiters(.single(c))
            let openLen =
                (delims?.0.unicodeScalars.count ?? 0)
                + ((delims?.2 ?? false) && end > start ? 1 : 0)
            finishSurround(newText, start + openLen, "", nil, dotBody: dotBody)
        case .changeNew(let old):
            executeSurroundChange(old, .single(c), dotBody: "cs\(Character(old))\(Character(c))")
        }
    }

    func finishSurroundTag(_ job: SurroundJob, _ name: String) {
        guard let (_, full) = tagInputParts(name) else {
            effects.append(.message("Invalid tag name: \(name)"))
            return
        }
        let target = SurroundTarget.tag(full)
        switch job {
        case .wrapRange(let start, let end, let dot):
            let dotBody = dot.map { $0 + "t\(full)>" }
            guard let newText = wrapRange(charsToString(chars), start, end, target) else {
                effects.append(.message("Invalid tag"))
                return
            }
            finishSurround(newText, start, "", nil, dotBody: dotBody)
        case .changeNew(let old):
            executeSurroundChange(old, target, dotBody: "cs\(Character(old))t\(full)>")
        }
    }

    func surroundTargetForChar(_ c: Unicode.Scalar) -> SurroundTarget {
        c == "t" ? .tag("") : .single(c)
    }

    func plugSurroundCursor(
        _ pair: Surrounding, _ newOpenLen: Int,
        _ newCloseLen: Int, _ newPad: Bool
    ) -> Int {
        if cursor <= pair.openStart { return cursor }
        let inner = Array(chars[pair.innerStart..<pair.innerEnd])
        let lead = (pair.pad && inner.first == " ") ? 1 : 0
        let trail = (pair.pad && inner.count > lead && inner.last == " ") ? 1 : 0
        let strippedLen = inner.count - lead - trail
        let padSpace = (newPad && strippedLen > 0) ? 1 : 0
        let newInnerStart = pair.openStart + newOpenLen + padSpace
        let newInnerEnd = newInnerStart + strippedLen
        let newCloseEnd = newInnerEnd + newCloseLen + padSpace
        if cursor < pair.innerStart {
            return newInnerStart
        } else if cursor < pair.innerEnd {
            return newInnerStart + max(0, cursor - pair.innerStart - lead)
        } else if cursor < pair.closeEnd {
            return newInnerEnd
        } else {
            return newCloseEnd + (cursor - pair.closeEnd)
        }
    }

    func executeSurroundDelete(_ c: Unicode.Scalar) {
        let target = surroundTargetForChar(c)
        guard let pair = findSurrounding(charsToString(chars), cursor, target) else {
            effects.append(.message("No surrounding \(Character(c))"))
            return
        }
        guard let newText = deleteSurrounding(charsToString(chars), cursor, target) else {
            effects.append(.message("No surrounding \(Character(c))"))
            return
        }
        let newCursor = plugSurroundCursor(pair, 0, 0, false)
        finishSurround(newText, newCursor, "", nil, dotBody: "ds\(Character(c))")
    }

    func executeSurroundChange(
        _ old: Unicode.Scalar, _ newTarget: SurroundTarget,
        dotBody: String
    ) {
        let oldTarget = surroundTargetForChar(old)
        guard let pair = findSurrounding(charsToString(chars), cursor, oldTarget) else {
            effects.append(.message("No surrounding \(Character(old))"))
            return
        }
        guard let newText = changeSurrounding(charsToString(chars), cursor, oldTarget, newTarget)
        else {
            effects.append(.message("No surrounding \(Character(old))"))
            return
        }
        let delims = surroundTargetDelimiters(newTarget)
        let openLen = delims?.0.unicodeScalars.count ?? 0
        let closeLen = delims?.1.unicodeScalars.count ?? 0
        let pad = delims?.2 ?? false
        let newCursor = plugSurroundCursor(pair, openLen, closeLen, pad)
        finishSurround(newText, newCursor, "", nil, dotBody: dotBody)
    }

    func wrapVisualSelectionTag(_ input: String) {
        guard let v = visual else { return }
        let sel = v.selection(chars, cursor)
        noteLastVisual(v)
        guard let first = sel.ranges.first else { return }
        let start = first.lowerBound
        var newText = charsToString(chars)
        var ok = true
        let target = SurroundTarget.tag(input)
        if v.kind == .block {
            for seg in sel.ranges.reversed() {
                guard let t = wrapRange(newText, seg.lowerBound, seg.upperBound, target) else {
                    ok = false
                    break
                }
                newText = t
            }
        } else if let t = wrapRange(newText, first.lowerBound, first.upperBound, target) {
            newText = t
        } else {
            ok = false
        }
        if !ok {
            effects.append(.message("Invalid surround target"))
            return
        }
        let pre = (chars, cursor, undoSeq)
        if newText != charsToString(chars) {
            pushUndoSnapshotTaken(pre)
            assignText(toChars(newText))
            bumpTextVersion()
            modified = true
        }
        cursor = start
        visual = nil
        mode = .normal
        clampCursor()
        syncGoal()
    }

    func completeSurroundChar(_ c: Unicode.Scalar) {
        guard let opCtx = pendingOperator else { return }
        pendingOperator = nil
        switch opCtx.surround {
        case .changeAwaitOld:
            pendingOperator = OpCtx(
                op: opCtx.op, opCount: opCtx.opCount,
                register: opCtx.register, prefixKeys: opCtx.prefixKeys,
                surround: c == "t"
                    ? .changeAwaitNewTag(old: "t", buf: "")
                    : .changeAwaitNew(old: c))
        case .changeAwaitNew(let old):
            if c == "t" {
                pendingOperator = OpCtx(
                    op: opCtx.op, opCount: opCtx.opCount,
                    register: opCtx.register, prefixKeys: opCtx.prefixKeys,
                    surround: .changeAwaitNewTag(old: old, buf: ""))
                return
            }
            if let pair = surroundPair(chars, cursor, old) {
                let (text, newCursor) = changeSurround(charsToString(chars), cursor, pair, c)
                finishSurround(
                    text, newCursor, opCtx.prefixKeys, opCtx.opCount,
                    dotBody: "cs\(Character(old))\(Character(c))")
            } else {
                cancelPendingCounts()
            }
        case .deleteAwaitChar:
            if c == "t" {
                executeSurroundDelete("t")
                return
            }
            if let pair = surroundPair(chars, cursor, c) {
                let (text, newCursor) = deleteSurround(charsToString(chars), cursor, pair)
                finishSurround(
                    text, newCursor, opCtx.prefixKeys, opCtx.opCount,
                    dotBody: "ds\(Character(c))")
            } else {
                cancelPendingCounts()
            }
        case .addAwaitChar(let range, let bodyAfter):
            if c == "t" {
                pendingOperator = OpCtx(
                    op: opCtx.op, opCount: opCtx.opCount,
                    register: opCtx.register, prefixKeys: opCtx.prefixKeys,
                    surround: .addAwaitTag(range: range, bodyAfter: bodyAfter, buf: ""))
                return
            }
            let (text, newCursor) = addSurround(charsToString(chars), range.start, range.end, c)
            finishSurround(
                text, newCursor, opCtx.prefixKeys, opCtx.opCount,
                dotBody: bodyAfter + String(Character(c)))
        default:
            cancelPending()
        }
    }

    func dispatchSurroundTagInput(_ key: Key) {
        guard var opCtx = pendingOperator else { return }
        pendingOperator = nil
        enum TagAction {
            case cancel
            case finish(String)
            case keep
        }
        let action: TagAction
        switch key {
        case .esc, .ctrl("c"):
            action = .cancel
        case .char(">"), .enter:
            var buf = ""
            if case .addAwaitTag(_, _, let b) = opCtx.surround { buf = b }
            if case .changeAwaitNewTag(_, let b) = opCtx.surround { buf = b }
            switch opCtx.surround {
            case .addAwaitTag(let range, let bodyAfter, _):
                opCtx.surround = .addAwaitTag(range: range, bodyAfter: bodyAfter, buf: "")
            case .changeAwaitNewTag(let old, _):
                opCtx.surround = .changeAwaitNewTag(old: old, buf: "")
            default: break
            }
            action = .finish(buf)
        case .backspace:
            switch opCtx.surround {
            case .addAwaitTag(let range, let bodyAfter, var buf):
                if !buf.isEmpty { buf.removeLast() }
                opCtx.surround = .addAwaitTag(range: range, bodyAfter: bodyAfter, buf: buf)
            case .changeAwaitNewTag(let old, var buf):
                if !buf.isEmpty { buf.removeLast() }
                opCtx.surround = .changeAwaitNewTag(old: old, buf: buf)
            default: break
            }
            action = .keep
        case .char(let c):
            switch opCtx.surround {
            case .addAwaitTag(let range, let bodyAfter, var buf):
                buf.append(Character(c))
                opCtx.surround = .addAwaitTag(range: range, bodyAfter: bodyAfter, buf: buf)
            case .changeAwaitNewTag(let old, var buf):
                buf.append(Character(c))
                opCtx.surround = .changeAwaitNewTag(old: old, buf: buf)
            default: break
            }
            action = .keep
        default:
            action = .keep
        }
        switch action {
        case .cancel:
            cancelPending()
        case .finish(let input):
            finishSurroundTagTyped(opCtx, input)
        case .keep:
            pendingOperator = opCtx
        }
    }

    func finishSurroundTagTyped(_ opCtx: OpCtx, _ input: String) {
        guard let (_, full) = tagInputParts(input) else {
            effects.append(.message("Invalid tag name: \(input)"))
            cancelPending()
            return
        }
        let target = SurroundTarget.tag(full)
        switch opCtx.surround {
        case .addAwaitTag(let range, let bodyAfter, _):
            guard let newText = wrapRange(charsToString(chars), range.start, range.end, target)
            else {
                cancelPending()
                return
            }
            let openLen = surroundTargetDelimiters(target)?.0.unicodeScalars.count ?? 0
            let body = bodyAfter + "t\(full)>"
            finishSurround(
                newText, range.start + openLen, opCtx.prefixKeys, opCtx.opCount,
                dotBody: body)
        case .changeAwaitNewTag(let old, _):
            let oldTarget = surroundTargetForChar(old)
            guard let pair = findSurrounding(charsToString(chars), cursor, oldTarget) else {
                cancelPending()
                return
            }
            guard let newText = changeSurrounding(charsToString(chars), cursor, oldTarget, target)
            else {
                cancelPending()
                return
            }
            let delims = surroundTargetDelimiters(target)
            let openLen = delims?.0.unicodeScalars.count ?? 0
            let closeLen = delims?.1.unicodeScalars.count ?? 0
            let pad = delims?.2 ?? false
            let newCursor = plugSurroundCursor(pair, openLen, closeLen, pad)
            let body = "cs\(Character(old))t\(full)>"
            finishSurround(newText, newCursor, opCtx.prefixKeys, opCtx.opCount, dotBody: body)
        default:
            cancelPending()
        }
    }

    func finishSurround(
        _ newText: String, _ newCursor: Int, _ prefix: String,
        _ count: Int?, dotBody: String?
    ) {
        let changed = newText != charsToString(chars)
        let pre = (chars, cursor, undoSeq)
        let newChars = toChars(newText)
        assignText(newChars)
        bumpTextVersion()
        cursor = newCursor
        if changed {
            modified = true
            pushUndoSnapshotTaken(pre)
            if let dotBody = dotBody {
                lastChange = DotChange(
                    prefix: prefix, count: count, body: dotBody,
                    insert: "", enterInsert: false)
            }
        }
        syncGoal()
        clampCursor()
    }

    func doVisualSurround(_ target: Unicode.Scalar) {
        guard let v = visual else { return }
        let sel = v.selection(chars, cursor)
        noteLastVisual(v)
        let pre = (chars, cursor, undoSeq)
        let newText: String
        let newCursor: Int
        switch v.kind {
        case .char:
            let r = sel.ranges[0]
            (newText, newCursor) = addSurround(
                charsToString(chars), r.lowerBound, r.upperBound, target)
        case .line:
            let first = lineOf(chars, sel.ranges[0].lowerBound)
            let last = lineOf(chars, min(chars.count, max(0, sel.ranges[0].upperBound - 1)))
            (newText, newCursor) = surroundLines(charsToString(chars), first, last, target)
        case .block:
            var text = charsToString(chars)
            var firstCursor = cursor
            for (i, r) in sel.ranges.enumerated().reversed() {
                let (t, c) = addSurround(text, r.lowerBound, r.upperBound, target)
                text = t
                if i == 0 { firstCursor = c }
            }
            newText = text
            newCursor = firstCursor
        }
        visual = nil
        mode = .normal
        if newText != charsToString(pre.0) {
            assignText(toChars(newText))
            bumpTextVersion()
            cursor = newCursor
            modified = true
            pushUndoSnapshotTaken(pre)
        }
        syncGoal()
        clampCursor()
    }

    // MARK: - Commentary

    func executeCommentary(_ range: OpRange, dotBody: String, dotCount: Int?) {
        let (first, last) = range.lines(chars)
        let pre = (chars, cursor, undoSeq)
        let cs = CommentString.parse(commentstring)
        let out = toggleComment(charsToString(chars), cursor, first, last, cs)
        if out.changed {
            assignText(toChars(out.text))
            bumpTextVersion()
            cursor = out.cursor
            modified = true
            pushUndoSnapshotTaken(pre)
            lastChange = DotChange(
                prefix: "", count: dotCount, body: dotBody,
                insert: "", enterInsert: false)
        }
        count = nil
        clampCursor()
        syncGoal()
    }

    func doVisualCommentary() {
        guard let v = visual else { return }
        count = nil
        let sel = v.selection(chars, cursor)
        let firstLine = lineOf(chars, sel.ranges[0].lowerBound)
        let lastSegEnd = sel.ranges.last?.upperBound ?? 0
        let lastLine = lineOf(chars, min(chars.count, max(0, lastSegEnd - 1)))
        noteLastVisual(v)
        let pre = (chars, cursor, undoSeq)
        let cs = CommentString.parse(commentstring)
        let out = toggleComment(charsToString(chars), cursor, firstLine, lastLine, cs)
        visual = nil
        mode = .normal
        if out.changed {
            assignText(toChars(out.text))
            bumpTextVersion()
            modified = true
            pushUndoSnapshotTaken(pre)
        }
        let ranges = lineRanges(chars)
        let li = min(firstLine, ranges.count - 1)
        cursor = ranges[li].0
        syncGoal()
        clampCursor()
    }

    // MARK: - z / Ctrl-W / gs aliases / gf/gx

    func foldActionForChar(_ c: Unicode.Scalar) -> FoldAction? {
        switch c {
        case "c": return .close
        case "o": return .open
        case "a": return .toggle
        case "C": return .closeRecursive
        case "O": return .openRecursive
        case "A": return .toggleRecursive
        case "v": return .openAtCursor
        case "x": return .update
        case "X": return .reset
        case "m": return .foldMore
        case "r": return .foldLess
        case "M": return .closeAll
        case "R": return .openAll
        default: return nil
        }
    }

    func doZFold(_ action: FoldAction) {
        let cnt = count
        count = nil
        let line = lineOf(chars, cursor)
        foldState.apply(action, line: line, count: cnt)
        options.foldlevel = foldState.foldlevel
        options.foldenable = foldState.enabled
        syncMotionFoldView()
        if directHiddenActive {
            let snapped = snapHiddenCursorPos(cursor)
            if snapped != cursor {
                cursor = snapped
                syncGoal()
            }
        } else {
            cursor = snapHiddenCursorPos(cursor)
            if cursor > 0 || line == 0 { syncGoal() }
        }
        effects.append(.fold(action: action, line: line, count: cnt))
    }

    func doZScroll(_ c: UnicodeScalar) {
        let cnt = count ?? 1
        count = nil
        let cursorLine = lineOf(chars, cursor)
        let height = max(1, pageLines)
        let hidden = effectiveHiddenLines()
        let top: Int
        if hidden.isEmpty {
            switch c {
            case "t": top = max(0, cursorLine - (cnt - 1))
            case "z": top = max(0, cursorLine - height / 2)
            default: top = max(0, cursorLine + cnt - height)
            }
        } else {
            let total = lineRanges(chars).count
            let lastVisible = max(0, total - hiddenTotalLines(hidden) - 1)
            let cursorIdx = visibleLineIndex(hidden, normalizeVisibleLine(hidden, cursorLine))
            let topIdx: Int
            switch c {
            case "t": topIdx = max(0, cursorIdx - (cnt - 1))
            case "z": topIdx = max(0, cursorIdx - height / 2)
            default: topIdx = max(0, cursorIdx + cnt - height)
            }
            top = visibleLineAtIndex(hidden, min(topIdx, lastVisible), total)
        }
        setViewportTop(top)
    }

    func doScrollViewport(_ down: Bool) {
        let cnt = count ?? 1
        count = nil
        let page = max(1, pageLines)
        let hidden = effectiveHiddenLines()
        let total = lineRanges(chars).count
        if hidden.isEmpty {
            let lastLine = max(0, total - 1)
            let newTop = down ? min(viewportTop + cnt, lastLine) : max(0, viewportTop - cnt)
            let cursorLine = lineOf(chars, cursor)
            let bottom = min(newTop + page - 1, lastLine)
            if cursorLine < newTop || cursorLine > bottom {
                let targetLine = down ? newTop : bottom
                let ls = lineRangeByIndex(chars, targetLine).0
                let ce = lineEndContent(chars, ls)
                let col = colOf(chars, cursor)
                let goal = motionCtx.goalColumn
                cursor = ce > ls ? ls + min(col, ce - ls - 1) : ls
                motionCtx.goalColumn = goal
            }
            setViewportTop(newTop)
            return
        }
        let lastVisible = max(0, total - hiddenTotalLines(hidden) - 1)
        let topIdx = visibleLineIndex(hidden, normalizeVisibleLine(hidden, viewportTop))
        let newTopIdx = down ? min(topIdx + cnt, lastVisible) : max(0, topIdx - cnt)
        let cursorLine = lineOf(chars, cursor)
        let cursorIdx = visibleLineIndex(hidden, normalizeVisibleLine(hidden, cursorLine))
        let bottomIdx = min(newTopIdx + page - 1, lastVisible)
        if cursorIdx < newTopIdx || cursorIdx > bottomIdx {
            let targetIdx = down ? newTopIdx : bottomIdx
            let targetLine = visibleLineAtIndex(hidden, targetIdx, total)
            let ls = lineRangeByIndex(chars, targetLine).0
            let ce = lineEndContent(chars, ls)
            let col = colOf(chars, cursor)
            let goal = motionCtx.goalColumn
            cursor = ce > ls ? ls + min(col, ce - ls - 1) : ls
            motionCtx.goalColumn = goal
        }
        setViewportTop(visibleLineAtIndex(hidden, newTopIdx, total))
    }

    func adjustViewportForCursor() {
        let page = max(1, pageLines)
        let eff = min(options.scrolloff, max(0, page - 1) / 2)
        let cursorLine = lineOf(chars, cursor)
        let hidden = effectiveHiddenLines()
        let total = lineRanges(chars).count
        if hidden.isEmpty {
            let maxTop = max(0, total - page)
            var top = viewportTop
            if cursorLine < top + eff {
                top = max(0, cursorLine - eff)
            } else if cursorLine > top + page - 1 - eff {
                top = cursorLine + eff - (page - 1)
            }
            top = min(max(0, top), maxTop)
            if top != viewportTop { setViewportTop(top) }
            return
        }
        let totalVisible = max(0, total - hiddenTotalLines(hidden))
        let maxTop = max(0, totalVisible - page)
        let cursorIdx = visibleLineIndex(hidden, normalizeVisibleLine(hidden, cursorLine))
        let oldTopIdx = visibleLineIndex(hidden, normalizeVisibleLine(hidden, viewportTop))
        var topIdx = oldTopIdx
        if cursorIdx < topIdx + eff {
            topIdx = max(0, cursorIdx - eff)
        } else if cursorIdx > topIdx + page - 1 - eff {
            topIdx = cursorIdx + eff - (page - 1)
        }
        topIdx = min(max(0, topIdx), maxTop)
        if topIdx != oldTopIdx {
            setViewportTop(visibleLineAtIndex(hidden, topIdx, total))
        }
    }

    func handleCtrlW(_ key: Key) {
        guard case .char(let c) = key else { return }
        switch c {
        case "h": effects.append(.command("window.focusLeft"))
        case "j": effects.append(.command("window.focusDown"))
        case "k": effects.append(.command("window.focusUp"))
        case "l": effects.append(.command("window.focusRight"))
        case "c": effects.append(.command("window.close"))
        case "w": effects.append(.command("window.cycleFocus"))
        case "p": effects.append(.command("window.focusPrevious"))
        case "o": effects.append(.command("window.closeOthers"))
        case "=": effects.append(.command("window.equalizeSizes"))
        default: break
        }
        count = nil
    }

    func handleGsAlias(_ key: Key) {
        guard case .char(let c) = key else { return }
        switch c {
        case "a": enterPlug("YSurround")
        case "d": enterPlug("DSurround")
        case "r": enterPlug("CSurround")
        default: break
        }
    }

    func filenameAtCursor() -> String? {
        guard cursor >= 0 && cursor < chars.count else { return nil }
        func isFname(_ c: Unicode.Scalar) -> Bool {
            isAlphanumericScalar(c) || c == "/" || c == "." || c == "-" || c == "_"
                || c == "+" || c == "," || c == "$" || c == "%" || c == "~" || c == "="
        }
        if !isFname(chars[cursor]) { return nil }
        var start = cursor
        while start > 0 && isFname(chars[start - 1]) { start -= 1 }
        var end = cursor + 1
        while end < chars.count && isFname(chars[end]) { end += 1 }
        return sliceToString(chars, start..<end)
    }

    func normalizePathLexical(_ path: String) -> String {
        let absolute = path.hasPrefix("/")
        var parts: [String] = []
        for seg in path.split(separator: "/", omittingEmptySubsequences: true) {
            let s = String(seg)
            if s == "." { continue }
            if s == ".." {
                if let last = parts.last, last != ".." {
                    parts.removeLast()
                } else if !absolute {
                    parts.append("..")
                }
                continue
            }
            parts.append(s)
        }
        var out = (absolute ? "/" : "") + parts.joined(separator: "/")
        if out.isEmpty { out = absolute ? "/" : "." }
        return out
    }

    func resolveOpenFilePath(_ raw: String, filename: String?, workspaceRoot: String?) -> String {
        if raw.hasPrefix("~") { return raw }
        if raw.hasPrefix("/") { return normalizePathLexical(raw) }
        let base: String
        if let fn = filename, fn.contains("/") {
            base = String(fn[..<fn.lastIndex(of: "/")!])
        } else if let root = workspaceRoot {
            base = root
        } else {
            base = ""
        }
        if base.isEmpty { return normalizePathLexical(raw) }
        let joined = base.hasSuffix("/") ? base + raw : base + "/" + raw
        return normalizePathLexical(joined)
    }

    func urlAtCursor() -> String? {
        guard cursor < chars.count else { return nil }
        func isUrlChar(_ c: Unicode.Scalar) -> Bool {
            !CharacterSet.whitespacesAndNewlines.contains(c)
                && !["\"", "'", "`", "<", ">", "(", ")", "[", "]", "{", "}"].contains(c)
        }
        if !isUrlChar(chars[cursor]) { return nil }
        var start = cursor
        while start > 0 && isUrlChar(chars[start - 1]) { start -= 1 }
        var end = cursor + 1
        while end < chars.count && isUrlChar(chars[end]) { end += 1 }
        while end > start && [".", ",", ";", ":", "!", "?"].contains(chars[end - 1]) { end -= 1 }
        var delim: Int?
        var i = start
        while i + 2 < end {
            if chars[i] == ":" && chars[i + 1] == "/" && chars[i + 2] == "/" {
                delim = i
                break
            }
            i += 1
        }
        guard let d = delim else { return nil }
        var schemeStart = d
        while schemeStart > start {
            let c = chars[schemeStart - 1]
            let ok = isAlphanumericScalar(c) || c == "+" || c == "-" || c == "."
            if !ok { break }
            schemeStart -= 1
        }
        if schemeStart == d { return nil }
        let first = chars[schemeStart]
        let isAlpha =
            (first.value >= 65 && first.value <= 90) || (first.value >= 97 && first.value <= 122)
        if !isAlpha || end <= d + 3 || cursor < schemeStart { return nil }
        return sliceToString(chars, schemeStart..<end)
    }

    func doGf() {
        count = nil
        guard let raw = filenameAtCursor() else {
            effects.append(.message("E447: Can't find file under cursor"))
            return
        }
        let path = resolveOpenFilePath(raw, filename: filename, workspaceRoot: workspaceRoot)
        effects.append(.openFile(path: path, raw: raw))
    }

    func doGx() {
        count = nil
        if let url = urlAtCursor() {
            effects.append(.openUrl(url: url))
            return
        }
        if let raw = filenameAtCursor(),
            (raw.contains(".") || raw.contains("/"))
                && raw.unicodeScalars.contains(where: { isAlphanumericScalar($0) })
        {
            let path = resolveOpenFilePath(raw, filename: filename, workspaceRoot: workspaceRoot)
            effects.append(.openFile(path: path, raw: raw))
            return
        }
        effects.append(.message("No URL or file under cursor"))
    }

    // MARK: - Small helpers

    func pushCountDigit(_ c: Unicode.Scalar) {
        let d = Int(c.value - 48)
        if let n = count {
            count = n > Int.max / 10 ? Int.max : n * 10 + d
        } else {
            count = d
        }
    }

    func countPrefix() -> String { count.map(String.init) ?? "" }

    func beginOperator(_ op: Operator) {
        let (prefix, register) = takeRegister()
        pendingOperator = OpCtx(
            op: op, opCount: count, register: register,
            prefixKeys: prefix, surround: nil)
        count = nil
    }

    func takeRegister() -> (String, RegisterName) {
        if let (name, keys) = registerPrefix {
            registerPrefix = nil
            return (keys, name)
        }
        return ("", .unnamed)
    }

    func takeRegisterPrefix() -> String {
        if let (_, keys) = registerPrefix {
            registerPrefix = nil
            return keys
        }
        return ""
    }

    func cancelPendingCounts() {
        count = nil
        opCount = nil
    }

    func cancelPending() {
        cancelPendingCounts()
        pendingOperator = nil
        pendingFind = nil
        pendingMark = nil
        pendingSetMark = false
        pendingG = false
        pendingBracket = nil
        pendingTextobj = nil
        pendingGsSurround = false
        pendingSneak = nil
        pendingEasymotion = nil
        pendingReplace = false
        registerPrefix = nil
        pendingPluginOp = nil
        pendingSurround = nil
        pendingGS = false
        pendingCtrlW = false
        pendingZZ = false
    }

    func cancelVisualPending() {
        pendingSneak = nil
        pendingEasymotion = nil
        pendingFind = nil
        pendingMark = nil
        pendingSetMark = false
        pendingTextobj = nil
        pendingGsVisual = false
        pendingVisualSurround = false
        pendingReplace = false
        pendingG = false
        pendingBracket = nil
        registerPrefix = nil
        count = nil
    }

    func pushUndo() {
        pushUndoSnapshotTaken((chars, cursor, undoSeq))
    }

    func pushUndoSnapshot(_ ch: VChars, _ cur: Int) {
        pushUndoSnapshotTaken((ch, cur, undoSeq))
    }

    func pushUndoSnapshotTaken(_ snapIn: (VChars, Int, Int)) {
        if undoSuppress > 0 { return }
        var snap = snapIn
        if snap.2 == undoSeq {
            undoSeqHigh += 1
            undoSeq = undoSeqHigh
        }
        snap.2 = undoSeq
        undoStack.append(snap)
        if undoStack.count > 1000 { undoStack.removeFirst() }
        redoStack = []
    }

    func clampCursor() {
        if mode == .insert || mode == .replace {
            cursor = min(max(0, cursor), chars.count)
        } else {
            cursor = clampNormalCursor(chars, cursor)
        }
        cursor = snapHiddenCursorPos(cursor)
    }

    func syncGoal() {
        let col = colOf(chars, cursor)
        if motionCtx.goalColumn != .endOfLine {
            motionCtx.goalColumn = .column(col)
        }
    }

    func recordJump(_ pos: Int) {
        Self.recordPosition(&jumpList, &jumpIndex, pos)
    }

    static func recordPosition(_ list: inout [Int], _ index: inout Int?, _ pos: Int) {
        if let idx = index {
            if list.count > idx + 1 {
                list.removeSubrange((idx + 1)...)
            }
            index = nil
            if list.indices.contains(idx), list[idx] == pos {
                return
            }
        }
        if list.last != pos {
            list.append(pos)
            if list.count > 100 { list.removeFirst() }
        }
    }

    static func stepPosition(
        _ list: inout [Int], _ index: inout Int?, _ cursor: inout Int,
        backward: Bool, textLen: Int
    ) -> Bool {
        if backward {
            if list.isEmpty { return false }
            if index == nil {
                list.append(cursor)
                if list.count > 100 { list.removeFirst() }
            }
            let idx = index ?? (list.count - 1)
            if idx == 0 {
                index = 0
                return false
            }
            index = idx - 1
            cursor = min(list[idx - 1], textLen)
            return true
        } else {
            guard let idx = index else { return false }
            if idx + 1 >= list.count { return false }
            index = idx + 1
            cursor = min(list[idx + 1], textLen)
            return true
        }
    }

    func setContextMark() {
        setContextMarkAt(cursor)
    }

    func setContextMarkAt(_ at: Int) {
        let lc = lineColOf(chars, at)
        motionCtx.marks["'"] = lc
        motionCtx.marks["`"] = lc
    }

    func recordChange(_ pos: Int) {
        Self.recordPosition(&changeList, &changeIndex, pos)
    }

    func isMarkName(_ c: Unicode.Scalar) -> Bool {
        (c.value >= 48 && c.value <= 57) || (c.value >= 65 && c.value <= 90)
            || (c.value >= 97 && c.value <= 122) || c == "'" || c == "`"
            || c == "<" || c == ">"
    }
}

struct DotParts {
    var prefix: String
    var count: Int?
    var bodyAfter: String
}

enum InsertEntry {
    case beforeCursor, afterCursor, firstNonBlank, endOfLine, newLineBelow, newLineAbove

    var key: String {
        switch self {
        case .beforeCursor: return "i"
        case .afterCursor: return "a"
        case .firstNonBlank: return "I"
        case .endOfLine: return "A"
        case .newLineBelow: return "o"
        case .newLineAbove: return "O"
        }
    }
}
