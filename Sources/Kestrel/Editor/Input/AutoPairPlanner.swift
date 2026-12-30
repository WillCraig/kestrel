import Foundation
import KestrelSyntax

/// What the editor should do for one typed character or Backspace when
/// bracket/quote auto-pairing is considered (office-appliance P1).
public enum AutoPairDecision: Equatable {
    /// Insert `open` + `close` as one edit and leave the caret between them.
    case insertPair(open: Character, close: Character)
    /// The typed character is the configured closer for a pair and the
    /// character right after the caret is that same closer: move the caret
    /// past it with no edit and no undo entry.
    case overtypeClose
    /// Backspace with the caret between an empty configured pair: delete
    /// both characters as one edit.
    case deletePair
    /// Normal editor behaviour.
    case plain
}

/// Inputs snapshot for one auto-pair decision. Every field is plain value
/// state so the planner stays free of view/UIKit dependencies.
public struct AutoPairContext: Equatable {
    /// Primary selection is collapsed (no selected range).
    public var selectionIsEmpty: Bool
    /// A single collapsed caret: no column selection or extra ranges.
    public var caretOnly: Bool
    /// Character immediately before the caret, if any.
    public var characterBefore: Character?
    /// Character immediately after the caret, if any.
    public var characterAfter: Character?
    /// IME marked-text composition is active.
    public var isComposing: Bool
    /// Language pair table (`LanguageEditConfig.autoCloseFor`); nil for an
    /// unknown/untitled path, which disables pairing.
    public var config: LanguageEditConfig?

    public init(
        selectionIsEmpty: Bool = true,
        caretOnly: Bool = true,
        characterBefore: Character? = nil,
        characterAfter: Character? = nil,
        isComposing: Bool = false,
        config: LanguageEditConfig? = nil
    ) {
        self.selectionIsEmpty = selectionIsEmpty
        self.caretOnly = caretOnly
        self.characterBefore = characterBefore
        self.characterAfter = characterAfter
        self.isComposing = isComposing
        self.config = config
    }
}

/// Pure planner for bracket/quote auto-pairing (office-appliance P1).
///
/// The pair table is never duplicated here: every open/close lookup asks
/// `LanguageEditConfig.autoCloseFor` (resolved per document path by
/// `editConfigForPath`), so Rust's dropped `'` pairing and any future
/// language table changes flow through automatically.
public enum AutoPairPlanner {

    /// Plans one typed insertion. Multi-character/multi-scalar text, a
    /// non-empty selection, an active composition, column selection and
    /// unknown paths all return `.plain` so the caller keeps its existing
    /// insertion path unchanged.
    public static func planInsertion(
        _ text: String,
        context: AutoPairContext
    ) -> AutoPairDecision {
        guard !context.isComposing,
            context.selectionIsEmpty,
            context.caretOnly,
            let config = context.config
        else { return .plain }
        guard text.count == 1, text.unicodeScalars.count == 1,
            let typed = text.first
        else { return .plain }

        // Typing a configured closer directly before the same closer
        // overtypes it instead of inserting a duplicate.
        if context.characterAfter == typed, isCloser(typed, in: config) {
            return .overtypeClose
        }

        guard let close = config.autoCloseFor(typed) else { return .plain }
        // Apostrophe/quote guard: a quote directly before an alphanumeric
        // is a contraction or lifetime, not the start of a quoted string.
        if typed == close, let next = context.characterAfter,
            next.isLetter || next.isNumber
        {
            return .plain
        }
        return .insertPair(open: typed, close: close)
    }

    /// Plans Backspace. Only a caret between the open and close of an
    /// empty configured pair deletes both characters; everything else
    /// stays on the normal Backspace path.
    public static func planBackspace(context: AutoPairContext) -> AutoPairDecision {
        guard !context.isComposing,
            context.selectionIsEmpty,
            context.caretOnly,
            let config = context.config,
            let before = context.characterBefore,
            let after = context.characterAfter,
            let close = config.autoCloseFor(before),
            close == after
        else { return .plain }
        return .deletePair
    }

    /// Whether `character` closes a pair configured in `config`.
    /// `LanguageEditConfig` only exposes the forward `autoCloseFor` query,
    /// so probe the printable ASCII openers and let the config decide —
    /// no pairing knowledge lives in the app.
    private static func isCloser(
        _ character: Character,
        in config: LanguageEditConfig
    ) -> Bool {
        for value in UInt32(0x21)...UInt32(0x7E) {
            guard let scalar = UnicodeScalar(value) else { continue }
            if let close = config.autoCloseFor(Character(scalar)), close == character {
                return true
            }
        }
        return false
    }
}
