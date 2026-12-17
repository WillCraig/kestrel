import Foundation

/// Vim feedback polish (issue #51): the shell-side planners that
/// turn pinned core exports into the status-bar search count and
/// the highlightedyank flash. Engine semantics stay in
/// kestrel-core; these are pure functions of the snapshot fields
/// the pinned `kestrel_vim_status` / effects JSON already carry.

/// One `N of M` search-match position for the Vim status area.
public struct VimSearchMatchCount: Equatable {
    /// 1-based ordinal of the current match.
    public var current: Int
    /// Total number of matches.
    public var total: Int

    public init(current: Int, total: Int) {
        self.current = current
        self.total = total
    }

    public var displayText: String { "\(current) of \(total)" }
}

/// Computes the search match count from the exports the pinned
/// core already provides: the live search pattern
/// (`search_input`), the incsearch preview range, the caret, and
/// the buffer text.
///
/// The core exports no match-count field (checked at the pinned
/// revision and on core main), so counting is shell-side and
/// deliberately literal: it only runs for *plain* patterns (no
/// Vim regex metacharacters or escapes), where a literal scan
/// agrees with the engine. Regex patterns, and any live preview
/// that does not align with a literal occurrence (e.g. an
/// `ignorecase` match the scan cannot see), hide the count
/// rather than showing a wrong one. An exact count for every
/// pattern arrives with a future core export.
public enum VimSearchCountPlanner {
    /// Text longer than this (characters) skips counting so an
    /// incsearch keystroke never stalls on a huge buffer.
    public static let maximumTextCharacters = 2_000_000

    /// Vim regex metacharacters that make a pattern non-plain.
    /// `(`/`)`/`|`/`+`/`?`/`{`/`}` are literal in Vim's default
    /// magic, but suppressing them too keeps the rule simple and
    /// safe: any doubt hides the count.
    private static let regexMetacharacters: Set<Character> = [
        ".", "*", "[", "]", "^", "$", "~", "\\",
        "(", ")", "|", "+", "?", "{", "}",
    ]

    /// Whether `pattern` can be counted with a literal scan.
    public static func isPlainPattern(_ pattern: String) -> Bool {
        !pattern.isEmpty && !pattern.contains { regexMetacharacters.contains($0) }
    }

    /// Non-overlapping left-to-right occurrences of `pattern` in
    /// `text`, as Character ranges.
    public static func occurrences(of pattern: String, in text: String) -> [Range<Int>] {
        guard isPlainPattern(pattern), !text.isEmpty else { return [] }
        var ranges: [Range<Int>] = []
        var searchStart = text.startIndex
        while let found = text.range(of: pattern, range: searchStart..<text.endIndex) {
            ranges.append(
                Range(
                    uncheckedBounds: (
                        text.distance(from: text.startIndex, to: found.lowerBound),
                        text.distance(from: text.startIndex, to: found.upperBound))))
            searchStart = found.upperBound
        }
        return ranges
    }

    /// The match count for one snapshot state: while the search
    /// cmdline is open the incsearch preview identifies the
    /// current match; after submit (`n`/`N` landings included)
    /// the caret sits at the current match's start. `nil` hides
    /// the count (non-plain pattern, no aligned match, oversized
    /// text).
    public static func matchCount(
        pattern: String,
        text: String,
        incsearchRange: Range<Int>?,
        cursorScalarOffset: Int
    ) -> VimSearchMatchCount? {
        guard isPlainPattern(pattern),
              text.count <= maximumTextCharacters
        else { return nil }
        let matches = occurrences(of: pattern, in: text)
        guard !matches.isEmpty else { return nil }
        let currentIndex: Int?
        if let incsearchRange {
            let preview = VimOffsetConverter.characterRange(
                forScalarRange: incsearchRange, in: text)
            currentIndex = matches.firstIndex(of: preview)
        } else {
            let caret = VimOffsetConverter.characterOffset(
                forScalarOffset: cursorScalarOffset, in: text)
            currentIndex = matches.firstIndex { $0.lowerBound == caret }
        }
        guard let currentIndex else { return nil }
        return VimSearchMatchCount(current: currentIndex + 1, total: matches.count)
    }
}

