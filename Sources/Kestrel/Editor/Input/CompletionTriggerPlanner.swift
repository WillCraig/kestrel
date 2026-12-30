import Foundation
import KestrelEditor

/// Pure, time-free completion trigger state machine.
///
/// The planner never owns a timer or reads a clock: callers pass a
/// monotonic millisecond timestamp with each event and drive the
/// debounce with `timerFired(at:)`. It decides only what the host
/// should do — locally refilter the open session, dismiss it, or
/// schedule/reissue a language-server request — so the behaviour is
/// unit-testable without a running server.
public struct CompletionTriggerPlanner: Equatable {
    /// Debounce before an automatic server request (milliseconds).
    public var debounceMilliseconds: Int
    /// Deadline of the pending automatic request, if one is armed.
    private var pendingAutoDeadline: Int?
    /// Esc dismissed the popup; identifier typing stays quiet until
    /// the next explicit trigger character (`.`/server trigger) or a
    /// manual invoke.
    private var isSuppressed = false

    public init(debounceMilliseconds: Int = 300) {
        self.debounceMilliseconds = max(0, debounceMilliseconds)
    }

    /// Whether an automatic request is waiting for its debounce.
    public var hasPendingAutoRequest: Bool { pendingAutoDeadline != nil }

    /// Deadline of the pending automatic request (milliseconds).
    public var pendingAutoDeadlineMilliseconds: Int? { pendingAutoDeadline }

    /// Whether identifier typing is suppressed after a dismissal.
    public var isDismissalSuppressed: Bool { isSuppressed }

    // MARK: - Events

    /// A text insertion. Only the last inserted character decides the
    /// trigger (identifier char, `.`, or an advertised server trigger
    /// character).
    public mutating func inserted(
        _ text: String,
        at nowMilliseconds: Int,
        conditions: CompletionTriggerConditions
    ) -> CompletionTriggerDecision {
        pendingAutoDeadline = nil
        guard let character = text.last else { return .none }
        guard conditions.isEligibleForAuto else { return .none }

        let isTrigger = Self.isExplicitTriggerCharacter(
            character, serverTriggerCharacters: conditions.triggerCharacters)
        let isIdentifier = Self.isIdentifierCharacter(character)

        if conditions.isSessionActive {
            if isTrigger {
                isSuppressed = false
                return scheduleAuto(at: nowMilliseconds)
            }
            if isIdentifier {
                return .refilter
            }
            return .dismiss
        }

        if isSuppressed {
            guard isTrigger else { return .none }
            isSuppressed = false
            return scheduleAuto(at: nowMilliseconds)
        }
        guard isIdentifier || isTrigger else { return .none }
        return scheduleAuto(at: nowMilliseconds)
    }

    /// A backward/forward deletion. Deletes locally refilter an open
    /// session; they never issue a server request.
    public mutating func deletedBackward(
        at nowMilliseconds: Int,
        conditions: CompletionTriggerConditions
    ) -> CompletionTriggerDecision {
        _ = nowMilliseconds
        pendingAutoDeadline = nil
        guard conditions.isEligibleForAuto else { return .none }
        return conditions.isSessionActive ? .refilter : .none
    }

    /// Any other document/selection change (caret movement, undo,
    /// multi-character replacement): cancel the pending debounce and
    /// dismiss an open session.
    public mutating func cursorMoved(
        conditions: CompletionTriggerConditions
    ) -> CompletionTriggerDecision {
        pendingAutoDeadline = nil
        guard conditions.isSessionActive else { return .none }
        return .dismiss
    }

    /// Manual invoke (Ctrl+Space): requests immediately whenever the
    /// document/server conditions allow it, regardless of the last
    /// typed character, and clears dismissal suppression.
    public mutating func manual(
        at nowMilliseconds: Int,
        conditions: CompletionTriggerConditions
    ) -> CompletionTriggerDecision {
        _ = nowMilliseconds
        pendingAutoDeadline = nil
        guard conditions.isEligibleForAuto else { return .none }
        isSuppressed = false
        return .requestManual
    }

    /// The debounce timer fired. Requests only when the deadline has
    /// passed and the conditions still hold; an early firing leaves
    /// the pending request armed.
    public mutating func timerFired(
        at nowMilliseconds: Int,
        conditions: CompletionTriggerConditions
    ) -> CompletionTriggerDecision {
        guard let deadline = pendingAutoDeadline else { return .none }
        guard nowMilliseconds >= deadline else { return .none }
        guard conditions.isEligibleForAuto else {
            pendingAutoDeadline = nil
            return .none
        }
        pendingAutoDeadline = nil
        return .requestAuto
    }

