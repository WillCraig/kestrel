import Foundation
import KestrelRegex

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
/// Code is solved in here (Swift, Python, Java — methods,
/// constructors, records/interfaces) plus the declarations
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
        /// Capture group 1 is the declared name (or group 2 when a
        /// keyword/return-type group 1 precedes it). `kind`
        /// resolves keyword-dependent kinds (let vs var, class vs
        /// struct).
        let regex: KestrelRegex.Regex
        let kind: (String, Bool) -> EditorSymbolKind
        /// Optional veto on a match, given (group-1 keyword text,
        /// declared name) — the Java method pattern uses it to
        /// reject statements that merely look like declarations
        /// (`return solve(x)`, `if (ready)`).
        var rejectIf: ((String, String) -> Bool)?
    }

    /// Compiled once: extraction runs over every line of a changed
    /// document, and recompiling per line would dominate the cost.
    private static let compiledPatterns: [Pattern] = makePatterns()

    // Linear-time dialect equivalent of the old negative lookahead
    // `=(?!=)`: an assignment `=` followed by a non-`=` or line end.
    private static let pythonAssignmentRegex = try! KestrelRegex.Regex(
        pattern: "^([A-Za-z_][A-Za-z0-9_]*)\\s*(?::[^=\\n]+)?=(?:[^=]|$)")

    /// - Parameters: keyword text, is-indented (methods are the
    ///   indented form of a function declaration).
    private static func makePatterns() -> [Pattern] {
        func regex(_ source: String) -> KestrelRegex.Regex {
            // Sources are literals above; a failure here is a bug,
            // not user input, so trapping beats a silently dead rotor.
            try! KestrelRegex.Regex(source)
        }
        let name = "([A-Za-z_][A-Za-z0-9_]*)"
        // Java method: modifiers, optional type parameters, a
        // return type (possibly generic/array/varargs), the name,
        // params. Two identifiers before `(` keep bare calls
        // (`solve(x);`) out; `rejectIf` drops keyword-led
        // statements (`return solve(x)`). Shared with C-family
        // shapes (`int solve(…)`), which read the same way.
        let javaKeywords: Set<String> = [
            "return", "if", "else", "for", "while", "do", "switch",
            "case", "catch", "throw", "throws", "new", "try", "super",
            "this", "assert", "instanceof", "synchronized", "yield",
            // Type keywords: `public record Point(int x)` is a type
            // declaration (handled by the type pattern below), not
            // a method named Point.
            "class", "record", "interface", "enum", "struct",
            "protocol", "trait", "union", "actor", "extension", "typealias",
        ]
        let javaMethod = Pattern(
            regex: regex("^\\s*(?:(?:public|private|protected|static|final|abstract|synchronized|native|strictfp|default|transient|volatile)\\s+)*(?:<[^>\\n]+>\\s*)?([A-Za-z_$][A-Za-z0-9_$]*(?:\\.[A-Za-z_$][A-Za-z0-9_$]*)*(?:\\s*<[^>\\n]+>)?(?:\\s*\\[\\s*\\])*(?:\\s*\\.\\.\\.)?)\\s+([A-Za-z_$][A-Za-z0-9_$]*)\\s*\\("),
            kind: { _, indented in indented ? .method : .function },
            rejectIf: { returnType, declared in
                javaKeywords.contains(returnType) || javaKeywords.contains(declared)
            })
        // Java constructor: optional access modifier, a
        // ClassName, params. A leading capital plus `(` right
        // after the name keeps calls (`String.valueOf(x)`,
        // `new Day01(`) out — those have a dot or a lowercase
        // `new` first.
        let javaConstructor = Pattern(
            regex: regex("^\\s*(?:(?:public|private|protected)\\s+)?([A-Z][A-Za-z0-9_$]*)\\s*\\("),
            kind: { _, _ in .method })
        return [
            javaMethod,
            javaConstructor,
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
            // Java `record` reads as a class, `interface` as a
            // protocol — the closest spoken kinds this list has.
            Pattern(regex: regex("\\b(class|struct|enum|protocol|extension|actor|typealias|trait|union|record|interface)\\s+\(name)"), kind: { keyword, _ in
                switch keyword {
                case "class", "record": return .class
                case "struct": return .struct
                case "enum": return .enum
                case "protocol", "interface": return .protocol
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
        if trimmed.hasPrefix("//") || trimmed.hasPrefix("#") || trimmed.hasPrefix("/*") { return nil }
        let indented = trimmed.count < line.text.count
        for pattern in compiledPatterns {
            for match in pattern.regex.findAll(in: line.text) {
                // Type-declaration patterns capture the keyword in
                // group 1 and the name in group 2; the rest capture
                // only the name.
                let nameGroup = pattern.regex.captureCount > 1 ? 2 : 1
                guard let capture = match[nameGroup] else { continue }
                let keyword: String = nameGroup == 2
                    ? (match[1]?.text ?? "")
                    : ""
                let declaredName = capture.text
                if let rejectIf = pattern.rejectIf, rejectIf(keyword, declaredName) {
                    continue
                }
                let localRange = characterRange(
                    forScalarRange: capture.start..<capture.end, in: line.text)
                return EditorSymbol(
                    kind: pattern.kind(keyword, indented),
                    name: declaredName,
                    charRange: (line.startCharIndex + localRange.lowerBound)
                        ..<(line.startCharIndex + localRange.upperBound))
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
        guard let match = pythonAssignmentRegex.find(in: line.text),
              let capture = match[1]
        else { return nil }
        let localRange = characterRange(
            forScalarRange: capture.start..<capture.end, in: line.text)
        return EditorSymbol(
            kind: .variable,
            name: capture.text,
            charRange: (line.startCharIndex + localRange.lowerBound)
                ..<(line.startCharIndex + localRange.upperBound))
    }

    /// Maps a scalar range in `text` to Character (grapheme) indices,
    /// snapping scalars inside a cluster to the cluster start.
    private static func characterRange(
        forScalarRange range: Range<Int>, in text: String
    ) -> Range<Int> {
        var offsets: [Int] = [0]
        var scalar = 0
        for character in text {
            scalar += character.unicodeScalars.count
            offsets.append(scalar)
        }
        let characterCount = offsets.count - 1
        let scalarCount = scalar
        func characterIndex(forScalar index: Int) -> Int {
            let clamped = max(0, min(index, scalarCount))
            var low = 0
            var high = characterCount
            while low < high {
                let mid = (low + high + 1) / 2
                if offsets[mid] <= clamped {
                    low = mid
                } else {
                    high = mid - 1
                }
            }
            return low
        }
        let lower = characterIndex(forScalar: range.lowerBound)
        let upper = characterIndex(forScalar: range.upperBound)
        return min(lower, upper)..<max(lower, upper)
    }
}