/// Plans the easymotion label overlay (core #550, issue #54):
/// converts the snapshot's scalar-offset labels to the frame
/// builder's Character-offset overlays. Stale labels (offset past
/// the text end, empty label) drop out; when two labels land on
/// the same Character offset the later one wins. Input order is
/// otherwise preserved (core offers nearest first).
public enum EasymotionLabelPlanner {
    public static func overlays(
        for labels: [VimEasymotionLabel], in text: String
    ) -> [EasymotionLabelOverlay] {
        let scalarCount = text.unicodeScalars.count
        var byOffset: [Int: EasymotionLabelOverlay] = [:]
        var order: [Int] = []
        for label in labels where !label.label.isEmpty {
            guard label.scalarOffset >= 0,
                  label.scalarOffset < scalarCount else { continue }
            let characterOffset = VimOffsetConverter.characterOffset(
                forScalarOffset: label.scalarOffset, in: text)
            guard characterOffset < text.count else { continue }
            if byOffset[characterOffset] == nil { order.append(characterOffset) }
            byOffset[characterOffset] = EasymotionLabelOverlay(
                characterOffset: characterOffset, label: label.label)
        }
        return order.compactMap { byOffset[$0] }
    }
}

/// Plans the highlightedyank flash (issue #51): converts the
/// core's scalar yank ranges to view Character ranges and owns
/// the on-screen duration. The flash itself is painted by
/// `MetalEditorView` through its additional-selection ranges and
/// cleared by a timer the view schedules for this duration.
public enum VimYankFlashPlanner {
    /// How long yanked ranges stay lit (milliseconds). Matches
    /// the usual editor default for yank highlighting.
    public static let durationMilliseconds = 400

    /// Character ranges for scalar `ranges` in `text`: bounds are
    /// clamped to the text, empty pairs drop out, and ranges that
    /// convert to empty drop out. Order is preserved (blockwise
    /// yanks arrive as one segment per row).
    public static func characterRanges(
        forScalarRanges ranges: [Range<Int>],
        in text: String
    ) -> [Range<Int>] {
        let scalarCount = text.unicodeScalars.count
        return ranges.compactMap { range in
            let lower = max(0, min(range.lowerBound, scalarCount))
            let upper = max(lower, min(range.upperBound, scalarCount))
            guard lower < upper else { return nil }
            let converted = VimOffsetConverter.characterRange(
                forScalarRange: lower..<upper, in: text)
            return converted.isEmpty ? nil : converted
        }
    }
}

/// Plans `gf`/`gF` open-file resolution (issue #56): the engine
/// emits a lexically resolved `path` plus the name as written
/// (`raw`, core #617); the shell tries candidates in order —
/// the resolved path first, then `raw` against the workspace
/// root, then against the current file's directory — expanding
/// a leading `~` on either. Pure string work so the ordering
/// is unit-testable without a view or filesystem.
public enum VimOpenFilePlanner {
    /// Ordered candidate paths to try opening (deduplicated,
    /// empties dropped). `homeDirectory` expands `~`/`~/…`.
    public static func candidates(
        path: String,
        raw: String,
        workspaceRoot: String?,
        currentFilePath: String?,
        homeDirectory: String
    ) -> [String] {
        var ordered: [String] = []
        func appendCandidate(_ candidate: String) {
            let expanded = expandHome(candidate, homeDirectory: homeDirectory)
            guard !expanded.isEmpty, !ordered.contains(expanded) else { return }
            ordered.append(expanded)
        }
        func appendJoins(of name: String) {
            guard !name.hasPrefix("/") else {
                appendCandidate(name)
                return
            }
            if let workspaceRoot, !workspaceRoot.isEmpty {
                appendCandidate(join(workspaceRoot, name))
            }
            if let directory = directory(of: currentFilePath) {
                appendCandidate(join(directory, name))
            }
            appendCandidate(name)
        }
        appendJoins(of: path)
        appendJoins(of: raw)
        return ordered
    }

