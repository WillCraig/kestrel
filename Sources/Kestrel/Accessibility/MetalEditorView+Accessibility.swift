import UIKit
import os

/// VoiceOver, contrast and motion support for `MetalEditorView`
/// (issue #5). The decisions — line wording, rotor landing
/// spots, announcement text — are pure functions in
/// `EditorAccessibilityPlanner`/`TextSymbolExtractor`; this file
/// is the UIKit glue: `UIAccessibilityReadingContent` for
/// line-by-line reading, Diagnostics/Symbols custom rotors and
/// actions, announcements, the automatic high-contrast theme,
/// and the Reduce Motion check the pointer momentum consults.
///
/// Storage added for this work lives in `MetalEditorView.swift`
/// next to the #4/#7 state, following the established pattern.
/// Additive integration note (issue #5 PR): `MetalEditorView`
/// gains `diagnostics`/`externalSymbols` properties, the
/// Increase-Contrast theme swap, and one call to
/// `installAccessibilitySupport()` from its initializer.
extension MetalEditorView {
    /// Whether momentum scrolling must stay off: the test seam
    /// when set, the system Reduce Motion setting otherwise.
    var reduceMotionEnabled: Bool {
        accessibilityReduceMotionOverride ?? UIAccessibility.isReduceMotionEnabled
    }

    /// Installs the block-based rotor/action providers and the
    /// contrast observer. Blocks (rather than stored arrays) so
    /// the system always sees the current diagnostics/symbols —
    /// they are rebuilt per query from cached state, never
    /// maintained as a second copy. Called once from `init`.
    func installAccessibilitySupport() {
        // Reading, not a button: VoiceOver pages through lines,
        // and the page-turn trait is what enables continuous
        // reading with `UIAccessibilityReadingContent`.
        accessibilityTraits.formUnion(.causesPageTurn)
        accessibilityCustomRotorsBlock = { [weak self] in
            self?.makeEditorAccessibilityRotors()
        }
        accessibilityCustomActionsBlock = { [weak self] in
            self?.makeEditorAccessibilityActions()
        }
        // Increase Contrast toggled live swaps the theme without
        // a relaunch (iOS 17 trait-change registration; the
        // deprecated traitCollectionDidChange override is not
        // used). The handler references the view through the
        // registration's own self parameter, and the token is
        // retained in `accessibilityTraitRegistration`.
        accessibilityTraitRegistration = registerForTraitChanges(
            [UITraitAccessibilityContrast.self]
        ) { (view: MetalEditorView, _: UITraitCollection) in
            view.applySystemContrastTheme()
        }
        applySystemContrastTheme()
        // Stored custom-actions array for systems that read the
        // property rather than the block (see the note in
        // `updateAccessibility` for why this is not per-keystroke).
        accessibilityCustomActions = makeEditorAccessibilityActions()
        updateAccessibility()
    }

    /// Applies the theme for the current contrast trait, unless
    /// the host set a theme explicitly — an explicit choice (a
    /// future theme picker) must not be silently overridden when
    /// the user toggles Increase Contrast.
    func applySystemContrastTheme() {
        guard !themeSetExplicitly else { return }
        let resolved = EditorAccessibilityThemeResolver.theme(
            accessibilityContrast: traitCollection.accessibilityContrast)
        guard resolved.background != theme.background
            || resolved.foreground != theme.foreground
            || resolved.caret != theme.caret
            || resolved.selection != theme.selection
        else { return }
        applyingSystemTheme = true
        theme = resolved
        applyingSystemTheme = false
    }

    /// Diagnostics were replaced: refresh the spoken value and
    /// announce if the problem count grew or cleared (the planner
    /// decides; same-count republishes stay silent so a language
    /// server typing along cannot talk over the user).
    func handleEditorDiagnosticsChanged(oldValue: [EditorDiagnostic]) {
        updateAccessibility()
        accessibilityCustomActions = makeEditorAccessibilityActions()
        guard let announcement = EditorAccessibilityPlanner.changeAnnouncement(
            old: oldValue, new: diagnostics, in: text)
        else { return }
        accessibilityAnnouncer.announce(
            announcement.message,
            priority: announcement.isUrgent ? .high : .normal)
    }

