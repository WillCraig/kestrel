import Foundation

/// Severity of an editor diagnostic, mirroring the levels language
/// servers report (LSP `DiagnosticSeverity`). The spoken names are
/// what VoiceOver reads in the Diagnostics rotor and announcements,
/// so they are short nouns ("Error", "Warning"), not symbols or
/// colours — severity is never carried by colour alone here.
public enum EditorDiagnosticSeverity: String, CaseIterable, Equatable {
    case error
    case warning
    case information
    case hint

    /// Spoken name used in rotor items and announcements.
    public var spokenName: String {
        switch self {
        case .error: return "Error"
        case .warning: return "Warning"
        case .information: return "Information"
        case .hint: return "Hint"
        }
    }
}

/// One problem reported for a document: a language-server diagnostic
/// once the core's LSP bridge feeds the app shell, or any future
/// engine source. The shell does not invent diagnostics of its own —
/// it only stores, reads out and announces the ones it is given, so
/// this type is the whole contract a future bridge needs to fill.
///
/// `charRange` is a `Character` (grapheme) range into the document
/// text, the same unit the editor view's caret and selection use.
public struct EditorDiagnostic: Equatable {
    public var severity: EditorDiagnosticSeverity
    public var message: String
    public var charRange: Range<Int>
    /// Originating tool (e.g. a compiler or linter name), when known.
    public var source: String?

    public init(
        severity: EditorDiagnosticSeverity,
        message: String,
        charRange: Range<Int>,
        source: String? = nil
    ) {
        self.severity = severity
        self.message = message
        self.charRange = charRange
        self.source = source
    }

    /// The diagnostic's range clamped to the document's bounds.
    public func clampedCharRange(in text: String) -> Range<Int> {
        let count = text.count
        let lower = max(0, min(charRange.lowerBound, count))
        let upper = max(lower, min(charRange.upperBound, count))
        return lower..<upper
    }

    /// 0-based line and character column of the diagnostic's start,
    /// in the editor's line model (`EditorFrameBuilder`).
    public func lineAndColumn(in text: String) -> (line: Int, column: Int) {
        EditorFrameBuilder().lineAndCharacterColumn(
            forCharIndex: clampedCharRange(in: text).lowerBound, in: text)
    }

    /// The diagnostic's range as a UTF-16 `NSRange` — the units
    /// `UITextRange` (and therefore VoiceOver rotor results) speak.
    public func utf16Range(in text: String) -> NSRange {
        let range = clampedCharRange(in: text)
        let map = UTF16OffsetMap(text)
        let location = map.utf16Offset(forCharIndex: range.lowerBound)
        let length = map.utf16Offset(forCharIndex: range.upperBound) - location
        return NSRange(location: location, length: length)
    }

    /// What VoiceOver says for this diagnostic, e.g.
    /// "Error on line 3, column 5: cannot find 'x' in scope (Swift)".
    /// Lines and columns are 1-based, as people count them.
    public func spokenDescription(in text: String) -> String {
        let (line, column) = lineAndColumn(in: text)
        var description = "\(severity.spokenName) on line \(line + 1), column \(column + 1): \(message)"
        if let source, !source.isEmpty {
            description += " (\(source))"
        }
        return description
    }
}

/// Kind of a navigable document symbol (a declaration the Symbols
/// rotor can jump to). Spoken names are what VoiceOver reads, so
/// each kind has a plain-English label.
public enum EditorSymbolKind: String, CaseIterable, Equatable {
    case function
    case method
    case `class`
    case `struct`
    case `enum`
    case `protocol`
    case `extension`
    case `typealias`
    case trait
    case variable
    case constant

    /// Spoken name used in rotor items and announcements.
    public var spokenName: String {
        switch self {
        case .function: return "Function"
        case .method: return "Method"
        case .class: return "Class"
        case .struct: return "Struct"
        case .enum: return "Enum"
        case .protocol: return "Protocol"
        case .extension: return "Extension"
        case .typealias: return "Type alias"
        case .trait: return "Trait"
        case .variable: return "Variable"
        case .constant: return "Constant"
        }
    }
}