    /// Expands a leading `~` or `~/` to `homeDirectory`; other
    /// paths pass through (a `~user` name is left as written).
    public static func expandHome(_ path: String, homeDirectory: String) -> String {
        if path == "~" { return homeDirectory }
        if path.hasPrefix("~/") {
            return join(homeDirectory, String(path.dropFirst(2)))
        }
        return path
    }

    /// Joins with single slashes (either side may carry them).
    static func join(_ directory: String, _ name: String) -> String {
        let base = directory.hasSuffix("/")
            ? String(directory.dropLast())
            : directory
        let leaf = name.hasPrefix("/")
            ? String(name.dropFirst())
            : name
        return base + "/" + leaf
    }

    /// Directory component of a `/`-separated path, or nil when
    /// the path has no directory (or is not absolute).
    static func directory(of path: String?) -> String? {
        guard let path, path.hasPrefix("/") else { return nil }
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex
        else { return nil }
        return String(path[..<slash])
    }
}

/// Plans `gf`/`gF` and `:e` open-file resolution inside a remote
/// workspace (wave 2d): candidates are host paths the caller tries
/// in order through `RemoteWorkspaceSession` (`fs_read`). A
/// relative name resolves against the remote document's directory
/// first — the folder the mention lives in — then the remote
/// workspace root; absolute names (and `~/…` host paths, which are
/// never expanded against the *device* home) stand alone. Every
/// candidate is normalized lexically (`./`, `../`, duplicate
/// slashes) so the daemon sees canonical paths that dedupe
/// against documents opened from the sidebar.
public enum RemoteVimOpenFilePlanner {
    /// Ordered `gf`/`gF` candidates: the engine-resolved `path`
    /// joins first, then the name as written (`raw`).
    public static func gotoFileCandidates(
        path: String,
        raw: String,
        remoteWorkspaceRoot: String?,
        currentFilePath: String?
    ) -> [String] {
        var ordered: [String] = []
        appendJoins(of: path, into: &ordered,
                    remoteWorkspaceRoot: remoteWorkspaceRoot,
                    currentFilePath: currentFilePath)
        appendJoins(of: raw, into: &ordered,
                    remoteWorkspaceRoot: remoteWorkspaceRoot,
                    currentFilePath: currentFilePath)
        return ordered
    }

    /// Ordered `:e <path>` candidates (mirrors `resolveVimPath`'s
    /// local order: the selected file's folder, then the
    /// workspace root).
    public static func editCandidates(
        path: String,
        remoteWorkspaceRoot: String?,
        currentFilePath: String?
    ) -> [String] {
        var ordered: [String] = []
        appendJoins(of: path, into: &ordered,
                    remoteWorkspaceRoot: remoteWorkspaceRoot,
                    currentFilePath: currentFilePath)
        return ordered
    }

    /// The single host target for `:w <path>` with a remote
    /// document selected (issue #102): unlike `:e`, a write
    /// names exactly one destination — the first edit
    /// candidate, i.e. the path as written for a standalone
    /// host path, else resolved against the remote document's
    /// directory (then the remote workspace root), lexically
    /// normalized like the open candidates. Nil for an
    /// empty name.
    public static func writeTarget(
        path: String,
        remoteWorkspaceRoot: String?,
        currentFilePath: String?
    ) -> String? {
        guard !path.isEmpty else { return nil }
        return editCandidates(
            path: path,
            remoteWorkspaceRoot: remoteWorkspaceRoot,
            currentFilePath: currentFilePath).first
    }

    private static func appendJoins(
        of name: String,
        into ordered: inout [String],
        remoteWorkspaceRoot: String?,
        currentFilePath: String?
    ) {
        func append(_ candidate: String) {
            let normalized = normalized(candidate)
            guard !normalized.isEmpty, !ordered.contains(normalized) else { return }
            ordered.append(normalized)
        }
        guard !name.isEmpty else { return }
        if isStandaloneHostPath(name) {
            append(name)
            return
        }
        if let directory = directory(of: currentFilePath) {
            append(join(directory, name))
        }
        if let remoteWorkspaceRoot, !remoteWorkspaceRoot.isEmpty {
            append(join(remoteWorkspaceRoot, name))
        }
        append(name)
    }

