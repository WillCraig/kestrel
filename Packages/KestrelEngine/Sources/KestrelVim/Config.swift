// Port of core/crates/vim/src/config.rs and whichkey.rs.
import Foundation

public enum VimValue: Equatable, Sendable {
    case string(String)
    case int(Int)
    case bool(Bool)

    public func asString() -> String {
        switch self {
        case .string(let s): return s
        case .int(let n): return String(n)
        case .bool(let b): return b ? "1" : "0"
        }
    }

    public var truthy: Bool {
        switch self {
        case .string(let s): return !s.isEmpty && s != "0"
        case .int(let n): return n != 0
        case .bool(let b): return b
        }
    }
}

public struct Autocmd: Equatable, Sendable {
    public var group: String?
    public var event: String
    public var pattern: String
    public var command: String
}

public struct WhichKeyEntry: Equatable, Sendable {
    public var name: String
    public var keysDisplay: String
    public var keys: [Key]
    public var description: String
    public var hidden: Bool
    public var isGroup: Bool
}

public struct WhichKeyModel: Equatable, Sendable {
    public var entries: [WhichKeyEntry] = []
    public var defaultDelayMs: UInt64 = 200
    public var processUnknownMappings = true
    public var showVimActions = true
    public var sortOrder = "by_key_prefix_first"

    public init() {}

    public static func fromGlobals(_ globals: [String: VimValue], _ leaderKeys: [Key]) -> WhichKeyModel {
        var leader = leaderKeys.map { k -> String in
            switch k {
            case .char(let c): return String(Character(c))
            default: return k.notation
            }
        }.joined()
        if leader.isEmpty { leader = "\\" }
        var entries: [WhichKeyEntry] = []
        for (name, value) in globals {
            guard name.hasPrefix("WhichKeyDesc_") else { continue }
            let descKey = String(name.dropFirst("WhichKeyDesc_".count))
            let text = value.asString()
            let keysDisplay: String
            let description: String
            if let sp = text.firstIndex(of: " ") {
                keysDisplay = String(text[..<sp]).trimmingCharacters(in: .whitespaces)
                description = String(text[text.index(after: sp)...]).trimmingCharacters(in: .whitespaces)
            } else {
                keysDisplay = text.trimmingCharacters(in: .whitespaces)
                description = ""
            }
            let keys = (try? tokenizeLhs(keysDisplay, leader, "\\")) ?? keysDisplay.unicodeScalars.map { .char($0) }
            entries.append(WhichKeyEntry(name: descKey, keysDisplay: keysDisplay, keys: keys,
                                         description: description,
                                         hidden: description.isEmpty, isGroup: false))
        }
        for i in entries.indices {
            let ki = entries[i].keys
            entries[i].isGroup = entries.enumerated().contains { j, e in
                j != i && e.keys.count > ki.count && Array(e.keys.prefix(ki.count)) == ki
            }
        }
        entries.sort { $0.name < $1.name }
        var model = WhichKeyModel()
        model.entries = entries
        if let v = globals["WhichKey_DefaultDelay"], let n = whichKeyValueAsU64(v) {
            model.defaultDelayMs = n
        }
        if let v = globals["WhichKey_ProcessUnknownMappings"] {
            model.processUnknownMappings = whichKeyTruthyString(v.asString())
        }
        if let v = globals["WhichKey_ShowVimActions"] {
            model.showVimActions = whichKeyTruthyString(v.asString())
        }
        if let v = globals["WhichKey_SortOrder"] {
            model.sortOrder = v.asString()
        }
        return model
    }

    public func hasDescription(_ keys: [Key]) -> Bool {
        entries.contains { $0.keys == keys }
    }

    public func describe(_ keys: [Key]) -> WhichKeyEntry? {
        entries.first { $0.keys == keys }
    }

    public func hiddenKeys() -> [[Key]] {
        entries.filter { $0.hidden }.map { $0.keys }
    }

