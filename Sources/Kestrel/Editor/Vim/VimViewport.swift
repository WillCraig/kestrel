import Foundation

/// Shell-side viewport values pushed into the core Vim engine
/// (issue #41; core #365 viewport setters on the editor path,
/// mirrored on the standalone handle the app drives):
/// `page_lines` sizes `<C-f>`/`<C-b>` full pages (halved for
/// `<C-d>`/`<C-u>`), and `wrap_width` sizes `gj`/`gk` display-line
/// motion. Without them the engine keeps its defaults (10 lines,
/// no wrap), so paging and wrapped motions are wrong on an iPad
/// viewport showing ~40 lines.
public struct VimViewportMetrics: Equatable {
    /// Full-page line count for `<C-f>`/`<C-b>` (engine clamps ≥ 2).
    public var pageLines: Int
    /// Visible soft-wrap width in columns for `gj`/`gk`.
    public var wrapWidthColumns: Int

    public init(pageLines: Int, wrapWidthColumns: Int) {
        self.pageLines = pageLines
        self.wrapWidthColumns = wrapWidthColumns
    }

    /// Computes viewport metrics from the view's bounds and font
    /// metrics. Nil while the view has no size or the metrics are
    /// degenerate (pre-layout); the caller retries on layout.
    public static func compute(
        viewportWidth: CGFloat,
        viewportHeight: CGFloat,
        lineHeight: CGFloat,
        charAdvance: CGFloat
    ) -> VimViewportMetrics? {
        guard viewportWidth > 0, viewportHeight > 0,
              lineHeight > 0, charAdvance > 0
        else { return nil }
        return VimViewportMetrics(
            pageLines: max(2, Int(viewportHeight / lineHeight)),
            wrapWidthColumns: max(1, Int(viewportWidth / charAdvance)))
    }
}

/// Detects a file's space indent step from its text, for the
/// `shiftwidth` setter (`>`/`<`/`>>`). The core engine defaults
/// to 8 and re-syncs from the ideavimrc `shiftwidth` option on
/// config load; the shell applies the detected step only at
/// install time, so an explicit `:set shiftwidth` in a user
/// vimrc still wins afterwards. Nil when no step can be read
/// (unindented or tab-indented text) — the engine default stands.
public enum VimIndentDetector {
    public static func detectedShiftwidth(in text: String) -> Int? {
        var steps: [Int: Int] = [:]
        var previousIndent: Int?
        var sawTabIndent = false

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.allSatisfy({ $0 == " " || $0 == "\t" }) { continue }
            var indent = 0
            var tabIndented = false
            for character in line {
                if character == " " { indent += 1 }
                else if character == "\t" { tabIndented = true; break }
                else { break }
            }
            if tabIndented { sawTabIndent = true }
            if let previousIndent, indent > previousIndent {
                steps[indent - previousIndent, default: 0] += 1
            }
            previousIndent = indent
        }

        guard !sawTabIndent, !steps.isEmpty else { return nil }
        // The modal positive step wins; ties take the smaller step
        // (the deeper nesting divisor, e.g. 2 over 4).
        return steps.sorted { lhs, rhs in
            lhs.value != rhs.value ? lhs.value > rhs.value : lhs.key < rhs.key
        }.first.map(\.key)
    }
}

/// Commentstrings the shell installs explicitly via
/// `kestrel_vim_set_commentstring` (issue #41), keyed by file
/// extension. The core also derives one from the filename
/// (`set_filename`); an explicit value wins over the derivation,
/// and covers extensions the core table misses. Nil for unknown
/// extensions — the core derivation stands.
public enum VimCommentstring {
    public static func forFilename(_ filename: String) -> String? {
        switch (filename as NSString).pathExtension.lowercased() {
        case "java", "kt", "kts", "c", "h", "cpp", "cc", "hpp", "cs",
             "js", "ts", "tsx", "jsx", "go", "rs", "swift", "scala", "groovy":
            return "// %s"
        case "py", "rb", "sh", "pl", "pm", "yaml", "yml", "toml":
            return "# %s"
        case "sql", "lua", "hs":
            return "-- %s"
        case "html", "htm", "xml", "vue":
            return "<!-- %s -->"
        case "css":
            return "/* %s */"
        default:
            return nil
        }
    }
}