    /// Lexically normalizes a host path: collapses duplicate
    /// slashes and `.` segments, resolves `..` against preceding
    /// segments (never above the `/` or `~` anchor), and drops a
    /// trailing slash. Relative leading `..` segments survive.
    public static func normalized(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let isAbsolute = path.hasPrefix("/")
        let isTildeRooted = path == "~" || path.hasPrefix("~/")
        var segments: [String] = []
        for segment in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch segment {
            case ".":
                continue
            case "..":
                if let last = segments.last,
                   last != "..",
                   !(isTildeRooted && segments.count == 1) {
                    segments.removeLast()
                } else if !isAbsolute, !isTildeRooted {
                    segments.append("..")
                }
            default:
                segments.append(String(segment))
            }
        }
        guard !segments.isEmpty else {
            if isAbsolute { return "/" }
            return isTildeRooted ? "~" : "."
        }
        let joined = segments.joined(separator: "/")
        return isAbsolute ? "/" + joined : joined
    }

    /// Absolute host paths and `~`-rooted host paths are complete
    /// as written (the daemon resolves `~` on the host).
    static func isStandaloneHostPath(_ name: String) -> Bool {
        name.hasPrefix("/") || name == "~" || name.hasPrefix("~/")
    }

    /// Directory component of a host path, or nil when `path` is
    /// relative (bare names have no anchor to resolve against).
    static func directory(of path: String?) -> String? {
        guard let path, isStandaloneHostPath(path) else { return nil }
        let directory = (path as NSString).deletingLastPathComponent
        return directory.isEmpty ? "/" : directory
    }

    /// Joins with single slashes (either side may carry them).
    static func join(_ directory: String, _ name: String) -> String {
        let base = directory.hasSuffix("/")
            ? String(directory.dropLast())
            : directory
        let leaf = name.hasPrefix("/")
            ? String(name.dropFirst())
            : name
        return base + "/" + leaf
    }
}

/// Recovers the `gF` jump target (issue #56): the engine's
/// file-name scan stops at `:` (core #617), so a `file:line`
/// mention under the cursor arrives as a bare `open_file`
/// effect with no line. The shell re-reads its own line: the
/// maximal file-name run around the caret (mirroring the
/// engine's `is_fname_char`) followed by `:digits` (and an
/// optional `:digits` column) is the jump. Applies to `gf`
/// too — the suffix is sitting right there either way.
public enum VimGotoFilePlanner {
    /// 1-based jump target parsed from the caret's line, or nil
    /// when no `:line` suffix follows the file name at the
    /// caret (plain `gf`, caret off a file name, `:0`).
    public static func lineSuffix(
        in text: String,
        cursorScalarOffset: Int
    ) -> (line: Int, column: Int?)? {
        let characters = Array(text)
        guard !characters.isEmpty else { return nil }
        var caret = VimOffsetConverter.characterOffset(
            forScalarOffset: cursorScalarOffset, in: text)
        caret = max(0, min(caret, characters.count - 1))
        guard isFileNameCharacter(characters[caret]) else { return nil }
        var end = caret + 1
        while end < characters.count, isFileNameCharacter(characters[end]) {
            end += 1
        }
        return parseSuffix(characters[end...].prefix(while: { $0 != "\n" }))
    }

    /// Parses `:line` / `:line:col` from the text after the
    /// file name. Internal (not private) for unit tests.
    static func parseSuffix(
        _ suffix: [Character]
    ) -> (line: Int, column: Int?)? {
        guard suffix.first == ":" else { return nil }
        var index = 1
        var line = 0
        var sawDigit = false
        while index < suffix.count, let digit = suffix[index].asciiDigit {
            line = line * 10 + digit
            sawDigit = true
            index += 1
        }
        guard sawDigit, line >= 1 else { return nil }
        var column: Int?
        if index < suffix.count, suffix[index] == ":" {
            index += 1
            var value = 0
            var sawColumnDigit = false
            while index < suffix.count, let digit = suffix[index].asciiDigit {
                value = value * 10 + digit
                sawColumnDigit = true
                index += 1
            }
            if sawColumnDigit, value >= 1 { column = value }
        }
        return (line, column)
    }

