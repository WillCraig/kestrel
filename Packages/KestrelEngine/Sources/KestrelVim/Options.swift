// Port of core/crates/vim/src/options.rs.
import Foundation
import KestrelEditor

public struct VimOptions: Equatable, Sendable {
    public var number = false
    public var relativenumber = false
    public var wrap = true
    public var scrolloff = 0
    public var sidescrolloff = 0
    public var incsearch = false
    public var hlsearch = false
    public var ignorecase = false
    public var smartcase = false
    public var wrapscan = true
    public var showmode = true
    public var showcmd = true
    public var timeout = true
    public var timeoutlen: UInt64 = 1000
    public var unnamedplus = false
    public var ideaput = false
    public var ideajoin = false
    public var idearefactormode = ""
    public var commentary = false
    public var surround = false
    public var miniAI = false
    public var argtextobj = false
    public var nerdtree = false
    public var sneak = false
    public var easymotion = false
    public var whichKey = false
    public var highlightedyank = false
    public var shiftwidth = 8
    public var shiftwidthExplicit = false
    public var tabstop = 8
    public var foldenable = true
    public var foldlevel: Int32 = 99

    public init() {}

    public func searchOptions() -> SearchOptions {
        SearchOptions(ignorecase: ignorecase, smartcase: smartcase, wrapscan: wrapscan,
                      hlsearch: hlsearch, incsearch: incsearch)
    }

    public func boolValue(_ name: String) -> Bool? {
        switch canonicalOption(name) {
        case "number": return number
        case "relativenumber": return relativenumber
        case "wrap": return wrap
        case "incsearch": return incsearch
        case "hlsearch": return hlsearch
        case "ignorecase": return ignorecase
        case "smartcase": return smartcase
        case "wrapscan": return wrapscan
        case "showmode": return showmode
        case "showcmd": return showcmd
        case "timeout": return timeout
        case "unnamedplus": return unnamedplus
        case "ideaput": return ideaput
        case "ideajoin": return ideajoin
        case "commentary": return commentary
        case "surround": return surround
        case "mini-ai": return miniAI
        case "argtextobj": return argtextobj
        case "nerdtree": return nerdtree
        case "sneak": return sneak
        case "easymotion": return easymotion
        case "which-key": return whichKey
        case "highlightedyank": return highlightedyank
        case "foldenable": return foldenable
        default: return nil
        }
    }

    func clipboardValue() -> String {
        var flags: [String] = []
        if unnamedplus { flags.append("unnamedplus") }
        if ideaput { flags.append("ideaput") }
        return flags.joined(separator: ",")
    }

    func describe(_ canon: String) -> String? {
        if let on = boolValue(canon) {
            return on ? canon : "no\(canon)"
        }
        switch canon {
        case "scrolloff": return "scrolloff=\(scrolloff)"
        case "sidescrolloff": return "sidescrolloff=\(sidescrolloff)"
        case "timeoutlen": return "timeoutlen=\(timeoutlen)"
        case "shiftwidth": return "shiftwidth=\(shiftwidth)"
        case "tabstop": return "tabstop=\(tabstop)"
        case "clipboard": return "clipboard=\(clipboardValue())"
        case "idearefactormode": return "idearefactormode=\(idearefactormode)"
        case "foldlevel": return "foldlevel=\(foldlevel)"
        default: return nil
        }
    }

    public func queryToken(_ token: String) throws -> String {
        let trimmed = token.trimmingCharacters(in: .whitespaces)
        let name = trimmed.hasSuffix("?") ? String(trimmed.dropLast()) : trimmed
        if name.hasPrefix("no"), let line = describe(canonicalOption(String(name.dropFirst(2)))) {
            return line
        }
        if let line = describe(canonicalOption(name)) { return line }
        throw VimError.message("E518: Unknown option: \(name)")
    }

    public func listLines() -> [String] {
        let bools = ["number", "relativenumber", "wrap", "incsearch", "hlsearch",
                     "ignorecase", "smartcase", "wrapscan", "showmode", "showcmd",
                     "timeout", "ideajoin", "commentary", "surround", "mini-ai",
                     "argtextobj", "nerdtree", "sneak", "which-key",
                     "highlightedyank", "foldenable"]
        let values = ["scrolloff", "sidescrolloff", "timeoutlen", "shiftwidth",
                      "tabstop", "clipboard", "idearefactormode", "foldlevel"]
        var lines: [(String, String)] = []
        for canon in bools + values {
            if let line = describe(canon) { lines.append((canon, line)) }
        }
        lines.sort { $0.0 < $1.0 }
        return lines.map { $0.1 }
    }

    public func describeAll() -> String {
        listLines().joined(separator: "\n")
    }