    public func pending(_ prefix: [Key]) -> [WhichKeyEntry] {
        var out = entries.filter { !$0.hidden && $0.keys.count == prefix.count + 1 && Array($0.keys.prefix(prefix.count)) == prefix }
        if sortOrder == "by_key_prefix_first" {
            out.sort { a, b in
                if a.isGroup != b.isGroup { return a.isGroup }
                return MappingTable.notation(a.keys) < MappingTable.notation(b.keys)
            }
        } else {
            out.sort { MappingTable.notation($0.keys) < MappingTable.notation($1.keys) }
        }
        return out
    }

    public func pendingLeader(_ prefix: [Key]) -> [WhichKeyEntry] { pending(prefix) }
}

func whichKeyValueAsU64(_ v: VimValue) -> UInt64? {
    switch v {
    case .int(let n) where n >= 0: return UInt64(n)
    case .int: return nil
    case .string(let s): return UInt64(s.trimmingCharacters(in: .whitespaces))
    case .bool(let b): return b ? 1 : 0
    }
}

func whichKeyTruthyString(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespaces)
    return !(t.isEmpty || t == "0" || t.lowercased() == "false")
}

public struct VimConfig: Equatable {
    public var options: VimOptions
    public var mappings: MappingTable
    public var globals: [String: VimValue]
    public var whichKey: WhichKeyModel
    public var autocmds: [Autocmd]
    public var handlers: [String]
    public var diagnostics: [Diagnostic]
    public var insertTimeout: Bool?
    public var normalTimeout: Bool?

    public static func load(_ text: String) -> VimConfig {
        let loader = ConfigLoader()
        for (idx, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            loader.line(idx + 1, String(rawLine))
        }
        var table = MappingTable()
        table.setLeader((try? tokenizeLhs(loader.leader, "\\", "\\")) ?? [])
        table.setLocalleader((try? tokenizeLhs(loader.localleader, "\\", "\\")) ?? [])
        for mapping in loader.mappings {
            table.insert(mapping)
        }
        let whichKey = WhichKeyModel.fromGlobals(loader.globals, table.leader)
        return VimConfig(options: loader.options, mappings: table, globals: loader.globals,
                         whichKey: whichKey, autocmds: loader.autocmds,
                         handlers: loader.handlers, diagnostics: loader.diagnostics,
                         insertTimeout: loader.insertTimeout, normalTimeout: loader.normalTimeout)
    }

    public static func shipped() -> VimConfig {
        load(shippedIdeavimrc())
    }
}

func shippedIdeavimrc() -> String {
    let bundle = Bundle.module
    if let url = bundle.url(forResource: "ideavimrc", withExtension: nil, subdirectory: "Resources")
        ?? bundle.url(forResource: "ideavimrc", withExtension: nil),
       let data = try? Data(contentsOf: url),
       let text = String(data: data, encoding: .utf8) {
        return text
    }
    return ""
}

private struct IfFrame {
    var parentActive: Bool
    var taken: Bool
    var active: Bool
}

private struct TryFrame {
    var caught = false
    var inCatch = false
}

private final class ConfigLoader {
    var options = VimOptions()
    var mappings: [Mapping] = []
    var globals: [String: VimValue] = [:]
    var autocmds: [Autocmd] = []
    var handlers: [String] = []
    var diagnostics: [Diagnostic] = []
    var leader = "\\"
    var localleader = "\\"
    var ifStack: [IfFrame] = []
    var tryStack: [TryFrame] = []
    var group: String?
    var insertTimeout: Bool?
    var normalTimeout: Bool?

    func active() -> Bool {
        if let t = tryStack.last {
            if t.inCatch {
                if !t.caught { return false }
            } else if t.caught {
                return false
            }
        }
        return ifStack.last?.active ?? true
    }

    func diag(_ line: Int, _ message: String) {
        diagnostics.append(Diagnostic(line: line, message: message))
    }

    func fail(_ line: Int, _ message: String) {
        if let idx = tryStack.indices.last, !tryStack[idx].inCatch {
            tryStack[idx].caught = true
            return
        }
        diag(line, message)
    }

