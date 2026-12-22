// Port of core/crates/vim/src/keymap_vim.rs (mapping table, key
// notation and <Action> translation).
import Foundation

public let SCOPE_NORMAL: UInt8 = 1
public let SCOPE_VISUAL: UInt8 = 2
public let SCOPE_OPERATOR: UInt8 = 4
public let SCOPE_INSERT: UInt8 = 8
public let SCOPE_SELECT: UInt8 = 16
public let SCOPE_CMDLINE: UInt8 = 32

public enum RhsToken: Equatable, Sendable {
    case key(Key)
    case action(String)
    case plug(String)
    case nop
}

public enum ExprCond: Equatable, Sendable {
    case countIsZero, countNonZero, countPositive, searchForward, searchBackward
}

public struct ExprSpec: Equatable, Sendable {
    public var cond: ExprCond
    public var thenTokens: [RhsToken]
    public var elseTokens: [RhsToken]

    public static func parse(_ text: String, _ leader: String, _ localleader: String) throws -> ExprSpec {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let (condText, rest) = splitTernary(trimmed) else {
            throw VimError.message("unsupported <expr>: \(text)")
        }
        let cond = try parseExprCond(condText.trimmingCharacters(in: .whitespaces))
        guard let (thenText, elseText) = splitBranches(rest) else {
            throw VimError.message("unsupported <expr> branches: \(text)")
        }
        let thenRaw = try unquoteExprBranch(thenText)
        let elseRaw = try unquoteExprBranch(elseText)
        return ExprSpec(cond: cond,
                        thenTokens: try tokenizeRhs(thenRaw, leader, localleader),
                        elseTokens: try tokenizeRhs(elseRaw, leader, localleader))
    }

    public func evaluate(_ count: Int, _ searchForward: Bool) -> [RhsToken] {
        let holds: Bool
        switch cond {
        case .countIsZero: holds = count == 0
        case .countNonZero, .countPositive: holds = count > 0
        case .searchForward: holds = searchForward
        case .searchBackward: holds = !searchForward
        }
        return holds ? thenTokens : elseTokens
    }
}

func parseExprCond(_ text: String) throws -> ExprCond {
    let squished = String(text.unicodeScalars.filter { !CharacterSet.whitespaces.contains($0) })
    switch squished {
    case "v:count==0": return .countIsZero
    case "v:count!=0": return .countNonZero
    case "v:count>0": return .countPositive
    case "v:searchforward": return .searchForward
    case "!v:searchforward": return .searchBackward
    default: throw VimError.message("unsupported <expr> condition: \(squished)")
    }
}

func splitTernary(_ text: String) -> (String, String)? {
    let chars = Array(text)
    var quote: Character?
    for (i, c) in chars.enumerated() {
        if let q = quote {
            if c == q { quote = nil }
        } else if c == "'" || c == "\"" {
            quote = c
        } else if c == "?" {
            return (String(chars[..<i]), String(chars[(i + 1)...]))
        }
    }
    return nil
}

func splitBranches(_ text: String) -> (String, String)? {
    let chars = Array(text)
    var quote: Character?
    for (i, c) in chars.enumerated() {
        if let q = quote {
            if c == q { quote = nil }
        } else if c == "'" || c == "\"" {
            quote = c
        } else if c == ":" {
            return (String(chars[..<i]).trimmingCharacters(in: .whitespaces),
                    String(chars[(i + 1)...]).trimmingCharacters(in: .whitespaces))
        }
    }
    return nil
}

