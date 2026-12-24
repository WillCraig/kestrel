import KestrelEditor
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
        guard let announcement = geometry.changeAnnouncement(
            old: oldValue, new: diagnostics)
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
    func accessibilityLines() -> [EditorTextLine] {
        geometry.lines()
    }

    // MARK: - Jumps (rotor targets, custom actions, keys)

    /// Moves the caret to select `charRange`, scrolls it into
    /// view, and returns the UTF-16 range for rotor results.
    private func jump(toCharRange charRange: Range<Int>) -> Range<Int> {
        let count = text.count
        let lower = max(0, min(charRange.lowerBound, count))
        let upper = max(lower, min(charRange.upperBound, count))
        if foldMap.hasFolds {
            let geometry = self.geometry
            if lower < count {
                let line = geometry.logicalLine(forCharacterIndex: lower)
                _ = revealFoldForLine(line)
            }
            if upper > lower {
                let line = geometry.logicalLine(forCharacterIndex: upper - 1)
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
            geometry.spokenDescription(for: diagnostic),
            priority: diagnostic.severity == .error ? .high : .normal)
    }

    /// Jumps to a symbol (selecting its name) and speaks it.
    func jumpToSymbol(_ symbol: EditorSymbol) {
        _ = jump(toCharRange: symbol.charRange)
        accessibilityAnnouncer.announce(
            geometry.spokenDescription(for: symbol), priority: .normal)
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

/// Line-by-line VoiceOver reading (issue #5 / Stage U3). Line numbers are
/// 0-based **display rows** (visible rows under the engine fold map),
/// consistent across all four methods — the number
/// `accessibilityLineNumber(for:)` returns is the display row the
/// other methods then map to its visible logical line and paint at that
/// display row's frame. Frames are converted to screen coordinates, as
/// the protocol requires. All line/frame/content queries use the shared
/// cached engine geometry adapter (no full-text split per VoiceOver ask).
extension MetalEditorView: UIAccessibilityReadingContent {
    public func accessibilityLineNumber(for point: CGPoint) -> Int {
        geometry.displayRow(forPoint: point, scrollOffset: scrollOffset)
    }

    public func accessibilityContent(forLineNumber lineNumber: Int) -> String? {
        let geometry = self.geometry
        let lines = geometry.lines()
        guard lineNumber >= 0, lineNumber < geometry.displayRowCount,
              let logicalLine = geometry.logicalLine(forDisplayRow: lineNumber)
        else { return nil }
        return geometry.lineContent(
            forLogicalLine: logicalLine, lines: lines, diagnostics: diagnostics)
    }

    public func accessibilityFrame(forLineNumber lineNumber: Int) -> CGRect {
        let geometry = self.geometry
        let lines = geometry.lines()
        guard lineNumber >= 0, lineNumber < geometry.displayRowCount,
              let logicalLine = geometry.logicalLine(forDisplayRow: lineNumber),
              logicalLine >= 0, logicalLine < lines.count,
              geometry.lineHeight > 0
        else { return .zero }
        let line = lines[logicalLine]
        var columns = geometry.displayColumnCount(of: line.text)
        let foldRow = foldMap.displayRow(forLogicalLine: logicalLine)
            .flatMap { foldMap.row(at: $0) }
        let isClosedHeader = foldRow?.isClosedHeader == true
        if isClosedHeader {
            columns += foldRow?.placeholderText.count ?? 0
        }
        var rowX = geometry.textLeftInset
        var width = max(
            geometry.charAdvance,
            CGFloat(columns) * geometry.charAdvance)
        if geometry.isWrapEnabled, let charRange = geometry.lineCharacterRange(at: logicalLine),
           charRange.lowerBound < charRange.upperBound
        {
            // Wrapped rows occupy only their engine segment width. Ask the
            // same engine selection geometry for the segment rect on this
            // display row (content coordinates, scroll zero) so reading
            // frames follow wrap columns instead of the full logical line.
            let rects = geometry.selectionRects(
                forCharacterRange: charRange, scrollOffset: .zero)
            let targetY = geometry.contentInsetTop
                + CGFloat(lineNumber) * geometry.lineHeight
            if let segment = rects.min(by: {
                abs($0.rect.minY - targetY) < abs($1.rect.minY - targetY)
            }), abs(segment.rect.minY - targetY) < 0.5 {
                rowX = segment.rect.minX
                width = max(geometry.charAdvance, segment.rect.width)
                let headerLastRow = isClosedHeader
                    && geometry.displayRow(forCharacterIndex: charRange.upperBound) == lineNumber
                if headerLastRow {
                    width += CGFloat(foldRow?.placeholderText.count ?? 0)
                        * geometry.charAdvance
                }
            }
        }
        let frameRect = CGRect(
            x: rowX - scrollOffset.x,
            y: geometry.contentInsetTop
                + CGFloat(lineNumber) * geometry.lineHeight - scrollOffset.y,
            width: width,
            height: geometry.lineHeight)
        return UIAccessibility.convertToScreenCoordinates(frameRect, in: self)
    }

    public func accessibilityPageContent() -> String? {
        let geometry = self.geometry
        let lines = geometry.lines()
        let visible = geometry.visibleLogicalLineSequence(
            scrollOffsetY: scrollOffset.y, viewportHeight: bounds.height)
        guard !visible.isEmpty else { return "" }
        return visible.map { lineNumber in
            guard lineNumber >= 0, lineNumber < lines.count else { return "" }
            return lines[lineNumber].text
        }.joined(separator: "\n")
    }
}

// MARK: - Cached accessibility line/diagnostic helpers (Stage U3)

extension EditorGeometryAdapter {
    func clampedDiagnosticCharacterRange(
        _ diagnostic: EditorDiagnostic
    ) -> Range<Int> {
        let count = characterCount
        let lower = max(0, min(diagnostic.charRange.lowerBound, count))
        let upper = max(lower, min(diagnostic.charRange.upperBound, count))
        return lower..<upper
    }

    func diagnosticLine(_ diagnostic: EditorDiagnostic) -> Int {
        let range = clampedDiagnosticCharacterRange(diagnostic)
        return logicalLine(forCharacterIndex: range.lowerBound)
    }

    func diagnosticIndices(
        onLogicalLine line: Int,
        diagnostics: [EditorDiagnostic]
    ) -> [EditorDiagnostic] {
        diagnostics.filter { diagnosticLine($0) == line }
    }

    /// VoiceOver line content: engine logical line text (terminator
    /// excluded), "Blank line" for empty lines, diagnostics on the line
    /// appended in range order. Uses the caller's cached line snapshot.
    func lineContent(
        forLogicalLine lineIndex: Int,
        lines: [EditorTextLine],
        diagnostics: [EditorDiagnostic]
    ) -> String? {
        guard lineIndex >= 0, lineIndex < lines.count else { return nil }
        let line = lines[lineIndex]
        var content = line.text.isEmpty ? "Blank line" : line.text
        let onLine = diagnosticIndices(onLogicalLine: lineIndex, diagnostics: diagnostics)
            .sorted { lhs, rhs in
                lhs.charRange.lowerBound != rhs.charRange.lowerBound
                    ? lhs.charRange.lowerBound < rhs.charRange.lowerBound
                    : lhs.charRange.upperBound < rhs.charRange.upperBound
            }
        if !onLine.isEmpty {
            let suffix = onLine
                .map { "\($0.severity.spokenName): \($0.message)" }
                .joined(separator: ". ")
            content += ". " + suffix
        }
        return content
    }

    func spokenDescription(for diagnostic: EditorDiagnostic) -> String {
        let range = clampedDiagnosticCharacterRange(diagnostic)
        let (line, column) = lineAndCharacterColumn(forCharacterIndex: range.lowerBound)
        var description =
            "\(diagnostic.severity.spokenName) on line \(line + 1), column \(column + 1): \(diagnostic.message)"
        if let source = diagnostic.source, !source.isEmpty {
            description += " (\(source))"
        }
        return description
    }

    func spokenDescription(for symbol: EditorSymbol) -> String {
        let count = characterCount
        let lower = max(0, min(symbol.charRange.lowerBound, count))
        let line = logicalLine(forCharacterIndex: lower)
        return "\(symbol.kind.spokenName) \(symbol.name), line \(line + 1)"
    }
}

extension EditorGeometryAdapter {
    private func problemCount(_ diagnostics: [EditorDiagnostic]) -> Int {
        diagnostics.count {
            $0.severity == .error || $0.severity == .warning
        }
    }

    /// Cached-line equivalent of
    /// `EditorAccessibilityPlanner.changeAnnouncement` (same wording/
    /// priority rules, spoken description from engine line/column).
    func changeAnnouncement(
        old: [EditorDiagnostic],
        new: [EditorDiagnostic]
    ) -> EditorAccessibilityPlanner.Announcement? {
        let oldProblems = problemCount(old)
        let newProblems = problemCount(new)
        if newProblems > oldProblems {
            let known = Set(old.map { "\($0.severity.rawValue)|\($0.message)" })
            let sorted = new.sorted { lhs, rhs in
                lhs.charRange.lowerBound != rhs.charRange.lowerBound
                    ? lhs.charRange.lowerBound < rhs.charRange.lowerBound
                    : lhs.charRange.upperBound < rhs.charRange.upperBound
            }
            let firstNew = sorted.first {
                !known.contains("\($0.severity.rawValue)|\($0.message)")
            } ?? sorted.first
            var message = EditorAccessibilityPlanner.summary(new) + "."
            if let firstNew {
                message += " " + spokenDescription(for: firstNew)
            }
            return EditorAccessibilityPlanner.Announcement(
                message: message,
                isUrgent: new.contains { $0.severity == .error })
        }
        if oldProblems > 0, newProblems == 0 {
            return EditorAccessibilityPlanner.Announcement(
                message: "All problems resolved.", isUrgent: false)
        }
        return nil
    }
}