    /// The symbols the Symbols rotor/runs navigate: externally
    /// supplied ones when a bridge has provided them, otherwise
    /// extracted from the text (cached per text version, like the
    /// UTF-16 map — extraction is signposted and off the frame
    /// path).
    func resolvedSymbols() -> [EditorSymbol] {
        if let externalSymbols { return externalSymbols }
        let key = documentBufferKey()
        if let cachedAccessibilitySymbolKey, cachedAccessibilitySymbolKey == key,
           let cached = cachedAccessibilitySymbols {
            return cached
        }
        let interval = accessibilitySignposter.beginInterval("SymbolExtract")
        let symbols = TextSymbolExtractor.symbols(in: text)
        accessibilitySignposter.endInterval("SymbolExtract", interval)
        cachedAccessibilitySymbols = symbols
        cachedAccessibilitySymbolKey = key
        return symbols
    }

    /// Document lines, cached per buffer identity for the
    /// ReadingContent queries VoiceOver makes during touch
    /// exploration.
    func accessibilityLines() -> [EditorFrameBuilder.TextLine] {
        let key = documentBufferKey()
        if let cachedAccessibilityLinesKey, cachedAccessibilityLinesKey == key,
           let cached = cachedAccessibilityLines {
            return cached
        }
        let lines = builder.splitLines(text)
        cachedAccessibilityLines = lines
        cachedAccessibilityLinesKey = key
        return lines
    }

    // MARK: - Jumps (rotor targets, custom actions, keys)

    /// Moves the caret to select `charRange`, scrolls it into
    /// view, and returns the UTF-16 range for rotor results.
    private func jump(toCharRange charRange: Range<Int>) -> Range<Int> {
        let count = text.count
        let lower = max(0, min(charRange.lowerBound, count))
        let upper = max(lower, min(charRange.upperBound, count))
        if foldMap.hasFolds {
            if lower < count {
                let (line, _) = builder.lineAndCharacterColumn(
                    forCharIndex: lower, in: text)
                _ = revealFoldForLine(line)
            }
            if upper > lower {
                let (line, _) = builder.lineAndCharacterColumn(
                    forCharIndex: upper - 1, in: text)
                _ = revealFoldForLine(line)
            }
        }
        applyCaretSelection(index: upper, anchor: lower)
        revealCharIndexInViewport(lower)
        return lower..<upper
    }

    /// Jumps to a diagnostic, selects its range, and speaks it.
    /// Used by the custom actions and keyboard commands; the
    /// rotor path jumps silently because VoiceOver reads the
    /// returned target range itself.
    func jumpToDiagnostic(_ diagnostic: EditorDiagnostic) {
        _ = jump(toCharRange: diagnostic.charRange)
        accessibilityAnnouncer.announce(
            diagnostic.spokenDescription(in: text),
            priority: diagnostic.severity == .error ? .high : .normal)
    }

    /// Jumps to a symbol (selecting its name) and speaks it.
    func jumpToSymbol(_ symbol: EditorSymbol) {
        _ = jump(toCharRange: symbol.charRange)
        accessibilityAnnouncer.announce(
            symbol.spokenDescription(in: text), priority: .normal)
    }

    /// Next diagnostic from the caret (wrapping), announced; with
    /// no diagnostics, says so instead of failing silently.
    public func goToNextDiagnostic() {
        guard let diagnostic = EditorAccessibilityPlanner.nextDiagnostic(
            afterCharIndex: caretCharIndex, in: diagnostics)
        else {
            accessibilityAnnouncer.announce("No diagnostics.", priority: .normal)
            return
        }
        jumpToDiagnostic(diagnostic)
    }

    /// Previous diagnostic from the caret (wrapping), announced.
    /// The reference is the selection's start, not the caret: a
    /// jumped-to diagnostic leaves the caret at its end, and
    /// "previous" from there must move on, not re-land (see the
    /// planner's note).
    public func goToPreviousDiagnostic() {
        guard let diagnostic = EditorAccessibilityPlanner.previousDiagnostic(
            beforeCharIndex: selectedRange.lowerBound, in: diagnostics)
        else {
            accessibilityAnnouncer.announce("No diagnostics.", priority: .normal)
            return
        }
        jumpToDiagnostic(diagnostic)
    }

    /// Next declared symbol from the caret (wrapping), announced.
    public func goToNextSymbol() {
        guard let symbol = EditorAccessibilityPlanner.nextSymbol(
            afterCharIndex: caretCharIndex, in: resolvedSymbols())
        else {
            accessibilityAnnouncer.announce("No symbols.", priority: .normal)
            return
        }
        jumpToSymbol(symbol)
    }

    /// Previous declared symbol from the caret (wrapping), announced.
    public func goToPreviousSymbol() {
        guard let symbol = EditorAccessibilityPlanner.previousSymbol(
            beforeCharIndex: selectedRange.lowerBound, in: resolvedSymbols())
        else {
            accessibilityAnnouncer.announce("No symbols.", priority: .normal)
            return
        }
        jumpToSymbol(symbol)
    }