    /// Mirror of the engine's `is_fname_char` (core
    /// `crates/vim/src/state.rs`): alphanumeric, or one of
    /// `/ . - _ + , $ % ~ =`.
    static func isFileNameCharacter(_ character: Character) -> Bool {
        if "/.-_+,$%~=".contains(character) { return true }
        return character.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0)
        }
    }
}

private extension Character {
    /// ASCII digit value, or nil (Vim addresses are decimal).
    var asciiDigit: Int? {
        guard unicodeScalars.count == 1,
              let scalar = unicodeScalars.first,
              scalar.value >= 48, scalar.value <= 57
        else { return nil }
        return Int(scalar.value - 48)
    }
}

/// Resolves a `:bd[elete]` target against the open documents
/// (core #613, issue #56): buffer numbers are 1-based tab
/// positions in the shell's document order (the app keeps no
/// stable Vim buffer ids), ranges close their absolute span,
/// names match by path, path suffix, then display name —
/// mirroring the problems jump (`jumpToProblem`). Pure over
/// document descriptors so the rules unit-test without the
/// window model. Precedence when several are present
/// (`:2bdelete! foo.txt`): buffer, then range, then name,
/// then the selected document.
public enum VimBufferClosePlanner {
    /// One open document as the planner needs it.
    public struct Descriptor: Equatable {
        public var path: String
        public var displayName: String
        public var isDirty: Bool

        public init(path: String, displayName: String, isDirty: Bool) {
            self.path = path
            self.displayName = displayName
            self.isDirty = isDirty
        }
    }

    /// What the shell should do with a `:bd` request.
    public enum Resolution: Equatable {
        /// Close these document paths, in the given order.
        case close([String])
        /// Refuse with this Vim-style message.
        case message(String)
    }

    public static func resolve(
        buffer: Int?,
        range: VimBufferRange?,
        name: String?,
        force: Bool,
        selectedIndex: Int?,
        documents: [Descriptor]
    ) -> Resolution {
        guard !documents.isEmpty else { return .message("No buffer to close.") }
        let targetIndexes: [Int]
        if let buffer {
            let index = buffer - 1
            guard documents.indices.contains(index) else {
                return .message("E94: No matching buffer for \(buffer)")
            }
            targetIndexes = [index]
        } else if let range {
            guard let start = range.startLine, let end = range.endLine else {
                return .message("Only absolute buffer-number ranges can be closed here.")
            }
            let lower = max(0, min(start, end) - 1)
            let upper = min(documents.count - 1, max(start, end) - 1)
            guard lower <= upper else {
                return .message("E94: No matching buffer in range \(start),\(end)")
            }
            targetIndexes = Array(lower...upper)
        } else if let name {
            guard let index = documents.firstIndex(where: { descriptor in
                descriptor.path == name
                    || descriptor.path.hasSuffix("/" + name)
                    || descriptor.displayName == name
            }) else {
                return .message("E94: No matching buffer for \(name)")
            }
            targetIndexes = [index]
        } else if let selectedIndex, documents.indices.contains(selectedIndex) {
            targetIndexes = [selectedIndex]
        } else {
            return .message("No current buffer.")
        }

        if !force,
           targetIndexes.contains(where: { documents[$0].isDirty }) {
            return .message("Buffer has unsaved changes (:bd!).")
        }
        // The window always shows something: never plan to
        // close the final remaining document. A request
        // covering every tab keeps the last one open.
        let indexes = targetIndexes.count >= documents.count
            ? Array(targetIndexes.dropLast())
            : targetIndexes
        guard !indexes.isEmpty else {
            return .message("Cannot close the last buffer.")
        }
        return .close(indexes.map { documents[$0].path })
    }
}
