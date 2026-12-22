// Per-language editing configuration (issue #193).
import Foundation

/// Editing configuration for one language or DSL.
public struct LanguageEditConfig: Equatable {
    public let lineComment: String
    public let blockComment: (String, String)?
    public let indentUnit: String
    private let autoPairs: [(Character, Character)]

    init(
        lineComment: String,
        blockComment: (String, String)?,
        indentUnit: String,
        autoPairs: [(Character, Character)]
    ) {
        self.lineComment = lineComment
        self.blockComment = blockComment
        self.indentUnit = indentUnit
        self.autoPairs = autoPairs
    }

    public static func == (lhs: LanguageEditConfig, rhs: LanguageEditConfig) -> Bool {
        guard lhs.lineComment == rhs.lineComment,
              lhs.blockComment?.0 == rhs.blockComment?.0,
              lhs.blockComment?.1 == rhs.blockComment?.1,
              lhs.indentUnit == rhs.indentUnit,
              lhs.autoPairs.count == rhs.autoPairs.count
        else { return false }
        for (a, b) in zip(lhs.autoPairs, rhs.autoPairs) where a.0 != b.0 || a.1 != b.1 {
            return false
        }
        return true
    }

    /// The line-comment marker, e.g. `"//"` or `"#"`.
    public var lineCommentMarker: String { lineComment }

    /// The auto-close character for an opener, if this language pairs it.
    public func autoCloseFor(_ open: Character) -> Character? {
        autoPairs.first { $0.0 == open }?.1
    }

    /// The Vim `commentstring` for this language (`"// %s"`, `"# %s"`).
    public var commentString: String {
        "\(lineComment) %s"
    }
}

/// `(` `[` `{` plus `"` and `'` quotes (C-family, Java, Groovy/Kotlin DSL).
private let bracketAndQuotePairs: [(Character, Character)] = [
    ("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\""), ("'", "'"),
]

private let cStyleBlock: (String, String)? = ("/*", "*/")

/// Groovy DSL (`build.gradle`, `settings.gradle`).
private let gradleGroovyConfig = LanguageEditConfig(
    lineComment: "//",
    blockComment: cStyleBlock,
    indentUnit: "    ",
    autoPairs: bracketAndQuotePairs
)

/// Kotlin DSL (`build.gradle.kts`, `settings.gradle.kts`, `.kts`).
private let kotlinDslConfig = LanguageEditConfig(
    lineComment: "//",
    blockComment: cStyleBlock,
    indentUnit: "    ",
    autoPairs: bracketAndQuotePairs
)

/// The editing configuration for a grammar `Language`.
public func editConfigForLanguage(_ language: Language) -> LanguageEditConfig {
    let indentUnit = defaultIndentUnit(language)
    switch language {
    case .python:
        return LanguageEditConfig(
            lineComment: "#",
            blockComment: nil,
            indentUnit: indentUnit,
            autoPairs: bracketAndQuotePairs
        )
    case .rust:
        // Rust `'` is a lifetime more often than a char quote; only `"` pairs.
        return LanguageEditConfig(
            lineComment: "//",
            blockComment: cStyleBlock,
            indentUnit: indentUnit,
            autoPairs: [("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\"")]
        )
    case .swift, .blood, .cpp, .c, .typeScript, .tsx, .java:
        return LanguageEditConfig(
            lineComment: "//",
            blockComment: cStyleBlock,
            indentUnit: indentUnit,
            autoPairs: bracketAndQuotePairs
        )
    }
}

/// The editing configuration for a file path, if known: grammar languages by
/// extension plus Gradle DSL scripts (`.gradle`, `.kts`).
public func editConfigForPath(_ path: String) -> LanguageEditConfig? {
    if let language = Language.fromPath(path) {
        return editConfigForLanguage(language)
    }
    let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
    switch ext {
    case "gradle": return gradleGroovyConfig
    case "kts": return kotlinDslConfig
    default: return nil
    }
}