    func line(_ lineno: Int, _ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.hasPrefix("\"") { return }
        let keyword = trimmed.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        switch keyword {
        case "if":
            let parent = active()
            let condText = stripTrailingComment(String(trimmed.dropFirst(2))).trimmingCharacters(in: .whitespaces)
            let holds = parent && evalCondition(condText)
            ifStack.append(IfFrame(parentActive: parent, taken: holds, active: holds))
            return
        case "else":
            if !ifStack.isEmpty {
                let i = ifStack.count - 1
                ifStack[i].active = ifStack[i].parentActive && !ifStack[i].taken
                ifStack[i].taken = true
            } else {
                diag(lineno, "else without if")
            }
            return
        case "elseif", "elif":
            diag(lineno, "unsupported statement: elseif")
            if !ifStack.isEmpty {
                ifStack[ifStack.count - 1].active = false
                ifStack[ifStack.count - 1].taken = true
            }
            return
        case "endif":
            if ifStack.popLast() == nil { diag(lineno, "endif without if") }
            return
        case "try":
            tryStack.append(TryFrame())
            return
        case "catch":
            if !tryStack.isEmpty {
                tryStack[tryStack.count - 1].inCatch = true
            } else {
                diag(lineno, "catch without try")
            }
            return
        case "endtry":
            if tryStack.popLast() == nil { diag(lineno, "endtry without try") }
            return
        case "augroup":
            let name = trimmed.split(whereSeparator: { $0.isWhitespace }).dropFirst().first.map(String.init) ?? ""
            if name.uppercased() == "END" || name.isEmpty {
                group = nil
            } else {
                group = name
            }
            return
        case "autocmd!", "autocmd", "au!", "au":
            if active() { handleAutocmd(lineno, trimmed, keyword.hasSuffix("!")) }
            return
        default:
            break
        }
        if !active() { return }
        switch keyword {
        case "let":
            handleLet(lineno, trimmed)
        case "set", "setlocal", "setglobal":
            let rest = stripTrailingComment(String(trimmed.dropFirst(keyword.count))).trimmingCharacters(in: .whitespaces)
            for token in rest.split(whereSeparator: { $0.isWhitespace }) {
                do {
                    try options.applyToken(String(token))
                } catch {
                    fail(lineno, (error as? VimError)?.message ?? "\(error)")
                    break
                }
            }
        case "sethandler":
            let rest = stripTrailingComment(String(trimmed.dropFirst(keyword.count))).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty {
                diag(lineno, "sethandler requires a key")
            } else {
                handlers.append(rest)
            }
        default:
            if isMapCommand(keyword) {
                handleMap(lineno, keyword, trimmed)
            } else if isUnmapCommand(keyword) {
                handleUnmap(lineno, keyword, trimmed)
            } else {
                diag(lineno, "unsupported statement: \(keyword)")
            }
        }
    }

    func evalCondition(_ textIn: String) -> Bool {
        let text = textIn.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("!") {
            return !evalCondition(String(text.dropFirst()).trimmingCharacters(in: .whitespaces))
        }
        if text.hasPrefix("exists(") && text.hasSuffix(")") {
            let inner = String(text.dropFirst("exists(".count).dropLast()).trimmingCharacters(in: .whitespaces)
            let arg = inner.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            if arg.hasPrefix("&") { return isKnownOption(String(arg.dropFirst())) }
            if arg.hasPrefix("g:") { return globals[String(arg.dropFirst(2))] != nil }
            return globals[arg] != nil
        }
        if text.hasPrefix("g:") {
            return globals[String(text.dropFirst(2))]?.truthy ?? false
        }
        if let n = Int(text) { return n != 0 }
        if let v = globals[text] { return v.truthy }
        if (text.hasPrefix("\"") && text.hasSuffix("\"")) || (text.hasPrefix("'") && text.hasSuffix("'")) {
            return text.count > 2
        }
        return false
    }

