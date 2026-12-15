import Foundation

/// Pure decisions behind the editor's VoiceOver surface: what a
/// line reads as, where the Diagnostics/Symbols rotors land next,
/// and what gets announced when problems change. Everything here is
/// a function of the document text plus the diagnostic/symbol
/// lists, so the whole reading experience is unit-testable without
/// VoiceOver, a window, or the simulator's accessibility daemon —
/// the same split the pointer/touch planners (issues #6/#7) use.
public enum EditorAccessibilityPlanner {
    /// One announcement to speak, and whether it is urgent.
    /// Urgent announcements (new errors) are posted at high speech
    /// priority so VoiceOver does not queue them behind whatever
    /// else is being read; everything else is normal priority.
    public struct Announcement: Equatable {
        public var message: String
        public var isUrgent: Bool

        public init(message: String, isUrgent: Bool) {
            self.message = message
            self.isUrgent = isUrgent
        }
    }

    // MARK: - Line-by-line reading (UIAccessibilityReadingContent)

    /// What VoiceOver reads for one 0-based line: the line text,
    /// plus any diagnostics starting on it spoken as a suffix
    /// ("let x = 1. Warning: unused variable x"), so reading
    /// through code announces problems in place instead of forcing
    /// a rotor trip to discover them. Empty lines read as
    /// "Blank line" — returning "" would make the Lines rotor step
    /// over them silently and lose the document's shape.
    /// Out-of-range lines return nil.
    public static func lineContent(
        forLine lineNumber: Int,
        in text: String,
        diagnostics: [EditorDiagnostic]
    ) -> String? {
        let lines = EditorFrameBuilder().splitLines(text)
        guard lineNumber >= 0, lineNumber < lines.count else { return nil }
        let line = lines[lineNumber]
        var content = line.text.isEmpty ? "Blank line" : line.text
        let lineDiagnostics = diagnostics.filter { diagnostic in
            lineNumber == lineIndex(
                containing: diagnostic.clampedCharRange(in: text).lowerBound,
                in: lines)
        }
        if !lineDiagnostics.isEmpty {
            let suffix = sortedByRange(lineDiagnostics)
                .map { "\($0.severity.spokenName): \($0.message)" }
                .joined(separator: ". ")
            content += ". " + suffix
        }
        return content
    }

    /// The current page for `UIAccessibilityReadingContent`: the
    /// raw text of the visible lines, newlines preserved. Unlike
    /// `lineContent`, blank lines stay blank and diagnostics are
    /// not suffixed — this is the document as written, for
    /// continuous "Read All" reading.
    public static func pageContent(
        in text: String,
        visibleLines: Range<Int>
    ) -> String {
        let lines = EditorFrameBuilder().splitLines(text)
        let lower = max(0, min(visibleLines.lowerBound, lines.count))
        let upper = max(lower, min(visibleLines.upperBound, lines.count))
        guard lower < upper else { return "" }
        return lines[lower..<upper].map(\.text).joined(separator: "\n")
    }

    /// The editor element's accessibility value: caret position in
    /// 1-based line/column, plus a count of problems on the caret's
    /// line when there are any ("Line 3, column 5. 1 warning on
    /// this line"). VoiceOver reads this whenever the editor takes
    /// focus, so it is the first thing a user hears on landing.
    public static func accessibilityValue(
        caretCharIndex: Int,
        in text: String,
        diagnostics: [EditorDiagnostic]
    ) -> String {
        // One line split for the whole computation: this runs on
        // every caret move, and splitting per diagnostic would
        // make it O(diagnostics × document).
        let lines = EditorFrameBuilder().splitLines(text)
        let clamped = max(0, min(caretCharIndex, text.count))
        let line = lineIndex(containing: clamped, in: lines)
        let column = clamped - lines[line].startCharIndex
        var value = "Line \(line + 1), column \(column + 1)"
        let onLine = diagnostics.filter {
            lineIndex(containing: $0.clampedCharRange(in: text).lowerBound, in: lines) == line
        }
        if !onLine.isEmpty {
            value += ". " + summary(onLine) + " on this line"
        }
        return value
    }

    /// 0-based index of the line containing `charIndex` in a
    /// pre-split line list (the same rule as
    /// `EditorFrameBuilder.lineAndCharacterColumn`).
    private static func lineIndex(
        containing charIndex: Int,
        in lines: [EditorFrameBuilder.TextLine]
    ) -> Int {
        var result = lines.count - 1
        for (index, line) in lines.enumerated() where charIndex >= line.startCharIndex {
            result = index
        }
        return max(0, result)
    }

    // MARK: - Next/previous navigation (rotors, actions, keys)

    /// The next diagnostic after `caretCharIndex`: the first whose
    /// start is strictly past the caret, wrapping to the first
    /// diagnostic at the jump-to-end. Strictly-past means pressing
    /// "next" while sitting on a diagnostic moves on to the
    /// following one instead of staying put.
    public static func nextDiagnostic(
        afterCharIndex caretCharIndex: Int,
        in diagnostics: [EditorDiagnostic]
    ) -> EditorDiagnostic? {
        nextItem(after: caretCharIndex, in: sortedByRange(diagnostics)) { $0.charRange }
    }

