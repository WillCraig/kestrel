import UIKit

/// Code-editor input traits for `MetalEditorView` (issue #4).
///
/// The editor is a code surface, not prose: autocorrection, smart
/// punctuation and autocapitalisation would rewrite code as the user
/// types it (turning `"don't"` into a curly quote inside a string, or
/// `cmd-z` into `Cmd-Z` mid-identifier). All of them stay off, for
/// the software keyboard, dictation and predictive bar alike.
/// Dictation itself is unaffected: it delivers text through
/// `UITextInput` like any other insertion, and lands verbatim.
///
/// The traits are read-only from the system's point of view — the
/// setters deliberately discard, mirroring `inputDelegate`'s
/// predecessors in this view.
extension MetalEditorView: UITextInputTraits {
    public var autocorrectionType: UITextAutocorrectionType {
        get { .no }
        set {}
    }

    public var spellCheckingType: UITextSpellCheckingType {
        get { .no }
        set {}
    }

    public var smartQuotesType: UITextSmartQuotesType {
        get { .no }
        set {}
    }

    public var smartDashesType: UITextSmartDashesType {
        get { .no }
        set {}
    }

    public var smartInsertDeleteType: UITextSmartInsertDeleteType {
        get { .no }
        set {}
    }

    public var autocapitalizationType: UITextAutocapitalizationType {
        get { .none }
        set {}
    }

    public var textContentType: UITextContentType? {
        get { nil }
        set {}
    }

    public var keyboardType: UIKeyboardType {
        get { .default }
        set {}
    }

    public var keyboardAppearance: UIKeyboardAppearance {
        // Matches the dark editor theme (`kestrelNight`).
        get { .dark }
        set {}
    }
}