    func handleAutocmd(_ lineno: Int, _ line: String, _ cleared: Bool) {
        if cleared {
            let g = group
            autocmds.removeAll { $0.group == g }
            return
        }
        let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if tokens.count < 4 {
            diag(lineno, "autocmd requires event, pattern and command")
            return
        }
        let event = tokens[1]
        let pattern = tokens[2]
        let command = tokens[3...].joined(separator: " ")
        if let on = parseTimeoutCommand(command) {
            if event == "InsertEnter" { insertTimeout = on }
            if event == "InsertLeave" { normalTimeout = on }
        }
        autocmds.append(Autocmd(group: group, event: event, pattern: pattern, command: command))
    }

    func handleLet(_ lineno: Int, _ line: String) {
        let rest = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        guard let eq = rest.firstIndex(of: "=") else {
            diag(lineno, "malformed let: \(line.trimmingCharacters(in: .whitespaces))")
            return
        }
        let lhs = String(rest[..<eq]).trimmingCharacters(in: .whitespaces)
        let rhs = String(rest[rest.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        let value = parseLetValue(rhs)
        if lhs == "mapleader" {
            if case .string(let s) = value { leader = s }
            globals["mapleader"] = value
        } else if lhs == "maplocalleader" {
            if case .string(let s) = value { localleader = s }
            globals["maplocalleader"] = value
        } else {
            let key = lhs.hasPrefix("g:") ? String(lhs.dropFirst(2)) : lhs
            globals[key] = value
        }
    }

    func handleMap(_ lineno: Int, _ keyword: String, _ line: String) {
        let recursive = !keyword.contains("nore")
        let prefix = String(keyword.prefix { $0.isLetter })
        let scopes = scopesForPrefix(prefix)
        var rest = String(line.dropFirst(keyword.count)).trimmingCharacters(in: .whitespaces)
        var isExpr = false
        while let token = rest.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) {
            let lower = token.lowercased()
            if lower == "<expr>" {
                isExpr = true
            } else if ["<silent>", "<buffer>", "<nowait>", "<unique>", "<special>", "<script>"].contains(lower) {
                // flags
            } else {
                break
            }
            rest = String(rest.dropFirst(token.count)).trimmingCharacters(in: .whitespaces)
        }
        guard let lhsText = rest.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) else {
            diag(lineno, "mapping requires a left-hand side")
            return
        }
        let rhsRaw = String(rest.dropFirst(lhsText.count)).trimmingCharacters(in: .whitespaces)
        if rhsRaw.isEmpty {
            diag(lineno, "mapping requires a right-hand side")
            return
        }
        let lhs: [Key]
        do {
            lhs = try tokenizeLhs(lhsText, leader, localleader)
        } catch {
            diag(lineno, (error as? VimError)?.message ?? "\(error)")
            return
        }
        if lhs.isEmpty {
            diag(lineno, "mapping has an empty left-hand side")
            return
        }
        var rhsTokens: [RhsToken] = []
        var expr: ExprSpec?
        if isExpr {
            do {
                expr = try ExprSpec.parse(rhsRaw, leader, localleader)
            } catch {
                diag(lineno, (error as? VimError)?.message ?? "\(error)")
                do {
                    rhsTokens = try tokenizeRhs(rhsRaw, leader, localleader)
                } catch {
                    diag(lineno, (error as? VimError)?.message ?? "\(error)")
                    return
                }
            }
        } else {
            do {
                rhsTokens = try tokenizeRhs(rhsRaw, leader, localleader)
            } catch {
                diag(lineno, (error as? VimError)?.message ?? "\(error)")
                return
            }
        }
        if !recursive && rhsTokens.contains(where: { if case .action = $0 { return true }; return false }) {
            diag(lineno, "<Action> mappings require a recursive map (nmap/xmap/…), not noremap")
        }
        var kept: [Mapping] = []
        for var m in mappings {
            if m.lhs == lhs && (m.scopes & scopes) != 0 {
                m.scopes &= ~scopes
                if m.scopes != 0 { kept.append(m) }
            } else {
                kept.append(m)
            }
        }
        kept.append(Mapping(scopes: scopes, lhs: lhs, lhsDisplay: lhsText, rhs: rhsTokens,
                            expr: expr, recursive: recursive, line: lineno))
        mappings = kept
    }