/// One navigable declaration in a document: its kind, its name, and
/// the `Character` range of the name (the same unit the editor
/// view's caret and selection use).
public struct EditorSymbol: Equatable {
    public var kind: EditorSymbolKind
    public var name: String
    public var charRange: Range<Int>

    public init(kind: EditorSymbolKind, name: String, charRange: Range<Int>) {
        self.kind = kind
        self.name = name
        self.charRange = charRange
    }

    /// 0-based line of the declaration, in the editor's line model.
    public func line(in text: String) -> Int {
        EditorFrameBuilder().lineAndCharacterColumn(
            forCharIndex: charRange.lowerBound, in: text).line
    }

    /// The diagnostic-style range clamp used for diagnostics, so a
    /// stale symbol (from text that has since been edited) can never
    /// select past the end of the document.
    public func clampedCharRange(in text: String) -> Range<Int> {
        let count = text.count
        let lower = max(0, min(charRange.lowerBound, count))
        let upper = max(lower, min(charRange.upperBound, count))
        return lower..<upper
    }

    /// The range as a UTF-16 `NSRange` for VoiceOver rotor results.
    public func utf16Range(in text: String) -> NSRange {
        let range = clampedCharRange(in: text)
        let map = UTF16OffsetMap(text)
        let location = map.utf16Offset(forCharIndex: range.lowerBound)
        let length = map.utf16Offset(forCharIndex: range.upperBound) - location
        return NSRange(location: location, length: length)
    }

    /// What VoiceOver says for this symbol, e.g.
    /// "Function solve, line 12".
    public func spokenDescription(in text: String) -> String {
        "\(kind.spokenName) \(name), line \(line(in: text) + 1)"
    }
}

/// Derives navigable symbols from document text alone.
///
/// This is temporary Swift-side platform glue in the same sense as
/// `EditorFrameBuilder`: the pinned kestrel-core C ABI exposes no
/// document-symbol surface yet, so until engine symbols (or the
/// remote-LSP bridge, kestrel-core#42) feed the view's
/// `externalSymbols`, the Symbols rotor is built from declaration
/// lines in the text. The patterns cover the languages Advent of
/// Code is solved in here (Swift, Python) plus the declarations
/// Rust, C++ and TypeScript share (`fn`, `struct`, `class`, …).
/// Matches inside comments are skipped; matches inside string
/// literals are not — a known limitation of reading the text
/// without a parser, accepted until the engine supplies symbols.
public enum TextSymbolExtractor {
    /// Every declaration symbol in `text`, in document order.
    public static func symbols(in text: String) -> [EditorSymbol] {
        let lines = EditorFrameBuilder().splitLines(text)
        var result: [EditorSymbol] = []
        for line in lines {
            if let symbol = symbol(in: line) {
                result.append(symbol)
            }
        }
        return result
    }

    private struct Pattern {
        /// Capture group 1 is the declared name. `kind` resolves
        /// keyword-dependent kinds (let vs var, class vs struct).
        let regex: NSRegularExpression
        let kind: (String, Bool) -> EditorSymbolKind
    }

    /// Compiled once: extraction runs over every line of a changed
    /// document, and recompiling per line would dominate the cost.
    private static let compiledPatterns: [Pattern] = makePatterns()

    private static let pythonAssignmentRegex = try! NSRegularExpression(
        pattern: "^([A-Za-z_][A-Za-z0-9_]*)\\s*(?::[^=\\n]+)?=(?!=)")