    /// Esc dismissed the popup: suppress identifier auto-triggers
    /// until the next explicit trigger character or manual invoke.
    public mutating func suppressAfterDismissal() {
        pendingAutoDeadline = nil
        isSuppressed = true
    }

    /// Clears all state (document switch / accept).
    public mutating func reset() {
        pendingAutoDeadline = nil
        isSuppressed = false
    }

    // MARK: - Character classification

    /// Identifier character used by triggers, word replacement and
    /// local refilter queries: letters, numbers and underscore.
    public static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    /// Characters that force a fresh server request even while a
    /// session is already open: `.` plus the server's advertised
    /// completion trigger characters.
    public static func isExplicitTriggerCharacter(
        _ character: Character,
        serverTriggerCharacters: [String]
    ) -> Bool {
        if character == "." { return true }
        let text = String(character)
        return serverTriggerCharacters.contains(text)
    }

    private mutating func scheduleAuto(at nowMilliseconds: Int) -> CompletionTriggerDecision {
        let deadline = nowMilliseconds + debounceMilliseconds
        pendingAutoDeadline = deadline
        return .scheduleAuto(deadlineMilliseconds: deadline)
    }
}

/// Inputs that gate automatic and manual completion requests.
public struct CompletionTriggerConditions: Equatable {
    public var isRemote: Bool
    public var isPreview: Bool
    public var isServerReady: Bool
    public var hasError: Bool
    /// A completion session is open OR a request is pending; typing
    /// then refilters locally instead of re-querying.
    public var isSessionActive: Bool
    /// `completionProvider.triggerCharacters` from the server's
    /// negotiated capabilities (empty when absent).
    public var triggerCharacters: [String]

    public init(
        isRemote: Bool = true,
        isPreview: Bool = false,
        isServerReady: Bool = true,
        hasError: Bool = false,
        isSessionActive: Bool = false,
        triggerCharacters: [String] = []
    ) {
        self.isRemote = isRemote
        self.isPreview = isPreview
        self.isServerReady = isServerReady
        self.hasError = hasError
        self.isSessionActive = isSessionActive
        self.triggerCharacters = triggerCharacters
    }

    /// Auto and manual requests are both gated on a remote, non-preview
    /// document with a ready server and no recorded failure.
    public var isEligibleForAuto: Bool {
        isRemote && !isPreview && isServerReady && !hasError
    }
}

/// What the controller should do after one planner input.
public enum CompletionTriggerDecision: Equatable {
    case none
    case scheduleAuto(deadlineMilliseconds: Int)
    case requestAuto
    case requestManual
    case refilter
    case dismiss
}

// MARK: - Word range and refilter query

/// Identifier span at the caret used for replacement on accept and
/// for the engine's local `CompletionSession.refilter` query.
public enum CompletionWordRange {
    /// The replacement range is the contiguous identifier run that
    /// includes the caret on both sides. Caret mid-word replaces the
    /// whole word (never duplicating the suffix), caret at the word
    /// start covers the word, caret after `.` has no identifier
    /// characters adjacent and yields the empty span at the caret, and
    /// inside a string only identifier characters are covered — quote
    /// characters are never consumed.
    public static func replacementRange(
        in text: String,
        caretCharacterIndex: Int
    ) -> Range<Int> {
        let characters = Array(text)
        guard !characters.isEmpty else { return 0..<0 }
        let caret = max(0, min(caretCharacterIndex, characters.count))
        var lower = caret
        while lower > 0, CompletionTriggerPlanner.isIdentifierCharacter(characters[lower - 1]) {
            lower -= 1
        }
        var upper = caret
        while upper < characters.count,
              CompletionTriggerPlanner.isIdentifierCharacter(characters[upper]) {
            upper += 1
        }
        return lower..<upper
    }

    /// Query typed before the caret for local fuzzy refiltering: the
    /// contiguous identifier characters immediately before the caret
    /// (empty after `.` or whitespace).
    public static func query(in text: String, caretCharacterIndex: Int) -> String {
        let characters = Array(text)
        let caret = max(0, min(caretCharacterIndex, characters.count))
        var start = caret
        while start > 0, CompletionTriggerPlanner.isIdentifierCharacter(characters[start - 1]) {
            start -= 1
        }
        guard start < caret else { return "" }
        return String(characters[start..<caret])
    }
}

// MARK: - LSP position and accept planning