    func handleUnmap(_ lineno: Int, _ keyword: String, _ line: String) {
        let prefix = String(keyword.prefix { $0.isLetter })
        let scopes = scopesForPrefix(prefix)
        let rest = String(line.dropFirst(keyword.count)).trimmingCharacters(in: .whitespaces)
        guard let lhsText = rest.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) else {
            diag(lineno, "unmap requires a left-hand side")
            return
        }
        do {
            let lhs = try tokenizeLhs(lhsText, leader, localleader)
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
        } catch {
            diag(lineno, (error as? VimError)?.message ?? "\(error)")
        }
    }
}

func parseTimeoutCommand(_ command: String) -> Bool? {
    let tokens = command.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    if tokens.count == 2 && tokens[0] == "set" {
        if tokens[1] == "timeout" { return true }
        if tokens[1] == "notimeout" { return false }
    }
    return nil
}

func scopesForPrefix(_ prefix: String) -> UInt8 {
    var base = prefix
    if base.hasSuffix("noremap") {
        base = String(base.dropLast("noremap".count))
    } else if base.hasSuffix("map") {
        base = String(base.dropLast("map".count))
    }
    switch base {
    case "": return SCOPE_NORMAL | SCOPE_VISUAL | SCOPE_SELECT | SCOPE_OPERATOR
    case "n": return SCOPE_NORMAL
    case "x": return SCOPE_VISUAL
    case "o": return SCOPE_OPERATOR
    case "i": return SCOPE_INSERT
    case "s": return SCOPE_SELECT
    case "v": return SCOPE_VISUAL | SCOPE_SELECT
    case "c": return SCOPE_CMDLINE
    default: return SCOPE_NORMAL | SCOPE_INSERT
    }
}

func isMapCommand(_ keyword: String) -> Bool {
    ["map", "nmap", "vmap", "xmap", "smap", "omap", "imap", "cmap",
     "noremap", "nnoremap", "vnoremap", "xnoremap", "snoremap", "onoremap",
     "inoremap", "cnoremap"].contains(keyword)
}

func isUnmapCommand(_ keyword: String) -> Bool {
    ["unmap", "nunmap", "vunmap", "xunmap", "sunmap", "ounmap", "iunmap", "cunmap"].contains(keyword)
}

public func stripTrailingComment(_ text: String) -> String {
    let chars = Array(text)
    var inSingle = false
    var inDouble = false
    var prevChar: Character?
    var prevNonSpace: Character?
    for (i, c) in chars.enumerated() {
        if inDouble {
            if c == "\"" && prevChar != "\\" {
                inDouble = false
                prevNonSpace = "\""
            }
            prevChar = c
            continue
        }
        if c == "'" {
            inSingle.toggle()
            prevNonSpace = "'"
        } else if c == "\"" && !inSingle {
            let prevIsSpace = prevChar?.isWhitespace ?? false
            if prevIsSpace && prevNonSpace != "=" {
                return String(chars[..<i]).trimmingCharacters(in: .whitespaces)
            }
            inDouble = true
            prevNonSpace = "\""
        } else if !c.isWhitespace {
            prevNonSpace = c
        }
        prevChar = c
    }
    return text
}

func parseLetValue(_ textIn: String) -> VimValue {
    let text = stripTrailingComment(textIn).trimmingCharacters(in: .whitespaces)
    if text == "v:true" || text == "true" { return .bool(true) }
    if text == "v:false" || text == "false" { return .bool(false) }
    if text.hasPrefix("\"") {
        let rest = Array(text.dropFirst())
        var out = ""
        var prevBackslash = false
        for c in rest {
            if c == "\"" && !prevBackslash { return .string(unescapeDouble(out)) }
            out.append(c)
            prevBackslash = c == "\\" && !prevBackslash
        }
        return .string(unescapeDouble(out))
    }
    if text.hasPrefix("'") {
        let rest = String(text.dropFirst())
        if let end = rest.firstIndex(of: "'") {
            return .string(String(rest[..<end]).replacingOccurrences(of: "''", with: "'"))
        }
        return .string(rest)
    }
    if let n = Int(text) { return .int(n) }
    return .string(text)
}