    public mutating func applyToken(_ token: String) throws {
        let token = token.trimmingCharacters(in: .whitespaces)
        if token.isEmpty { return }
        if token.hasSuffix("!") {
            let name = String(token.dropLast())
            let canon = canonicalOption(name)
            guard let current = boolValue(canon) else {
                throw VimError.message("E518: Unknown option: \(name)")
            }
            try setBool(canon, !current)
            return
        }
        for op in ["+=", "-=", "="] {
            if let r = token.range(of: op) {
                let name = String(token[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                let value = String(token[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                try applyAssignment(name, op, value)
                return
            }
        }
        if token.hasPrefix("no") {
            let rest = String(token.dropFirst(2))
            if boolValue(rest) != nil {
                try setBool(canonicalOption(rest), false)
                return
            }
        }
        let canon = canonicalOption(token)
        if boolValue(canon) != nil {
            try setBool(canon, true)
            return
        }
        if isKnownOption(token) {
            throw VimError.message("Option requires a value: \(token)")
        }
        throw VimError.message("E518: Unknown option: \(token)")
    }

    mutating func applyAssignment(_ name: String, _ op: String, _ value: String) throws {
        let canon = canonicalOption(name)
        func num() throws -> Int {
            guard let n = Int(value) else {
                throw VimError.message("Invalid number for option \(name): \(value)")
            }
            return n
        }
        switch canon {
        case "scrolloff": scrolloff = try num()
        case "sidescrolloff": sidescrolloff = try num()
        case "timeoutlen":
            guard let n = UInt64(value) else {
                throw VimError.message("Invalid number for option \(name): \(value)")
            }
            timeoutlen = n
        case "shiftwidth":
            shiftwidth = max(1, try num())
            shiftwidthExplicit = true
        case "tabstop":
            tabstop = max(1, try num())
        case "foldlevel":
            guard let n = Int32(value) else {
                throw VimError.message("Invalid number for option \(name): \(value)")
            }
            foldlevel = min(max(0, n), 99)
        case "clipboard":
            applyClipboard(op, value)
        case "idearefactormode":
            idearefactormode = value
        default:
            if boolValue(canon) != nil {
                throw VimError.message("Boolean option requires no value: \(name)")
            }
            throw VimError.message("E518: Unknown option: \(name)")
        }
    }

    mutating func applyClipboard(_ op: String, _ value: String) {
        if op == "=" {
            unnamedplus = false
            ideaput = false
        }
        for item in value.split(separator: ",") {
            let s = item.trimmingCharacters(in: .whitespaces)
            switch s {
            case "unnamedplus": unnamedplus = op != "-="
            case "ideaput": ideaput = op != "-="
            default: break
            }
        }
    }

    mutating func setBool(_ canon: String, _ on: Bool) throws {
        switch canon {
        case "number": number = on
        case "relativenumber": relativenumber = on
        case "wrap": wrap = on
        case "incsearch": incsearch = on
        case "hlsearch": hlsearch = on
        case "ignorecase": ignorecase = on
        case "smartcase": smartcase = on
        case "wrapscan": wrapscan = on
        case "showmode": showmode = on
        case "showcmd": showcmd = on
        case "timeout": timeout = on
        case "unnamedplus": unnamedplus = on
        case "ideaput": ideaput = on
        case "ideajoin": ideajoin = on
        case "commentary": commentary = on
        case "surround": surround = on
        case "mini-ai": miniAI = on
        case "argtextobj": argtextobj = on
        case "nerdtree": nerdtree = on
        case "sneak": sneak = on
        case "easymotion": easymotion = on
        case "which-key": whichKey = on
        case "highlightedyank": highlightedyank = on
        case "foldenable": foldenable = on
        default: throw VimError.message("E518: Unknown option: \(canon)")
        }
    }
}

public enum VimError: Error, Equatable, Sendable {
    case message(String)
    public var message: String {
        switch self {
        case .message(let m): return m
        }
    }
}

public func canonicalOption(_ name: String) -> String {
    switch name {
    case "nu": return "number"
    case "rnu": return "relativenumber"
    case "so": return "scrolloff"
    case "siso": return "sidescrolloff"
    case "is": return "incsearch"
    case "hls": return "hlsearch"
    case "ic": return "ignorecase"
    case "scs": return "smartcase"
    case "ws": return "wrapscan"
    case "smd": return "showmode"
    case "sc": return "showcmd"
    case "to": return "timeout"
    case "ttm": return "timeoutlen"
    case "sw": return "shiftwidth"
    case "ts": return "tabstop"
    case "fen": return "foldenable"
    case "fdl": return "foldlevel"
    case "nrformats", "complete": return ""
    case "NERDTree": return "nerdtree"
    default: return name
    }
}

public func isBoolOption(_ name: String) -> Bool {
    VimOptions().boolValue(name) != nil
}

public func isKnownOption(_ name: String) -> Bool {
    if isBoolOption(name) { return true }
    switch canonicalOption(name) {
    case "scrolloff", "sidescrolloff", "timeoutlen", "clipboard",
         "idearefactormode", "shiftwidth", "tabstop", "foldlevel":
        return true
    default:
        return false
    }
}
