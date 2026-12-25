import Foundation
import KestrelEditor

/// Find-bar state (issue #37): the query, replacement and options
/// the user typed, the matches in the current document, and which
/// one is current. The view model owns no text — the window calls
/// `refresh(text:caretCharIndex:)` whenever the document text, the
/// caret, or the find parameters change, and drives the editor
/// (reveal-selection for navigation, one token edit for replace)
/// from the results.
///
/// Matching runs on the core find C ABI (core #530) through
/// `EditorFindEngine` (issue #54), falling back to the Swift
/// `FindReplaceEngine` mirror only when core cannot run; the
/// navigation/wrap/status rules stay here and are unit-tested
/// without views.
@MainActor
public final class FindReplaceViewModel: ObservableObject {
    /// Find field contents. Empty means "no search" (no matches,
    /// no error state).
    @Published public var query: String = ""
    /// Replace field contents (verbatim in literal mode, a
    /// capture template in regex mode).
    @Published public var replacement: String = ""
    /// Match-case / whole-word / regex toggles.
    @Published public var options: FindOptions = FindOptions()
    /// Whether the replace row is expanded in the find bar.
    @Published public var isReplaceExpanded: Bool = false

    /// Matches in the last refreshed text, ascending.
    @Published public private(set) var matches: [FindMatch] = []
    /// The match navigation considers current (highlighted as the
    /// editor selection when arrived at via Next/Previous).
    @Published public private(set) var currentIndex: Int?
    /// Set when the query cannot run (invalid regex); cleared by
    /// the next successful refresh.
    @Published public private(set) var errorMessage: String?

    public init() {}

    /// Matches to paint as find highlights in the editor. Capped
    /// so a document with a hundred thousand occurrences does not
    /// build a hundred thousand paint rects per frame (the match
    /// count in the bar still reports the true total).
    public var highlightRanges: [Range<Int>] {
        matches.prefix(Self.maxHighlightRanges).map(\.range)
    }

    public static let maxHighlightRanges = 2_000

    /// Documents larger than this are not searched (wave-2C S3):
    /// the cap matches the syntax-highlight cap
    /// (`SyntaxHighlighter.maximumHighlightBytes`), so find can
    /// never reseed/reparse a document the highlighter already
    /// refuses to touch. `refresh` reports
    /// `documentTooLargeMessage` instead of matches.
    public static let maximumFindBytes = SyntaxHighlighter.maximumHighlightBytes

    /// Status text for an oversized document (pinned by tests).
    public static let documentTooLargeMessage = "Document too large to search"

    /// Trailing-debounce delay for `scheduleRefresh` (wave-2C
    /// S3): document edits while typing coalesce into one search
    /// after this much quiet instead of a synchronous whole-
    /// document scan per keystroke. Tests shorten it.
    public var debounceInterval: TimeInterval = 0.15

    private var pendingRefreshItem: DispatchWorkItem?
    private var pendingRefreshGeneration = 0

    // Optional live-document binding (U2): when attached, document changes
    // (edits, replace-all, undo/redo) refresh matches immediately from the
    // document's engine buffer without a stale text snapshot. The legacy
    // `refresh(text:caretCharIndex:)` API stays source-compatible.
    private weak var boundDocument: NativeEditorDocument?
    private var boundObserverToken: UUID?
    private var boundCaretProvider: (() -> Int)?

    deinit {
        pendingRefreshItem?.cancel()
    }

    public var currentMatch: FindMatch? {
        guard let currentIndex, matches.indices.contains(currentIndex) else { return nil }
        return matches[currentIndex]
    }

    /// Bar status: `3 of 12`, `No results`, the regex error, or
    /// empty while the field is blank.
    public var statusText: String {
        if let errorMessage { return errorMessage }
        if query.isEmpty { return "" }
        guard !matches.isEmpty else { return "No results" }
        return "\((currentIndex ?? 0) + 1) of \(matches.count)"
    }