    // MARK: - Custom actions (VoiceOver swipe up/down list)

    @objc func accessibilityNextDiagnostic() { goToNextDiagnostic() }
    @objc func accessibilityPreviousDiagnostic() { goToPreviousDiagnostic() }
    @objc func accessibilityNextSymbol() { goToNextSymbol() }
    @objc func accessibilityPreviousSymbol() { goToPreviousSymbol() }

    /// Actions for the current state: diagnostics actions only
    /// when problems exist, symbol actions only when the document
    /// declares something — an empty Actions list item that does
    /// nothing but say "No diagnostics" is noise on every focus.
    func makeEditorAccessibilityActions() -> [UIAccessibilityCustomAction] {
        var actions: [UIAccessibilityCustomAction] = []
        if !diagnostics.isEmpty {
            actions.append(UIAccessibilityCustomAction(
                name: "Next Diagnostic", target: self,
                selector: #selector(accessibilityNextDiagnostic)))
            actions.append(UIAccessibilityCustomAction(
                name: "Previous Diagnostic", target: self,
                selector: #selector(accessibilityPreviousDiagnostic)))
        }
        if !resolvedSymbols().isEmpty {
            actions.append(UIAccessibilityCustomAction(
                name: "Next Symbol", target: self,
                selector: #selector(accessibilityNextSymbol)))
            actions.append(UIAccessibilityCustomAction(
                name: "Previous Symbol", target: self,
                selector: #selector(accessibilityPreviousSymbol)))
        }
        return actions
    }

    // MARK: - Custom rotors (Diagnostics / Symbols)

    /// VoiceOver rotors (two-finger rotate) for the current
    /// state. A rotor exists only when it has somewhere to go.
    func makeEditorAccessibilityRotors() -> [UIAccessibilityCustomRotor] {
        var rotors: [UIAccessibilityCustomRotor] = []
        if !diagnostics.isEmpty {
            rotors.append(UIAccessibilityCustomRotor(
                name: "Diagnostics",
                itemSearch: { [weak self] predicate in
                    self?.diagnosticsRotorResult(predicate: predicate)
                }))
        }
        if !resolvedSymbols().isEmpty {
            rotors.append(UIAccessibilityCustomRotor(
                name: "Symbols",
                itemSearch: { [weak self] predicate in
                    self?.symbolsRotorResult(predicate: predicate)
                }))
        }
        return rotors
    }

    /// The char range of the rotor item the system says we are
    /// currently on (`predicate.currentItem`), if it handed back
    /// one of our own `EditorTextRange`s. Rotor searches must be
    /// relative to this item — the caret sits at its end after a
    /// jump, which would make "previous" a no-op loop.
    private func rotorCurrentCharRange(
        _ predicate: UIAccessibilityCustomRotorSearchPredicate
    ) -> Range<Int>? {
        // `currentItem` is imported as non-optional, but the
        // system hands the search a nil item when the rotor first
        // engages — a KVC read keeps that nil from trapping on an
        // implicitly-unwrapped bridge.
        guard let current = predicate.value(forKey: "currentItem")
                as? UIAccessibilityCustomRotorItemResult,
              let range = current.targetRange as? EditorTextRange
        else {
            return nil
        }
        return charIndex(forUTF16Offset: range.startOffset16) ..<
            charIndex(forUTF16Offset: range.endOffset16)
    }

    /// Reference index for a rotor search: next moves past the
    /// current item's start (or the caret), previous moves before
    /// it (or the selection's start).
    private func rotorReference(
        direction: UIAccessibilityCustomRotor.Direction,
        current: Range<Int>?
    ) -> Int {
        if let current { return current.lowerBound }
        return direction == .next ? caretCharIndex : selectedRange.lowerBound
    }

    private func diagnosticsRotorResult(
        predicate: UIAccessibilityCustomRotorSearchPredicate
    ) -> UIAccessibilityCustomRotorItemResult? {
        let reference = rotorReference(
            direction: predicate.searchDirection,
            current: rotorCurrentCharRange(predicate))
        let diagnostic = predicate.searchDirection == .next
            ? EditorAccessibilityPlanner.nextDiagnostic(
                afterCharIndex: reference, in: diagnostics)
            : EditorAccessibilityPlanner.previousDiagnostic(
                beforeCharIndex: reference, in: diagnostics)
        guard let diagnostic else { return nil }
        return rotorResult(forCharRange: diagnostic.charRange)
    }

    private func symbolsRotorResult(
        predicate: UIAccessibilityCustomRotorSearchPredicate
    ) -> UIAccessibilityCustomRotorItemResult? {
        let reference = rotorReference(
            direction: predicate.searchDirection,
            current: rotorCurrentCharRange(predicate))
        let symbols = resolvedSymbols()
        let symbol = predicate.searchDirection == .next
            ? EditorAccessibilityPlanner.nextSymbol(
                afterCharIndex: reference, in: symbols)
            : EditorAccessibilityPlanner.previousSymbol(
                beforeCharIndex: reference, in: symbols)
        guard let symbol else { return nil }
        return rotorResult(forCharRange: symbol.charRange)
    }

    /// Jumps (without announcing — VoiceOver reads the returned
    /// target range) and hands the system the jumped-to range in
    /// `UITextRange` units, which for this `UITextInput` view is
    /// the UTF-16 range it will read from.
    private func rotorResult(
        forCharRange charRange: Range<Int>
    ) -> UIAccessibilityCustomRotorItemResult {
        let jumped = jump(toCharRange: charRange)
        return UIAccessibilityCustomRotorItemResult(
            targetElement: self,
            targetRange: EditorTextRange(
                startOffset16: utf16Offset(forCharIndex: jumped.lowerBound),
                endOffset16: utf16Offset(forCharIndex: jumped.upperBound)))
    }
}

private let accessibilitySignposter = OSSignposter(
    subsystem: "com.willcraig.kestrel", category: "EditorAccessibility")

// MARK: - UIAccessibilityReadingContent

/// Line-by-line VoiceOver reading (issue #5). Line numbers are
/// 0-based **display rows** (visible lines under the core fold map),
/// consistent across all four methods — the number
/// `accessibilityLineNumber(for:)` returns is the display row the
/// other methods then map to its visible logical line and paint at that
/// display row's frame (issue #741 shell slice S). Frames are converted
/// to screen coordinates, as the protocol requires.
extension MetalEditorView: UIAccessibilityReadingContent {
    public func accessibilityLineNumber(for point: CGPoint) -> Int {
        let metrics = currentFontMetrics
        let rowCount = foldMap.displayRowCount
        guard metrics.lineHeight > 0, rowCount > 0 else { return 0 }
        let raw = Int(floor(
            (point.y + scrollOffset.y - builder.contentInsetTop) / metrics.lineHeight))
        return max(0, min(raw, rowCount - 1))
    }

    public func accessibilityContent(forLineNumber lineNumber: Int) -> String? {
        let map = foldMap
        guard lineNumber >= 0, lineNumber < map.displayRowCount,
              let logicalLine = map.logicalLine(forDisplayRow: lineNumber)
        else { return nil }
        return EditorAccessibilityPlanner.lineContent(
            forLine: logicalLine, in: text, diagnostics: diagnostics)
    }

    public func accessibilityFrame(forLineNumber lineNumber: Int) -> CGRect {
        let metrics = currentFontMetrics
        let lines = accessibilityLines()
        let map = foldMap
        guard lineNumber >= 0, lineNumber < map.displayRowCount,
              let logicalLine = map.logicalLine(forDisplayRow: lineNumber),
              logicalLine >= 0, logicalLine < lines.count,
              metrics.lineHeight > 0
        else { return .zero }
        let line = lines[logicalLine]
        var columns = builder.expandedLine(line.text).count
        if let foldRow = map.row(at: lineNumber), foldRow.isClosedHeader {
            columns += foldRow.placeholderText.count
        }
        let width = max(
            metrics.charAdvance,
            CGFloat(columns) * metrics.charAdvance)
        let bounds = CGRect(
            x: builder.textLeftInset(
                lineCount: lines.count, metrics: metrics, theme: theme) - scrollOffset.x,
            y: builder.contentInsetTop + CGFloat(lineNumber) * metrics.lineHeight - scrollOffset.y,
            width: width,
            height: metrics.lineHeight)
        return UIAccessibility.convertToScreenCoordinates(bounds, in: self)
    }

    public func accessibilityPageContent() -> String? {
        let metrics = currentFontMetrics
        let lines = accessibilityLines()
        let map = foldMap
        let visible = builder.visibleLineRange(
            scrollOffsetY: scrollOffset.y,
            viewportHeight: bounds.height,
            lineCount: map.displayRowCount,
            metrics: metrics)
        let logicalLines = map.logicalLines(inDisplayRows: visible)
        guard !logicalLines.isEmpty else { return "" }
        return logicalLines.map { lineNumber in
            guard lineNumber >= 0, lineNumber < lines.count else { return "" }
            return lines[lineNumber].text
        }.joined(separator: "\n")
    }
}
