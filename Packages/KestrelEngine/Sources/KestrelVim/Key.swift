// Port of core/crates/vim/src/lib.rs (Mode/transition) and the key
// notation half of core/crates/vim/src/state.rs.
import Foundation
import KestrelEditor

public enum Mode: String, Equatable, Sendable {
    case normal
    case insert
    case visual
    case visualLine = "visual_line"
    case visualBlock = "visual_block"
    /// Select mode (`gh`): like Visual, but typing replaces the selection.
    case select
    case selectLine = "select_line"
    case selectBlock = "select_block"
    case replace

    public static let all: [Mode] = [
        .normal, .insert, .visual, .visualLine, .visualBlock,
        .select, .selectLine, .selectBlock, .replace,
    ]

    public var asInt32: Int32 {
        switch self {
        case .normal: return 0
        case .insert: return 1
        case .visual: return 2
        case .visualLine: return 3
        case .visualBlock: return 4
        case .select: return 5
        case .selectLine: return 6
        case .selectBlock: return 7
        case .replace: return 8
        }
    }

    public init?(code: Int32) {
        switch code {
        case 0: self = .normal
        case 1: self = .insert
        case 2: self = .visual
        case 3: self = .visualLine
        case 4: self = .visualBlock
        case 5: self = .select
        case 6: self = .selectLine
        case 7: self = .selectBlock
        case 8: self = .replace
        default: return nil
        }
    }
}

/// Mode transition for a single key (scaffold, from lib.rs).
public func transition(mode: Mode, key: String) -> Mode {
    switch (mode, key) {
    case (.normal, "i"), (.normal, "a"), (.normal, "o"), (.normal, "O"),
         (.normal, "I"), (.normal, "A"):
        return .insert
    case (.normal, "v"): return .visual
    case (.normal, "V"): return .visualLine
    case (.normal, "<C-V>"): return .visualBlock
    case (.visual, "<C-V>"): return .visualBlock
    case (.visualBlock, "<C-V>"): return .visual
    case (.normal, "R"): return .replace
    case (.visual, "<C-G>"): return .select
    case (.visualLine, "<C-G>"): return .selectLine
    case (.visualBlock, "<C-G>"): return .selectBlock
    case (.select, "<C-G>"): return .visual
    case (.selectLine, "<C-G>"): return .visualLine
    case (.selectBlock, "<C-G>"): return .visualBlock
    case (_, "escape"): return .normal
    default: return mode
    }
}

/// One key fed to VimState.
public enum Key: Equatable, Hashable, Sendable {
    case char(Unicode.Scalar)
    case esc
    case enter
    case ctrl(Unicode.Scalar)
    case backspace
    case tab
    case alt(Unicode.Scalar)
    case left
    case right
    case up
    case down
    case home
    case end

    /// The notation string for this key (`<Esc>`, `a`, ...).
    public var notation: String {
        switch self {
        case .char(let c):
            return String(String.UnicodeScalarView([c]))
        case .esc: return "<Esc>"
        case .enter: return "<CR>"
        case .ctrl(let c):
            let up = String(String.UnicodeScalarView([c])).uppercased()
            return "<C-\(up)>"
        case .backspace: return "<BS>"
        case .tab: return "<Tab>"
        case .alt(let c):
            return "<A-\(String(String.UnicodeScalarView([c])).lowercased())>"
        case .left: return "<Left>"
        case .right: return "<Right>"
        case .up: return "<Up>"
        case .down: return "<Down>"
        case .home: return "<Home>"
        case .end: return "<End>"
        }
    }
}

/// Parses a key notation string (`"dw"`, `"<C-V>jld"`, `"/pat<CR>"`)
/// into keys. Unknown `<...>` sequences are fed as their literal
/// characters.
public func parseKeys(_ notation: String) -> [Key] {
    var out: [Key] = []
    let scalars = Array(notation.unicodeScalars)
    var i = 0
    while i < scalars.count {
        let c = scalars[i]
        i += 1
        if c != "<" {
            out.append(.char(c))
            continue
        }
        var inner: [Unicode.Scalar] = []
        var closed = false
        while i < scalars.count {
            let x = scalars[i]
            i += 1
            if x == ">" {
                closed = true
                break
            }
            inner.append(x)
        }
        if !closed {
            out.append(.char("<"))
            for s in inner { out.append(.char(s)) }
            break
        }
        let innerStr = String(String.UnicodeScalarView(inner))
        if innerStr.lowercased() == "nop" {
            continue
        }
        if let k = parseAngle(innerStr) {
            out.append(k)
        } else {
            out.append(.char("<"))
            for s in inner { out.append(.char(s)) }
            out.append(.char(">"))
        }
    }
    return out
}

internal func parseAngle(_ inner: String) -> Key? {
    let lower = inner.lowercased()
    switch lower {
    case "esc", "escape": return .esc
    case "cr", "enter", "return": return .enter
    case "bs", "backspace": return .backspace
    case "tab": return .tab
    case "left": return .left
    case "right": return .right
    case "up": return .up
    case "down": return .down
    case "home": return .home
    case "end": return .end
    case "space": return .char(" ")
    case "lt": return .char("<")
    case "bar": return .char("|")
    default:
        let chars = Array(lower.unicodeScalars)
        if chars.count == 3, chars[1] == "-" {
            if chars[0] == "c" { return .ctrl(chars[2]) }
            if chars[0] == "a" || chars[0] == "m" { return .alt(chars[2]) }
        }
        return nil
    }
}

// `FoldAction` comes from the editor's pure fold model.
public typealias VimFoldAction = FoldAction

/// Side effects the shell must perform (file ops) or display (messages).
public enum VimEffect: Equatable, Sendable {
    case write(path: String?, range: ClosedRange<Int>?)
    case quit
    case writeQuit(onlyIfModified: Bool, force: Bool, path: String?, range: ClosedRange<Int>?)
    case edit(path: String?, force: Bool)
    case openFile(path: String, raw: String)
    case openUrl(url: String)
    case bufferDelete(range: AddressRange?, name: String?, force: Bool)
    case bufferSwitch(range: AddressRange?, name: String?, force: Bool)
    case message(String)
    case command(String)
    case unconsumedKey(Key)
    case yankHighlight(ranges: [Range<Int>])
    case fold(action: FoldAction, line: Int, count: Int?)
}

/// A non-fatal config load problem.
public struct Diagnostic: Equatable, Sendable {
    public var line: Int
    public var message: String
    public init(line: Int, message: String) {
        self.line = line
        self.message = message
    }
}
