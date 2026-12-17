import Foundation

/// A pending vimrc load request: the representable applies it to
/// its `MetalEditorView` when it next updates (the view owns the
/// engine handle) and writes the parse diagnostics back.
public struct VimrcLoadRequest: Equatable {
    public var id: UUID
    /// The vimrc text to load, or nil to reset to Will's shipped
    /// defaults.
    public var text: String?

    public init(id: UUID = UUID(), text: String?) {
        self.id = id
        self.text = text
    }

    public var isReset: Bool { text == nil }
}

/// Observable Vim UI state for SwiftUI (issue #16): mode indicator,
/// `showcmd`, the Which-Key popup, the ex/search cmdline display,
/// the output list, and the Vim settings (enabled toggle — default
/// ON, persisted — plus vimrc parse warnings).
///
/// The UIKit view owns the engine; this object only mirrors what
/// the status chrome renders. `feedKeyHandler` is installed by the
/// representable so popup choices and dismissals feed keys back.
public final class VimUIState: ObservableObject {
    /// UserDefaults key for the Vim on/off setting.
    public static let enabledDefaultsKey = "kestrel.vim.enabled"

    @Published public var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Self.enabledDefaultsKey) }
    }

    @Published public private(set) var mode: VimMode = .normal
    /// Engine options in force (`options` status object, issue
    /// #41): number/relativenumber/wrap/scrolloff/timeouts.
    @Published public private(set) var vimOptions = VimOptions()
    /// `-- NORMAL --` etc. Empty when `showmode` is off or Vim is off.
    @Published public private(set) var modeIndicatorText: String = ""
    /// Pending count/operator/keys (`showcmd`), trimmed for display.
    @Published public private(set) var showcmdText: String = ""
    /// Search match position (`1 of 12`, issue #51) for the status
    /// bar; empty when there is no countable current match.
    @Published public private(set) var searchCountText: String = ""
    /// Full cmdline display (`:wq`, `/pat`) while ex/search is open.
    @Published public private(set) var cmdlineDisplayText: String?
    @Published public private(set) var modified: Bool = false
    @Published public private(set) var whichKeyHints: [VimWhichKeyHint] = []
    @Published public private(set) var showWhichKeyPopup: Bool = false
    @Published public private(set) var outputTitle: String?
    @Published public private(set) var outputLines: [String] = []
    @Published public private(set) var vimrcWarnings: [VimDiagnostic] = []
    @Published public private(set) var vimrcRequest: VimrcLoadRequest?

    /// Feeds a key to the owning editor view. Set by the
    /// representable; nil when no editor is mounted.
    public var feedKeyHandler: ((VimKey) -> Bool)?

    private let defaults: UserDefaults
    private var whichKeyWorkItem: DispatchWorkItem?
    /// Last non-empty search pattern seen (the `/` register's
    /// shell mirror): after the cmdline closes, `n`/`N` landings
    /// still report their match ordinal against it (issue #51).
    private var lastSearchPattern: String?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Default ON (issue #16): only an explicit stored `false`
        // turns Vim off.
        isEnabled = defaults.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true
    }

    /// Whether the Which-Key popup should appear for a snapshot:
    /// a mapping prefix is pending (the leader was pressed) and the
    /// core has hints for the next key. The delay itself is applied
    /// by `apply` scheduling; this is the pure visibility rule.
    public static func shouldShowWhichKey(
        pendingKeys: String,
        hints: [VimWhichKeyHint]
    ) -> Bool {
        !pendingKeys.isEmpty && !hints.isEmpty
    }

    /// Status-bar search count text for one snapshot (issue #51;
    /// regex patterns also count since issue #100): the live
    /// cmdline pattern when present, otherwise the last
    /// submitted pattern (remembered in `lastSearchPattern`, which
    /// this updates from any non-empty live pattern). Pure apart
    /// from that documented remember step.
    public static func searchCountText(
        lastSearchPattern: inout String?,
        snapshot: VimSnapshot
    ) -> String {
        let pattern: String
        if let live = snapshot.searchInput?.text {
            // A live (even empty) cmdline pattern wins over the
            // remembered one; only non-empty text replaces it.
            if !live.isEmpty { lastSearchPattern = live }
            pattern = live
        } else {
            pattern = lastSearchPattern ?? ""
        }
        guard !pattern.isEmpty else { return "" }
        return VimSearchCountPlanner.matchCount(
            pattern: pattern,
            text: snapshot.text,
            incsearchRange: snapshot.incsearchRange,
            cursorScalarOffset: snapshot.cursor)?.displayText ?? ""
    }

    /// Applies a fresh engine snapshot to the chrome. Which-Key is
    /// scheduled after the core's delay (200 ms in Will's config)
    /// and dismissed as soon as the prefix resolves or Esc leaves
    /// the pending state.
    public func apply(snapshot: VimSnapshot) {
        mode = snapshot.mode
        vimOptions = snapshot.options
        modified = snapshot.modified
        modeIndicatorText = isEnabled && snapshot.showMode ? snapshot.mode.indicatorText : ""
        showcmdText = isEnabled && snapshot.showCmd
            ? snapshot.showcmdText.trimmingCharacters(in: .whitespaces)
            : ""
        cmdlineDisplayText = snapshot.cmdline?.displayText
        searchCountText = isEnabled
            ? Self.searchCountText(
                lastSearchPattern: &lastSearchPattern, snapshot: snapshot)
            : ""

        whichKeyHints = snapshot.whichKeyHints
        let shouldShow = isEnabled
            && Self.shouldShowWhichKey(
                pendingKeys: snapshot.pendingKeys, hints: snapshot.whichKeyHints)
        whichKeyWorkItem?.cancel()
        whichKeyWorkItem = nil
        guard shouldShow else {
            showWhichKeyPopup = false
            return
        }
        if showWhichKeyPopup { return }
        let delay = DispatchTime.now() + .milliseconds(max(0, snapshot.whichKeyDelayMs))
        let work = DispatchWorkItem { [weak self] in
            self?.showWhichKeyPopup = true
        }
        whichKeyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: delay, execute: work)
    }

    /// Feeds a key through the owning view (Which-Key choices,
    /// popup dismissal). Returns whether a view handled it.
    @discardableResult
    public func feed(_ key: VimKey) -> Bool {
        feedKeyHandler?(key) ?? false
    }

    /// Dismisses the Which-Key popup (Esc or a choice). The engine
    /// receives the Esc/choice key itself via `feed`.
    public func dismissWhichKeyPopup() {
        whichKeyWorkItem?.cancel()
        whichKeyWorkItem = nil
        showWhichKeyPopup = false
    }

    /// Shows a listing in the output panel (registers, history,
    /// mappings, engine messages).
    public func showOutput(title: String, lines: [String]) {
        outputTitle = title
        outputLines = lines
    }

    public func dismissOutput() {
        outputTitle = nil
        outputLines = []
    }

    /// Records a one-line engine message in the output panel.
    public func showMessage(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            dismissOutput()
            return
        }
        showOutput(
            title: "Output",
            lines: message.components(separatedBy: "\n"))
    }

    /// Requests loading a vimrc text into the engine (applied by
    /// the representable). Diagnostics come back via
    /// `reportVimrcDiagnostics`.
    public func requestVimrcLoad(text: String) {
        vimrcWarnings = []
        vimrcRequest = VimrcLoadRequest(text: text)
    }

    /// Requests resetting to Will's shipped defaults.
    public func requestVimrcReset() {
        vimrcWarnings = []
        vimrcRequest = VimrcLoadRequest(text: nil)
    }

    public func reportVimrcDiagnostics(_ diagnostics: [VimDiagnostic]) {
        vimrcWarnings = diagnostics
    }
}