    /// Schedules a debounced `refresh` (wave-2C S3): each call
    /// cancels the previous pending refresh, so a burst of
    /// document edits (typing with the find bar open) runs one
    /// search after `debounceInterval` of quiet. The latest
    /// captured text/caret wins; a synchronous `refresh`
    /// supersedes a pending one. Explicit navigation/open paths
    /// keep calling `refresh` synchronously.
    public func scheduleRefresh(text: String, caretCharIndex: Int) {
        pendingRefreshGeneration += 1
        let generation = pendingRefreshGeneration
        pendingRefreshItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, pendingRefreshGeneration == generation else { return }
            pendingRefreshItem = nil
            refresh(text: text, caretCharIndex: caretCharIndex)
        }
        pendingRefreshItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + debounceInterval, execute: item)
    }

    /// Cancels any pending debounced refresh (also done by a
    /// synchronous `refresh`).
    public func cancelPendingRefresh() {
        pendingRefreshGeneration += 1
        pendingRefreshItem?.cancel()
        pendingRefreshItem = nil
    }

    /// Binds this view model to a live `NativeEditorDocument` (U2): matches
    /// recompute immediately from the document's engine buffer after every
    /// document change (edit, replace-all, undo/redo), and `caretCharIndex`
    /// comes from the supplied provider. `document` is held weakly.
    public func attach(
        document: NativeEditorDocument,
        caretCharIndexProvider: @escaping () -> Int = { 0 }
    ) {
        detach()
        boundDocument = document
        boundCaretProvider = caretCharIndexProvider
        boundObserverToken = document.addChangeObserver { [weak self] _ in
            guard let self, let document = self.boundDocument else { return }
            self.refresh(document: document, caretCharIndex: self.boundCaretProvider?() ?? 0)
        }
        refresh(document: document, caretCharIndex: caretCharIndexProvider())
    }

    /// Ends the live-document binding (does not clear existing matches).
    public func detach() {
        cancelPendingRefresh()
        if let token = boundObserverToken {
            boundDocument?.removeChangeObserver(token)
        }
        boundObserverToken = nil
        boundDocument = nil
        boundCaretProvider = nil
    }

    /// Whether this model is currently observing a live document.
    var isAttached: Bool { boundDocument != nil }

    /// Debounced document-backed refresh (U2): the pending work captures the
    /// live document reference and reads its current buffer when it fires,
    /// so a burst of edits coalesces to the latest content with no text copy.
    public func scheduleRefresh(document: NativeEditorDocument, caretCharIndex: Int) {
        pendingRefreshGeneration += 1
        let generation = pendingRefreshGeneration
        pendingRefreshItem?.cancel()
        let item = DispatchWorkItem { [weak self, weak document] in
            guard let self, pendingRefreshGeneration == generation else { return }
            pendingRefreshItem = nil
            guard let document else { return }
            refresh(document: document, caretCharIndex: caretCharIndex)
        }
        pendingRefreshItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + debounceInterval, execute: item)
    }

    /// Document-backed refresh (U2): runs the engine find directly on the
    /// document's live buffer (no `document.text` snapshot copy) and maps
    /// engine scalar ranges back to the shell's `Character` ranges with the
    /// shared grapheme map. The 512 KiB find cap is checked on the buffer's
    /// UTF-8 byte length.
    public func refresh(document: NativeEditorDocument, caretCharIndex: Int) {
        cancelPendingRefresh()
        guard !query.isEmpty else {
            matches = []
            currentIndex = nil
            errorMessage = nil
            return
        }
        guard document.editor.buffer.lenBytes <= Self.maximumFindBytes else {
            matches = []
            currentIndex = nil
            errorMessage = Self.documentTooLargeMessage
            return
        }
        do {
            matches = try document.findMatches(query: query, options: options)
            errorMessage = nil
            currentIndex = FindReplaceEngine.indexOfMatch(
                containingOrAfter: caretCharIndex, in: matches)
        } catch let error as KestrelEditor.FindError {
            switch error {
            case .invalidRegex, .emptyQuery:
                matches = []
                currentIndex = nil
                errorMessage = "Invalid regular expression"
            case .edit:
                matches = []
                currentIndex = nil
                errorMessage = "Search failed"
            }
        } catch {
            matches = []
            currentIndex = nil
            errorMessage = "Search failed"
        }
    }

    /// Recomputes matches from `text` and reselects the current
    /// match at `caretCharIndex` (the containing/after match, the
    /// same rule the engine's navigation helpers use). Called on
    /// query/option edits, document edits and caret moves while
    /// the bar is open, so highlights never lag the text.
    public func refresh(text: String, caretCharIndex: Int) {
        cancelPendingRefresh()
        guard !query.isEmpty else {
            matches = []
            currentIndex = nil
            errorMessage = nil
            return
        }
        guard text.utf8.count <= Self.maximumFindBytes else {
            matches = []
            currentIndex = nil
            errorMessage = Self.documentTooLargeMessage
            return
        }
        do {
            matches = try EditorFindEngine.findAll(query: query, options: options, in: text)
            errorMessage = nil
            currentIndex = FindReplaceEngine.indexOfMatch(
                containingOrAfter: caretCharIndex, in: matches)
        } catch EditorFindError.invalidPattern {
            matches = []
            currentIndex = nil
            errorMessage = "Invalid regular expression"
        } catch {
            // Core unavailable: the Swift mirror answers instead.
            refreshWithMirror(text: text, caretCharIndex: caretCharIndex)
        }
    }

    private func refreshWithMirror(text: String, caretCharIndex: Int) {
        do {
            matches = try FindReplaceEngine.findAll(query: query, options: options, in: text)
            errorMessage = nil
            currentIndex = FindReplaceEngine.indexOfMatch(
                containingOrAfter: caretCharIndex, in: matches)
        } catch FindError.invalidRegex {
            matches = []
            currentIndex = nil
            errorMessage = "Invalid regular expression"
        } catch {
            matches = []
            currentIndex = nil
            errorMessage = "Search failed"
        }
    }

    /// Advances to the next match (wrapping) and returns it for
    /// the window to reveal; nil when there are no matches.
    @discardableResult
    public func next() -> FindMatch? {
        guard let index = FindReplaceEngine.indexOfMatch(after: currentIndex, in: matches) else { return nil }
        currentIndex = index
        return matches[index]
    }

    /// Retreats to the previous match (wrapping) and returns it;
    /// nil when there are no matches.
    @discardableResult
    public func previous() -> FindMatch? {
        guard let index = FindReplaceEngine.indexOfMatch(before: currentIndex, in: matches) else { return nil }
        currentIndex = index
        return matches[index]
    }

    /// The edit for replacing the current match in `text` (range
    /// plus capture-expanded insertion), or nil with no current
    /// match / a stale range. The caller applies it as a single
    /// undoable editor edit.
    public func replacementEdit(in text: String) -> (range: Range<Int>, insertion: String)? {
        guard let match = currentMatch, match.range.upperBound <= text.count else { return nil }
        guard match.range.lowerBound >= 0 else { return nil }
        // Core first (#530): it expands captures itself and the
        // read-back diff yields the one-edit range/insertion.
        do {
            if let edit = try EditorFindEngine.replacementEdit(
                for: match, in: text, query: query,
                replacement: replacement, options: options) {
                return edit
            }
        } catch EditorFindError.invalidPattern {
            // Fall through: the mirror expands (or falls back to
            // the matched text) exactly as before.
        } catch {
            // Core unavailable: mirror fallback below.
        }
        let insertion = (try? FindReplaceEngine.expandedReplacement(
            for: match, in: text, query: query, replacement: replacement, options: options))
            ?? match.matchedText
        return (match.range, insertion)
    }

    /// Document-backed replacement edit for the current match (U2): uses
    /// the document's live engine buffer and capture expansion without
    /// materializing a separate search copy.
    public func replacementEdit(in document: NativeEditorDocument) -> (range: Range<Int>, insertion: String)? {
        guard let match = currentMatch else { return nil }
        do {
            return try document.findReplacementEdit(
                for: match, query: query, replacement: replacement, options: options)
        } catch KestrelEditor.FindError.invalidRegex {
            errorMessage = "Invalid regular expression"
            return nil
        } catch KestrelEditor.FindError.emptyQuery {
            errorMessage = "Invalid regular expression"
            return nil
        } catch {
            errorMessage = "Replace failed"
            return nil
        }
    }

    /// Document-backed whole-document replacement result (U2): computes the
    /// engine's one-pass replace-all result from the document's live buffer
    /// without mutating it (caller applies it as one undoable edit).
    public func replaceAllResult(in document: NativeEditorDocument) -> (text: String, count: Int)? {
        guard !query.isEmpty else { return nil }
        guard document.editor.buffer.lenBytes <= Self.maximumFindBytes else {
            errorMessage = Self.documentTooLargeMessage
            return nil
        }
        do {
            let result = try document.replaceAllFindResult(
                query: query, options: options, replacement: replacement)
            errorMessage = nil
            return result
        } catch let error as KestrelEditor.FindError {
            switch error {
            case .invalidRegex, .emptyQuery:
                errorMessage = "Invalid regular expression"
            case .edit:
                errorMessage = "Replace failed"
            }
            return nil
        } catch {
            errorMessage = "Replace failed"
            return nil
        }
    }

    /// The whole-document replacement for Replace All, or nil when
    /// the query is empty/invalid (the error is published).
    public func replaceAllResult(in text: String) -> (text: String, count: Int)? {
        guard !query.isEmpty else { return nil }
        do {
            let result = try EditorFindEngine.replaceAll(
                in: text, query: query, replacement: replacement, options: options)
            errorMessage = nil
            return result
        } catch EditorFindError.invalidPattern {
            errorMessage = "Invalid regular expression"
            return nil
        } catch {
            // Core unavailable: the Swift mirror answers instead.
            do {
                let result = try FindReplaceEngine.replaceAll(
                    in: text, query: query, replacement: replacement, options: options)
                errorMessage = nil
                return result
            } catch FindError.invalidRegex {
                errorMessage = "Invalid regular expression"
                return nil
            } catch {
                errorMessage = "Replace failed"
                return nil
            }
        }
    }
}