    /// The previous diagnostic before `caretCharIndex`, wrapping
    /// to the last diagnostic. Mirror of `nextDiagnostic`.
    /// Callers pass the *start* of the current item when the caret
    /// is sitting on one (a jumped-to diagnostic selects its
    /// range, leaving the caret at its end) — otherwise "previous"
    /// from a selected diagnostic would return that same
    /// diagnostic forever.
    public static func previousDiagnostic(
        beforeCharIndex caretCharIndex: Int,
        in diagnostics: [EditorDiagnostic]
    ) -> EditorDiagnostic? {
        previousItem(before: caretCharIndex, in: sortedByRange(diagnostics)) { $0.charRange }
    }

    /// The next symbol after `caretCharIndex`, wrapping like
    /// `nextDiagnostic`.
    public static func nextSymbol(
        afterCharIndex caretCharIndex: Int,
        in symbols: [EditorSymbol]
    ) -> EditorSymbol? {
        nextItem(after: caretCharIndex, in: sortedByRange(symbols)) { $0.charRange }
    }

    /// The previous symbol before `caretCharIndex`, wrapping like
    /// `previousDiagnostic`.
    public static func previousSymbol(
        beforeCharIndex caretCharIndex: Int,
        in symbols: [EditorSymbol]
    ) -> EditorSymbol? {
        previousItem(before: caretCharIndex, in: sortedByRange(symbols)) { $0.charRange }
    }

    // MARK: - Announcements

    /// Short spoken count of a diagnostic set, e.g. "1 error",
    /// "2 errors, 1 warning", "No problems". Information and hint
    /// severities count too, but problems (errors + warnings) are
    /// what change announcements key off.
    public static func summary(_ diagnostics: [EditorDiagnostic]) -> String {
        if diagnostics.isEmpty { return "No problems" }
        var parts: [String] = []
        for severity in EditorDiagnosticSeverity.allCases {
            let count = diagnostics.count { $0.severity == severity }
            guard count > 0 else { continue }
            let noun: String
            switch severity {
            case .error: noun = count == 1 ? "error" : "errors"
            case .warning: noun = count == 1 ? "warning" : "warnings"
            case .information: noun = count == 1 ? "information message" : "information messages"
            case .hint: noun = count == 1 ? "hint" : "hints"
            }
            parts.append("\(count) \(noun)")
        }
        return parts.joined(separator: ", ")
    }

    /// What to announce when the diagnostic set changes, if
    /// anything. Deliberately keyed on the error+warning *count*:
    /// a language server republishes on every keystroke (ranges
    /// shift as you type on the problem line), and announcing
    /// the same problems again each time would talk over the
    /// user. So: count up → speak the new total plus the first
    /// new problem; count down to zero → "All problems resolved".
    /// Same-count edits, and information/hint churn, stay silent.
    public static func changeAnnouncement(
        old: [EditorDiagnostic],
        new: [EditorDiagnostic],
        in text: String
    ) -> Announcement? {
        let oldProblems = problemCount(old)
        let newProblems = problemCount(new)
        if newProblems > oldProblems {
            let known = Set(old.map { "\($0.severity.rawValue)|\($0.message)" })
            let firstNew = sortedByRange(new).first {
                !known.contains("\($0.severity.rawValue)|\($0.message)")
            } ?? sortedByRange(new).first
            var message = summary(new) + "."
            if let firstNew {
                message += " " + firstNew.spokenDescription(in: text)
            }
            return Announcement(
                message: message,
                isUrgent: new.contains { $0.severity == .error })
        }
        if oldProblems > 0, newProblems == 0 {
            return Announcement(message: "All problems resolved.", isUrgent: false)
        }
        return nil
    }

    /// Spoken result of a finished task (build, run, test):
    /// "Run tests finished. 42 passed, 0 failed." or
    /// "Build failed. 3 errors." The detail is appended verbatim
    /// (trimmed) so callers control the wording; an empty detail
    /// announces just the outcome. This is the one entry point
    /// every task-result surface should speak through, so results
    /// are phrased consistently.
    public static func taskResultAnnouncement(
        taskName: String,
        succeeded: Bool,
        detail: String = ""
    ) -> Announcement {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        var message = succeeded ? "\(taskName) finished." : "\(taskName) failed."
        if !trimmed.isEmpty {
            message += " " + trimmed
        }
        return Announcement(message: message, isUrgent: !succeeded)
    }

    // MARK: - Internals

    private static func problemCount(_ diagnostics: [EditorDiagnostic]) -> Int {
        diagnostics.count {
            $0.severity == .error || $0.severity == .warning
        }
    }

    private static func sortedItems<T>(_ items: [T], by range: (T) -> Range<Int>) -> [T] {
        items.sorted { lhs, rhs in
            let l = range(lhs), r = range(rhs)
            return l.lowerBound != r.lowerBound
                ? l.lowerBound < r.lowerBound
                : l.upperBound < r.upperBound
        }
    }

    private static func sortedByRange(_ diagnostics: [EditorDiagnostic]) -> [EditorDiagnostic] {
        sortedItems(diagnostics) { $0.charRange }
    }

    private static func sortedByRange(_ symbols: [EditorSymbol]) -> [EditorSymbol] {
        sortedItems(symbols) { $0.charRange }
    }

    private static func nextItem<T>(
        after caret: Int, in items: [T], range: (T) -> Range<Int>
    ) -> T? {
        guard !items.isEmpty else { return nil }
        return items.first { range($0).lowerBound > caret } ?? items.first
    }

    private static func previousItem<T>(
        before caret: Int, in items: [T], range: (T) -> Range<Int>
    ) -> T? {
        guard !items.isEmpty else { return nil }
        return items.last { range($0).lowerBound < caret } ?? items.last
    }
}