/// 0-based LSP line/UTF-16 character conversion from the editor's
/// Character caret index. BMP code at the caret is exact; UTF-16
/// characters outside the BMP count two units, matching LSP.
public enum CompletionLspPosition {
    public static func position(
        in text: String,
        caretCharacterIndex: Int
    ) -> (line: Int, character: Int) {
        let characters = Array(text)
        let caret = max(0, min(caretCharacterIndex, characters.count))
        var line = 0
        var utf16Offset = 0
        for index in 0..<caret {
            let character = characters[index]
            if character == "\n" {
                line += 1
                utf16Offset = 0
            } else {
                utf16Offset += String(character).utf16.count
            }
        }
        return (line, utf16Offset)
    }
}

/// One accept edit: the identifier span to replace and the
/// snippet-expanded text to insert. Ranges are Character offsets for
/// the editor model plus Unicode-scalar offsets for the document's
/// `replaceRange` authority.
public struct CompletionAcceptPlan: Equatable {
    public var characterRange: Range<Int>
    public var scalarRange: Range<Int>
    public var replacement: String
}

public enum CompletionAcceptPlanner {
    /// Plans replacing only the identifier word at the caret with the
    /// snippet-expanded insertion text. A common prefix already typed
    /// is inside the replacement range, so it is never duplicated.
    public static func plan(
        text: String,
        caretCharacterIndex: Int,
        insertionText: String
    ) -> CompletionAcceptPlan {
        let characters = Array(text)
        let characterRange = CompletionWordRange.replacementRange(
            in: text, caretCharacterIndex: caretCharacterIndex)
        let scalarRange = scalarOffset(forCharacterOffset: characterRange.lowerBound, in: characters)
            ..< scalarOffset(forCharacterOffset: characterRange.upperBound, in: characters)
        let replacement = SnippetExpander.expandedText(insertionText)
        return CompletionAcceptPlan(
            characterRange: characterRange,
            scalarRange: scalarRange,
            replacement: replacement)
    }

    /// Applies a plan to the document as one standalone undo step
    /// (any pending typing group is flushed first) and leaves the
    /// caret immediately after the inserted text.
    @MainActor
    @discardableResult
    public static func apply(
        _ plan: CompletionAcceptPlan,
        to document: NativeEditorDocument
    ) throws -> HandleOutcome {
        try apply(
            scalarRange: plan.scalarRange, replacement: plan.replacement, to: document)
    }

    /// Applies a scalar-range replacement as one standalone undo step
    /// (flushing any pending typing group first).
    @MainActor
    @discardableResult
    public static func apply(
        scalarRange: Range<Int>,
        replacement: String,
        to document: NativeEditorDocument
    ) throws -> HandleOutcome {
        document.flushUndoGroup()
        return try document.replaceRange(scalarRange, with: replacement)
    }

    /// Character offset → Unicode-scalar offset in `characters`.
    public static func scalarOffset(
        forCharacterOffset offset: Int,
        in characters: [Character]
    ) -> Int {
        let clamped = max(0, min(offset, characters.count))
        var total = 0
        for index in 0..<clamped {
            total += characters[index].unicodeScalars.count
        }
        return total
    }
}

// MARK: - Popup key routing

/// Popup-owned key commands when the completion popup is visible.
public enum CompletionPopupKeyAction: Equatable {
    case moveUp
    case moveDown
    case accept
    case dismiss
}

/// Pure precedence table shared by the Vim route planner and the
/// plain editor dispatch so both modes popup-wins identically: while
/// the popup is visible Up/Down navigate, Enter/Tab accept and Esc
/// dismisses only the popup; every other key falls through to the
/// existing routing (printable/backspace insert/delete normally and
/// the document-change hook refilters locally).
public enum CompletionPopupKeyPlanner {
    public static func keyCommand(
        _ action: EditorKeyAction,
        popupVisible: Bool
    ) -> CompletionPopupKeyAction? {
        guard popupVisible else { return nil }
        switch action {
        case .moveUp: return .moveUp
        case .moveDown: return .moveDown
        default: return nil
        }
    }

    public static func insertText(
        _ text: String,
        popupVisible: Bool
    ) -> CompletionPopupKeyAction? {
        guard popupVisible else { return nil }
        if text == "\n" || text == "\r" || text == "\r\n" || text == "\t" {
            return .accept
        }
        if text == "\u{1B}" { return .dismiss }
        return nil
    }

    public static func escapePress(
        charactersIgnoringModifiers: String,
        isControl: Bool,
        popupVisible: Bool
    ) -> CompletionPopupKeyAction? {
        guard popupVisible else { return nil }
        if charactersIgnoringModifiers == "\u{1B}" { return .dismiss }
        if isControl && charactersIgnoringModifiers == "[" { return .dismiss }
        return nil
    }
}