func unquoteExprBranch(_ text: String) throws -> String {
    let t = text.trimmingCharacters(in: .whitespaces)
    if t.hasPrefix("'"), t.hasSuffix("'"), t.count >= 2 {
        return String(t.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
    }
    if t.hasPrefix("\""), t.hasSuffix("\""), t.count >= 2 {
        return unescapeDouble(String(t.dropFirst().dropLast()))
    }
    throw VimError.message("expected a quoted <expr> branch: \(t)")
}

public func unescapeDouble(_ text: String) -> String {
    var out = ""
    var it = text.unicodeScalars.makeIterator()
    while let c = it.next() {
        if c != "\\" {
            out.append(Character(c))
            continue
        }
        guard let n = it.next() else {
            out.append("\\")
            break
        }
        switch n {
        case "n": out.append("\n")
        case "t": out.append("\t")
        case "r": out.append("\r")
        case "\\": out.append("\\")
        case "\"": out.append("\"")
        default:
            out.append("\\")
            out.append(Character(n))
        }
    }
    return out
}

func leaderKeys(_ leader: String) -> [Key] {
    if leader.isEmpty { return [.char("\\")] }
    return leader.unicodeScalars.map { .char($0) }
}

func readAngle(_ chars: [Unicode.Scalar], _ start: Int) -> (String, Int)? {
    var inner = ""
    var i = start
    while i < chars.count {
        if chars[i] == ">" { return (inner, i + 1) }
        inner.append(Character(chars[i]))
        i += 1
    }
    return nil
}

public func tokenizeLhs(_ text: String, _ leader: String, _ localleader: String) throws -> [Key] {
    let chars = Array(text.unicodeScalars)
    var out: [Key] = []
    var i = 0
    while i < chars.count {
        if chars[i] != "<" {
            out.append(.char(chars[i]))
            i += 1
            continue
        }
        guard let (inner, next) = readAngle(chars, i + 1) else {
            if i + 1 >= chars.count {
                out.append(.char("<"))
                i += 1
                continue
            }
            throw VimError.message("unterminated <…> in key notation: \(text)")
        }
        i = next
        let lower = inner.lowercased()
        if lower == "leader" {
            out.append(contentsOf: leaderKeys(leader))
        } else if lower == "localleader" {
            out.append(contentsOf: leaderKeys(localleader))
        } else if let k = angleKey(inner) {
            out.append(k)
        } else {
            out.append(.char("<"))
            for s in inner.unicodeScalars { out.append(.char(s)) }
            out.append(.char(">"))
        }
    }
    return out
}

public func angleKey(_ inner: String) -> Key? {
    let lower = inner.lowercased()
    switch lower {
    case "esc", "escape": return .esc
    case "cr", "enter", "return": return .enter
    case "bs", "backspace": return .backspace
    case "tab": return .tab
    case "space": return .char(" ")
    case "lt": return .char("<")
    case "bar": return .char("|")
    default: break
    }
    let chars = Array(lower.unicodeScalars)
    if chars.count == 3 && chars[1] == "-" {
        switch chars[0] {
        case "c": return .ctrl(chars[2])
        case "a", "m": return .alt(chars[2])
        case "s":
            let up = String(chars[2]).uppercased()
            if let sc = up.unicodeScalars.first { return .char(sc) }
        default: break
        }
    }
    return nil
}

public func tokenizeRhs(_ text: String, _ leader: String, _ localleader: String) throws -> [RhsToken] {
    let chars = Array(text.unicodeScalars)
    var out: [RhsToken] = []
    var i = 0
    while i < chars.count {
        if chars[i] != "<" {
            out.append(.key(.char(chars[i])))
            i += 1
            continue
        }
        guard let (inner, next) = readAngle(chars, i + 1) else {
            out.append(.key(.char("<")))
            i += 1
            continue
        }
        let lower = inner.lowercased()
        if lower == "action" {
            guard next < chars.count && chars[next] == "(" else {
                throw VimError.message("expected (Id) after <Action> in \(text)")
            }
            var j = next + 1
            var id = ""
            while j < chars.count && chars[j] != ")" {
                id.append(Character(chars[j]))
                j += 1
            }
            if j >= chars.count { throw VimError.message("unterminated <Action>(…) in \(text)") }
            out.append(.action(id))
            i = j + 1
            continue
        }
        if lower == "plug" {
            if next < chars.count && chars[next] == "(" {
                var j = next + 1
                var innerName = ""
                while j < chars.count && chars[j] != ")" {
                    innerName.append(Character(chars[j]))
                    j += 1
                }
                if j >= chars.count { throw VimError.message("unterminated <Plug>(…) in \(text)") }
                if innerName.isEmpty { throw VimError.message("expected a name after <Plug>( in \(text)") }
                out.append(.plug("(\(innerName))"))
                i = j + 1
                continue
            }
            var j = next
            var name = ""
            while j < chars.count {
                let c = chars[j]
                let isAlphaNum = (c.value >= 48 && c.value <= 57) || (c.value >= 65 && c.value <= 90)
                    || (c.value >= 97 && c.value <= 122)
                if !isAlphaNum && c != "_" && c != "-" { break }
                name.append(Character(c))
                j += 1
            }
            if name.isEmpty { throw VimError.message("expected a name after <Plug> in \(text)") }
            out.append(.plug(name))
            i = j
            continue
        }
        if lower == "nop" {
            out.append(.nop)
            i = next
            continue
        }
        if lower == "leader" {
            for k in leaderKeys(leader) { out.append(.key(k)) }
            i = next
            continue
        }
        if lower == "localleader" {
            for k in leaderKeys(localleader) { out.append(.key(k)) }
            i = next
            continue
        }
        if let k = angleKey(inner) {
            out.append(.key(k))
            i = next
        } else {
            out.append(.key(.char("<")))
            for s in inner.unicodeScalars { out.append(.key(.char(s))) }
            out.append(.key(.char(">")))
            i = next
        }
    }
    return out
}

public struct Mapping: Equatable, Sendable {
    public var scopes: UInt8
    public var lhs: [Key]
    public var lhsDisplay: String
    public var rhs: [RhsToken]
    public var expr: ExprSpec?
    public var recursive: Bool
    public var line: Int
}

public struct MappingTable: Equatable, Sendable {
    public var mappings: [Mapping] = []
    public var leader: [Key] = [.char("\\")]
    public var localleader: [Key] = [.char("\\")]

    public init() {}

    public mutating func setLeader(_ keys: [Key]) {
        if !keys.isEmpty { leader = keys }
    }

    public mutating func setLocalleader(_ keys: [Key]) {
        if !keys.isEmpty { localleader = keys }
    }

    public var isEmpty: Bool { mappings.isEmpty }
    public var count: Int { mappings.count }

    @discardableResult
    public mutating func insert(_ mapping: Mapping) -> Int {
        var replaced = 0
        let scopes = mapping.scopes
        let lhs = mapping.lhs
        var kept: [Mapping] = []
        for var m in mappings {
            if m.lhs == lhs && (m.scopes & scopes) != 0 {
                m.scopes &= ~scopes
                replaced += 1
                if m.scopes != 0 { kept.append(m) }
            } else {
                kept.append(m)
            }
        }
        kept.append(mapping)
        mappings = kept
        return replaced
    }

    @discardableResult
    public mutating func remove(_ lhs: [Key], _ scopes: UInt8) -> Int {
        let before = mappings.count
        var kept: [Mapping] = []
        for var m in mappings {
            if m.lhs == lhs {
                m.scopes &= ~scopes
                if m.scopes != 0 { kept.append(m) }
            } else {
                kept.append(m)
            }
        }
        mappings = kept
        return before - mappings.count
    }

    public func exact(_ scope: UInt8, _ lhs: [Key]) -> Mapping? {
        mappings.first { ($0.scopes & scope) != 0 && $0.lhs == lhs }
    }

    public func hasLonger(_ scope: UInt8, _ prefix: [Key]) -> Bool {
        mappings.contains { m in
            (m.scopes & scope) != 0 && m.lhs.count > prefix.count
                && Array(m.lhs.prefix(prefix.count)) == prefix
        }
    }

    public func hasPrefix(_ scope: UInt8, _ prefix: [Key]) -> Bool {
        mappings.contains { ($0.scopes & scope) != 0 && Array($0.lhs.prefix(prefix.count)) == prefix }
    }

    public func leaderSequences() -> [[Key]] {
        var seen: [[Key]] = []
        for m in mappings {
            if !leader.isEmpty && m.lhs.count > leader.count
                && Array(m.lhs.prefix(leader.count)) == leader && !seen.contains(m.lhs) {
                seen.append(m.lhs)
            }
        }
        return seen
    }

    public static func notation(_ keys: [Key]) -> String {
        keys.map { $0.notation }.joined()
    }
}

public struct ActionMap {
    public var commandID: String
    public var title: String
    public var category: String
    public var stub: Bool
}

public func actionToCommand(_ action: String) -> ActionMap? {
    func mapped(_ id: String, _ title: String, _ cat: String) -> ActionMap {
        ActionMap(commandID: id, title: title, category: cat, stub: false)
    }
    func stubbed(_ id: String, _ title: String, _ cat: String) -> ActionMap {
        ActionMap(commandID: id, title: title, category: cat, stub: true)
    }
    switch action {
    case "SaveAll": return mapped("editor.saveAll", "Save All", "file")
    case "GotoFile": return mapped("finder.show", "Show File Finder", "finder")
    case "Switcher": return mapped("buffer.switcher", "Switch Buffer", "buffer")
    case "RecentFiles": return mapped("buffer.recent", "Recent Files", "buffer")
    case "NewScratchFile": return mapped("buffer.newScratch", "New Scratch File", "buffer")
    case "ActivateProjectToolWindow": return mapped("explorer.toggle", "Toggle Explorer", "explorer")
    case "SelectInProjectView": return mapped("explorer.revealCurrent", "Reveal in Explorer", "explorer")
    case "ActivateTerminalToolWindow": return mapped("workbench.toggleTerminal", "Toggle Terminal", "terminal")
    case "CloseAllEditorsButActive": return mapped("buffer.closeOthers", "Close Other Buffers", "buffer")
    case "PinActiveTab": return mapped("buffer.togglePin", "Pin Buffer", "buffer")
    case "CloseAllUnpinnedEditors": return mapped("buffer.closeUnpinned", "Close Unpinned Buffers", "buffer")
    case "CloseAllToTheLeft": return mapped("buffer.closeToLeft", "Close Buffers to the Left", "buffer")
    case "CloseAllToTheRight": return mapped("buffer.closeToRight", "Close Buffers to the Right", "buffer")
    case "FindInPath": return mapped("search.project", "Search in Project", "search")
    case "Find": return mapped("editor.find", "Find", "editor")
    case "ReplaceInPath": return mapped("search.replaceProject", "Replace in Project", "search")
    case "FileStructurePopup": return mapped("symbol.documentSymbols", "File Structure", "symbol")
    case "GotoSymbol": return mapped("symbol.workspaceSymbols", "Go to Symbol", "symbol")
    case "GotoAction": return mapped("workbench.showCommands", "Show Commands", "workbench")
    case "GotoDeclaration": return mapped("lsp.gotoDefinition", "Go to Definition", "lsp")
    case "GotoImplementation": return mapped("lsp.gotoImplementation", "Go to Implementation", "lsp")
    case "GotoTypeDeclaration": return mapped("lsp.gotoTypeDefinition", "Go to Type Definition", "lsp")
    case "FindUsages": return mapped("lsp.references", "Find Usages", "lsp")
    case "ShowHoverInfo": return mapped("lsp.hover", "Show Hover", "lsp")
    case "ParameterInfo": return mapped("lsp.signatureHelp", "Signature Help", "lsp")
    case "ShowIntentionActions": return mapped("lsp.codeActions", "Code Actions", "lsp")
    case "RenameElement": return mapped("lsp.rename", "Rename Symbol", "lsp")
    case "ReformatCode": return mapped("lsp.format", "Format", "lsp")
    case "OptimizeImports": return mapped("lsp.organizeImports", "Organize Imports", "lsp")
    case "ActivateStructureToolWindow": return mapped("outline.toggle", "Toggle Outline", "symbol")
    case "ShowErrorDescription": return mapped("diagnostics.showDetail", "Show Diagnostic", "diagnostics")
    case "GotoNextError": return mapped("diagnostics.next", "Next Diagnostic", "diagnostics")
    case "GotoPreviousError": return mapped("diagnostics.previous", "Previous Diagnostic", "diagnostics")
    case "ActivateProblemsViewToolWindow": return mapped("diagnostics.togglePanel", "Toggle Problems", "diagnostics")
    case "ActivateFindToolWindow": return mapped("search.toggleResults", "Toggle Search Results", "search")
    case "SplitHorizontally": return mapped("window.splitBelow", "Split Below", "window")
    case "SplitVertically": return mapped("window.splitRight", "Split Right", "window")
    case "MaximizeEditorInSplit": return mapped("window.toggleMaximize", "Maximize Split", "window")
    case "ActivateVersionControlToolWindow": return mapped("git.togglePanel", "Toggle Git Panel", "git")
    case "ActivateCommitToolWindow": return mapped("git.commitPanel", "Commit Panel", "git")
    case "Vcs.Show.Log": return mapped("git.log", "Git Log", "git")
    case "Vcs.ShowTabbedFileHistory": return mapped("git.fileHistory", "File History", "git")
    case "Annotate": return stubbed("git.toggleBlame", "Toggle Blame", "git")
    case "Compare.SameVersion": return mapped("git.diffFile", "Diff File", "git")
    case "VcsShowNextChangeMarker": return mapped("git.nextHunk", "Next Hunk", "git")
    case "VcsShowPrevChangeMarker": return mapped("git.previousHunk", "Previous Hunk", "git")
    case "Debug", "Run": return mapped("task.run", "Run", "task")
    case "ChooseDebugConfiguration", "ChooseRunConfiguration": return mapped("task.choose", "Choose Configuration", "task")
    case "Resume": return stubbed("debug.resume", "Resume Debugger", "debug")
    case "ToggleLineBreakpoint": return stubbed("debug.toggleBreakpoint", "Toggle Breakpoint", "debug")
    case "EditBreakpoint": return stubbed("debug.editBreakpoint", "Edit Breakpoint", "debug")
    case "RunToCursor": return stubbed("debug.runToCursor", "Run to Cursor", "debug")
    case "StepInto": return stubbed("debug.stepInto", "Step Into", "debug")
    case "StepOut": return stubbed("debug.stepOut", "Step Out", "debug")
    case "StepOver": return stubbed("debug.stepOver", "Step Over", "debug")
    case "Pause": return stubbed("debug.pause", "Pause Debugger", "debug")
    case "Stop": return mapped("task.cancel", "Cancel Task", "task")
    case "ActivateDebugToolWindow": return mapped("task.toggleOutput", "Toggle Run Output", "task")
    case "EvaluateExpression": return stubbed("debug.evaluate", "Evaluate Expression", "debug")
    case "RunClass": return mapped("task.runContext", "Run Context", "task")
    case "copilot.chat.show": return stubbed("ai.chat", "Copilot Chat", "ai")
    case "copilot.chat.inline": return stubbed("ai.inlineChat", "Copilot Inline Chat", "ai")
    case "copilot.openStatus": return stubbed("ai.status", "Copilot Status", "ai")
    case "copilot.settings": return stubbed("ai.settings", "Copilot Settings", "ai")
    case "InsertInlineCompletionAction": return mapped("completion.accept", "Accept Completion", "completion")
    case "InsertInlineCompletionWordAction": return mapped("completion.acceptWord", "Accept Completion Word", "completion")
    case "InsertInlineCompletionLineAction": return mapped("completion.acceptLine", "Accept Completion Line", "completion")
    case "CallInlineCompletionAction": return mapped("completion.trigger", "Trigger Completion", "completion")
    case "NextInlineCompletionSuggestionAction": return mapped("completion.next", "Next Completion", "completion")
    case "PrevInlineCompletionSuggestionAction": return mapped("completion.previous", "Previous Completion", "completion")
    case "ToggleZenMode": return mapped("workbench.toggleZen", "Toggle Zen Mode", "workbench")
    case "MoveLineDown": return mapped("editor.moveLineDown", "Move Line Down", "editor")
    case "MoveLineUp": return mapped("editor.moveLineUp", "Move Line Up", "editor")
    default: return nil
    }
}

public func knownActions() -> [String] {
    [
        "SaveAll", "GotoFile", "Switcher", "RecentFiles", "NewScratchFile",
        "ActivateProjectToolWindow", "SelectInProjectView", "ActivateTerminalToolWindow",
        "CloseAllEditorsButActive", "PinActiveTab", "CloseAllUnpinnedEditors",
        "CloseAllToTheLeft", "CloseAllToTheRight", "FindInPath", "Find", "ReplaceInPath",
        "FileStructurePopup", "GotoSymbol", "GotoAction", "GotoDeclaration",
        "GotoImplementation", "GotoTypeDeclaration", "FindUsages", "ShowHoverInfo",
        "ParameterInfo", "ShowIntentionActions", "RenameElement", "ReformatCode",
        "OptimizeImports", "ActivateStructureToolWindow", "ShowErrorDescription",
        "GotoNextError", "GotoPreviousError", "ActivateProblemsViewToolWindow",
        "ActivateFindToolWindow", "SplitHorizontally", "SplitVertically",
        "MaximizeEditorInSplit", "ActivateVersionControlToolWindow",
        "ActivateCommitToolWindow", "Vcs.Show.Log", "Vcs.ShowTabbedFileHistory",
        "Annotate", "Compare.SameVersion", "VcsShowNextChangeMarker",
        "VcsShowPrevChangeMarker", "Debug", "ChooseDebugConfiguration", "Resume",
        "ToggleLineBreakpoint", "EditBreakpoint", "RunToCursor", "StepInto", "StepOut",
        "StepOver", "Pause", "Stop", "ActivateDebugToolWindow", "EvaluateExpression",
        "Run", "RunClass", "ChooseRunConfiguration", "copilot.chat.show",
        "copilot.chat.inline", "copilot.openStatus", "copilot.settings",
        "InsertInlineCompletionAction", "InsertInlineCompletionWordAction",
        "InsertInlineCompletionLineAction", "CallInlineCompletionAction",
        "NextInlineCompletionSuggestionAction", "PrevInlineCompletionSuggestionAction",
        "ToggleZenMode", "MoveLineDown", "MoveLineUp",
    ]
}

public struct CommandSpec: Equatable {
    public var id: String
    public var title: String
    public var category: String
    public var stub: Bool
}

public func ideavimCommandSpecs() -> [CommandSpec] {
    var specs: [CommandSpec] = []
    func push(_ id: String, _ title: String, _ cat: String, _ stub: Bool) {
        if !specs.contains(where: { $0.id == id }) {
            specs.append(CommandSpec(id: id, title: title, category: cat, stub: stub))
        }
    }
    for action in knownActions() {
        if let info = actionToCommand(action) {
            push(info.commandID, info.title, info.category, info.stub)
        }
    }
    for (id, title, cat) in [
        ("buffer.alternate", "Alternate Buffer", "buffer"),
        ("buffer.close", "Close Buffer", "buffer"),
        ("buffer.previousTab", "Previous Tab", "buffer"),
        ("buffer.nextTab", "Next Tab", "buffer"),
        ("buffer.firstTab", "First Tab", "buffer"),
        ("buffer.lastTab", "Last Tab", "buffer"),
        ("window.focusLeft", "Focus Split Left", "window"),
        ("window.focusDown", "Focus Split Below", "window"),
        ("window.focusUp", "Focus Split Above", "window"),
        ("window.focusRight", "Focus Split Right", "window"),
        ("window.close", "Close Split", "window"),
        ("window.cycleFocus", "Focus Next Split", "window"),
        ("window.focusPrevious", "Focus Previous Split", "window"),
        ("window.closeOthers", "Close Other Splits", "window"),
        ("window.equalizeSizes", "Equalize Split Sizes", "window"),
        ("vim.commandHistory", "Command History", "vim"),
        ("vim.searchHistory", "Search History", "vim"),
        ("vim.showRegisters", "Show Registers", "vim"),
        ("vim.showJumps", "Show Jumps", "vim"),
        ("vim.showMarks", "Show Marks", "vim"),
        ("vim.listMappings", "List Mappings", "vim"),
        ("vim.listLeaderMappings", "List Leader Mappings", "vim"),
        ("vim.clearSearchHighlight", "Clear Search Highlight", "vim"),
        ("editor.toggleLineNumbers", "Toggle Line Numbers", "editor"),
        ("editor.toggleRelativeLineNumbers", "Toggle Relative Line Numbers", "editor"),
        ("editor.toggleWrap", "Toggle Wrap", "editor"),
    ] {
        push(id, title, cat, false)
    }
    return specs
}