    /// - Parameters: keyword text, is-indented (methods are the
    ///   indented form of a function declaration).
    private static func makePatterns() -> [Pattern] {
        func regex(_ source: String) -> NSRegularExpression {
            // Sources are literals above; a failure here is a bug,
            // not user input, so trapping beats a silently dead rotor.
            try! NSRegularExpression(pattern: source)
        }
        let name = "([A-Za-z_][A-Za-z0-9_]*)"
        return [
            // Swift / Kotlin: func. Indented => method of its type.
            Pattern(regex: regex("\\bfunc\\s+\(name)"), kind: { _, indented in
                indented ? .method : .function
            }),
            // Python / JS: def / function / async def.
            Pattern(regex: regex("\\b(?:func|function)\\s+\(name)\\s*\\("), kind: { _, indented in
                indented ? .method : .function
            }),
            Pattern(regex: regex("^\\s*(?:async\\s+)?def\\s+\(name)\\s*\\("), kind: { _, indented in
                indented ? .method : .function
            }),
            // Rust: fn (methods inside impl blocks are indented).
            Pattern(regex: regex("^\\s*(?:pub\\s+)?(?:async\\s+)?fn\\s+\(name)"), kind: { _, indented in
                indented ? .method : .function
            }),
            // Type declarations: the keyword decides the kind.
            Pattern(regex: regex("\\b(class|struct|enum|protocol|extension|actor|typealias|trait|union)\\s+\(name)"), kind: { keyword, _ in
                switch keyword {
                case "class": return .class
                case "struct": return .struct
                case "enum": return .enum
                case "protocol": return .protocol
                case "extension": return .extension
                case "typealias": return .typealias
                case "trait": return .trait
                default: return .struct // actor / union read as struct-like types
                }
            }),
            // Swift / JS / TS / Rust bindings.
            Pattern(regex: regex("^\\s*(?:let|const)\\s+\(name)\\b"), kind: { _, _ in .constant }),
            Pattern(regex: regex("^\\s*var\\s+\(name)\\b"), kind: { _, _ in .variable }),
        ]
    }

    /// The symbol declared by one line, if any. First pattern wins
    /// so a line never declares two symbols in the rotor.
    private static func symbol(in line: EditorFrameBuilder.TextLine) -> EditorSymbol? {
        let trimmed = line.text.drop(while: { $0 == " " || $0 == "\t" })
        // Commented-out declarations are not jump targets.
        if trimmed.hasPrefix("//") || trimmed.hasPrefix("#") { return nil }
        let indented = trimmed.count < line.text.count
        let nsLine = line.text as NSString
        for pattern in compiledPatterns {
            for match in pattern.regex.matches(in: line.text, range: NSRange(location: 0, length: nsLine.length)) {
                // Type-declaration patterns capture the keyword in
                // group 1 and the name in group 2; the rest capture
                // only the name.
                let nameGroup = match.numberOfRanges > 2 ? 2 : 1
                guard nameGroup < match.numberOfRanges,
                      match.range(at: nameGroup).location != NSNotFound
                else { continue }
                let keyword: String = nameGroup == 2
                    ? nsLine.substring(with: match.range(at: 1))
                    : ""
                let nameRange16 = match.range(at: nameGroup)
                let map = UTF16OffsetMap(line.text)
                let nameStart = line.startCharIndex + map.charIndex(forUTF16Offset: nameRange16.location)
                let nameEnd = line.startCharIndex + map.charIndex(forUTF16Offset: nameRange16.location + nameRange16.length)
                return EditorSymbol(
                    kind: pattern.kind(keyword, indented),
                    name: nsLine.substring(with: nameRange16),
                    charRange: nameStart..<nameEnd)
            }
        }
        // Python module-level assignment (`answer = solve()`): a
        // stable name worth a rotor stop, but only unindented —
        // indented assignments are locals a reader reaches by
        // reading, not by jumping.
        if !indented, let symbol = pythonAssignment(in: line) {
            return symbol
        }
        return nil
    }

    private static func pythonAssignment(in line: EditorFrameBuilder.TextLine) -> EditorSymbol? {
        let nsLine = line.text as NSString
        guard let match = pythonAssignmentRegex.firstMatch(
            in: line.text, range: NSRange(location: 0, length: nsLine.length)),
            match.range(at: 1).location != NSNotFound
        else { return nil }
        let nameRange16 = match.range(at: 1)
        let map = UTF16OffsetMap(line.text)
        let start = line.startCharIndex + map.charIndex(forUTF16Offset: nameRange16.location)
        let end = line.startCharIndex + map.charIndex(forUTF16Offset: nameRange16.location + nameRange16.length)
        return EditorSymbol(
            kind: .variable,
            name: nsLine.substring(with: nameRange16),
            charRange: start..<end)
    }
}
