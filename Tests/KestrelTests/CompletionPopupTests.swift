import XCTest
import UIKit

@testable import Kestrel

@MainActor
private func waitUntil(
    timeout: TimeInterval = 3,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return condition()
}

@MainActor
private func expectEventually(
    timeout: TimeInterval = 3,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @escaping @MainActor () -> Bool
) async {
    let reached = await waitUntil(timeout: timeout, condition)
    if !reached {
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }
}

private func completionItem(
    _ label: String,
    insertText: String? = nil,
    detail: String? = nil
) -> RemoteCompletionItem {
    RemoteCompletionItem(label: label, insertText: insertText, detail: detail)
}

@MainActor
private final class FakeCompletionBackend: CompletionPopupBackend {
    var isReady = true
    var hasError = false
    var triggerCharacters: [String] = []
    var fixedItems: [RemoteCompletionItem] = []
    var fetchError: Error?
    private(set) var syncCalls: [(path: String, text: String)] = []
    private(set) var fetchCalls: [(path: String, text: String, line: Int, character: Int)] = []
    private(set) var fetchCount = 0

    func syncDocument(path: String, text: String) async {
        syncCalls.append((path, text))
    }

    func fetchCompletions(
        path: String,
        text: String,
        line: Int,
        character: Int
    ) async throws -> [RemoteCompletionItem] {
        fetchCount += 1
        fetchCalls.append((path, text, line, character))
        if let fetchError { throw fetchError }
        return fixedItems
    }
}

/// Backend whose completion requests stay suspended until the test
/// resumes them by call id, for stale-generation ordering tests.
@MainActor
private final class GatedCompletionBackend: CompletionPopupBackend {
    var isReady = true
    var hasError = false
    var triggerCharacters: [String] = []
    private var continuations: [Int: CheckedContinuation<[RemoteCompletionItem], Error>] = [:]
    private var nextID = 0

    var pendingCount: Int { continuations.count }

    func syncDocument(path: String, text: String) async {}

    func fetchCompletions(
        path: String,
        text: String,
        line: Int,
        character: Int
    ) async throws -> [RemoteCompletionItem] {
        let id = nextID
        nextID += 1
        return try await withCheckedThrowingContinuation { continuation in
            continuations[id] = continuation
        }
    }

    func resume(id: Int, with items: [RemoteCompletionItem]) {
        continuations.removeValue(forKey: id)?.resume(returning: items)
    }

    func fail(id: Int, with error: Error) {
        continuations.removeValue(forKey: id)?.resume(throwing: error)
    }
}

@MainActor
private final class ManualDebounceScheduler {
    var pending: (@MainActor () -> Void)?
    private(set) var delays: [Int] = []
    private(set) var cancelCount = 0

    func schedule(
        delay: Int,
        work: @escaping @MainActor () -> Void
    ) -> @MainActor () -> Void {
        delays.append(delay)
        pending = work
        return { [weak self] in
            self?.pending = nil
            self?.cancelCount += 1
        }
    }

    func fire() {
        let work = pending
        pending = nil
        work?()
    }
}

private final class TestClock {
    var now: Int = 0
}

@MainActor
final class CompletionPopupTests: XCTestCase {
    private let eligible = CompletionTriggerConditions()

    // MARK: - Trigger planner

    func testTriggerPlannerIdentifierDotNonTriggerAndServerTriggerCharacters() {
        let identifier = CompletionTriggerPlanner()
        var planner = identifier
        XCTAssertEqual(
            planner.inserted("p", at: 1_000, conditions: eligible),
            .scheduleAuto(deadlineMilliseconds: 1_300))
        XCTAssertTrue(planner.hasPendingAutoRequest)

        planner = identifier
        XCTAssertEqual(
            planner.inserted(".", at: 1_000, conditions: eligible),
            .scheduleAuto(deadlineMilliseconds: 1_300))

        planner = identifier
        XCTAssertEqual(planner.inserted(" ", at: 1_000, conditions: eligible), .none)
        XCTAssertFalse(planner.hasPendingAutoRequest)

        planner = identifier
        XCTAssertEqual(planner.inserted(")", at: 1_000, conditions: eligible), .none)

        planner = identifier
        var serverTrigger = eligible
        serverTrigger.triggerCharacters = ["@"]
        XCTAssertEqual(
            planner.inserted("@", at: 1_000, conditions: serverTrigger),
            .scheduleAuto(deadlineMilliseconds: 1_300))
    }

    func testTriggerPlannerDebounceIsTimeFree() {
        var planner = CompletionTriggerPlanner(debounceMilliseconds: 300)
        XCTAssertEqual(
            planner.inserted("a", at: 100, conditions: eligible),
            .scheduleAuto(deadlineMilliseconds: 400))
        // An edit within the window resets the deadline.
        XCTAssertEqual(
            planner.inserted("b", at: 250, conditions: eligible),
            .scheduleAuto(deadlineMilliseconds: 550))
        // An early timer firing (the old deadline) does nothing.
        XCTAssertEqual(planner.timerFired(at: 400, conditions: eligible), .none)
        XCTAssertTrue(planner.hasPendingAutoRequest)
        // The timer after the window requests the completion.
        XCTAssertEqual(planner.timerFired(at: 550, conditions: eligible), .requestAuto)
        XCTAssertFalse(planner.hasPendingAutoRequest)
        XCTAssertEqual(planner.timerFired(at: 900, conditions: eligible), .none)
    }

    func testTriggerPlannerAutoSuppressionAndErrorSilentNoOp() {
        let suppressedCases: [(String, CompletionTriggerConditions)] = [
            ("not remote", {
                var c = eligible; c.isRemote = false; return c
            }()),
            ("preview", {
                var c = eligible; c.isPreview = true; return c
            }()),
            ("not ready", {
                var c = eligible; c.isServerReady = false; return c
            }()),
            ("error", {
                var c = eligible; c.hasError = true; return c
            }()),
        ]
        for (name, conditions) in suppressedCases {
            var planner = CompletionTriggerPlanner(debounceMilliseconds: 300)
            XCTAssertEqual(
                planner.inserted("a", at: 1_000, conditions: conditions), .none, name)
            XCTAssertFalse(planner.hasPendingAutoRequest, name)
            XCTAssertEqual(planner.timerFired(at: 1_400, conditions: conditions), .none, name)
            XCTAssertEqual(planner.manual(at: 1_500, conditions: conditions), .none, name)
        }
    }

    func testTriggerPlannerRequeryVsRefilterDecisions() {
        var active = eligible
        active.isSessionActive = true

        var planner = CompletionTriggerPlanner()
        XCTAssertEqual(planner.inserted("a", at: 10, conditions: active), .refilter)

        planner = CompletionTriggerPlanner()
        XCTAssertEqual(
            planner.inserted(".", at: 20, conditions: active),
            .scheduleAuto(deadlineMilliseconds: 320))

        planner = CompletionTriggerPlanner()
        XCTAssertEqual(planner.deletedBackward(at: 30, conditions: active), .refilter)

        planner = CompletionTriggerPlanner()
        XCTAssertEqual(planner.inserted(" ", at: 40, conditions: active), .dismiss)

        planner = CompletionTriggerPlanner()
        XCTAssertEqual(planner.cursorMoved(conditions: active), .dismiss)
    }

    func testTriggerPlannerManualFiresRegardlessOfLastCharacterWhenReady() {
        var planner = CompletionTriggerPlanner()
        XCTAssertEqual(planner.manual(at: 50, conditions: eligible), .requestManual)

        // Manual clears dismissal suppression and ignores the last char.
        _ = planner.inserted("a", at: 60, conditions: eligible)
        planner.suppressAfterDismissal()
        XCTAssertEqual(planner.inserted("b", at: 70, conditions: eligible), .none)
        XCTAssertEqual(planner.manual(at: 80, conditions: eligible), .requestManual)
        XCTAssertEqual(
            planner.inserted("c", at: 90, conditions: eligible),
            .scheduleAuto(deadlineMilliseconds: 390))
    }

    func testTriggerPlannerExplicitTriggerClearsDismissalSuppression() {
        var planner = CompletionTriggerPlanner()
        _ = planner.inserted("a", at: 100, conditions: eligible)
        planner.suppressAfterDismissal()
        XCTAssertEqual(planner.inserted("b", at: 200, conditions: eligible), .none)
        XCTAssertEqual(
            planner.inserted(".", at: 300, conditions: eligible),
            .scheduleAuto(deadlineMilliseconds: 600))
        XCTAssertFalse(planner.isDismissalSuppressed)
    }

    // MARK: - Word range and accept planning

    func testWordRangeExtractionPinnedBehaviour() {
        // Caret mid-word replaces the whole identifier run (no suffix
        // duplication); at the word start covers the word.
        XCTAssertEqual(
            CompletionWordRange.replacementRange(in: "foobar", caretCharacterIndex: 3), 0..<6)
        XCTAssertEqual(
            CompletionWordRange.replacementRange(in: "foobar", caretCharacterIndex: 0), 0..<6)
        XCTAssertEqual(
            CompletionWordRange.replacementRange(in: "foo.bar", caretCharacterIndex: 4), 4..<7)
        // After "." the replacement range is the empty span after the dot.
        XCTAssertEqual(
            CompletionWordRange.replacementRange(in: "obj.", caretCharacterIndex: 4), 4..<4)
        // Inside a string only identifier characters are the range;
        // the quote characters are never consumed.
        XCTAssertEqual(
            CompletionWordRange.replacementRange(in: "\"hello\"", caretCharacterIndex: 3), 1..<6)
        XCTAssertEqual(
            CompletionWordRange.replacementRange(in: "value = pri", caretCharacterIndex: 11),
            8..<11)
        XCTAssertEqual(
            CompletionWordRange.replacementRange(in: "a(pri)", caretCharacterIndex: 2), 2..<5)
        XCTAssertEqual(
            CompletionWordRange.replacementRange(in: "a(pri)", caretCharacterIndex: 1), 0..<1)

        XCTAssertEqual(
            CompletionWordRange.query(in: "foo.ba", caretCharacterIndex: 6), "ba")
        XCTAssertEqual(CompletionWordRange.query(in: "foo.", caretCharacterIndex: 4), "")
        XCTAssertEqual(CompletionWordRange.query(in: "foobar", caretCharacterIndex: 3), "foo")
    }

    func testAcceptPlanExpandsSnippetAndMapsScalarRange() {
        let plan = CompletionAcceptPlanner.plan(
            text: "value = pri", caretCharacterIndex: 11,
            insertionText: "print(${1:value})$0")
        XCTAssertEqual(plan.characterRange, 8..<11)
        XCTAssertEqual(plan.scalarRange, 8..<11)
        XCTAssertEqual(plan.replacement, "print(value)")
        XCTAssertFalse(plan.replacement.contains("$"))

        let afterDot = CompletionAcceptPlanner.plan(
            text: "obj.", caretCharacterIndex: 4, insertionText: "method")
        XCTAssertEqual(afterDot.characterRange, 4..<4)
        XCTAssertEqual(afterDot.scalarRange, 4..<4)

        // A combining grapheme (two Unicode scalars, one Character)
        // shifts scalar offsets relative to Character offsets while
        // still replacing only the identifier word.
        let scalarPlan = CompletionAcceptPlanner.plan(
            text: "e\u{301} pri", caretCharacterIndex: 5, insertionText: "print")
        XCTAssertEqual(scalarPlan.characterRange, 2..<5)
        XCTAssertEqual(scalarPlan.scalarRange, 3..<6)
    }

    func testDocumentEditClassifierAndLspPosition() {
        XCTAssertEqual(
            CompletionDocumentEditClassifier.classify(oldText: "pri", newText: "prin"),
            .inserted("n"))
        XCTAssertEqual(
            CompletionDocumentEditClassifier.classify(oldText: "prin", newText: "pri"),
            .deleted)
        XCTAssertEqual(
            CompletionDocumentEditClassifier.classify(oldText: "pri", newText: "print("),
            .other)
        XCTAssertEqual(
            CompletionDocumentEditClassifier.classify(oldText: "a", newText: "b"),
            .other)

        let position = CompletionLspPosition.position(
            in: "ab\ncd", caretCharacterIndex: 4)
        XCTAssertEqual(position.line, 1)
        XCTAssertEqual(position.character, 1)
        let bmp = CompletionLspPosition.position(in: "😀x", caretCharacterIndex: 2)
        XCTAssertEqual(bmp.line, 0)
        XCTAssertEqual(bmp.character, 3, "emoji is two UTF-16 code units in LSP")
    }

    func testAcceptReplacesOnlyWordRangeWithExpandedSnippetAndOneUndoStep() async throws {
        let original = "keep = 1\nvalue = pri + other\nkeep_end = 2"
        let document = NativeEditorDocument(
            path: "/remote/ws/a.py", text: original, baseline: .currentText)
        let caretScalar = ("keep = 1\nvalue = pri" as NSString).length
        try document.setCursor(at: caretScalar)

        let backend = FakeCompletionBackend()
        backend.fixedItems = [
            completionItem("print", insertText: "print(${1:value})$0", detail: "builtin")
        ]
        let scheduler = ManualDebounceScheduler()
        let clock = TestClock()
        let controller = CompletionPopupController(
            debounceMilliseconds: 300,
            now: { clock.now },
            scheduler: { delay, work in scheduler.schedule(delay: delay, work: work) })
        controller.backend = backend
        controller.onReplaceText = { range, replacement in
            do {
                _ = try CompletionAcceptPlanner.apply(
                    scalarRange: range, replacement: replacement, to: document)
                return true
            } catch {
                return false
            }
        }
        controller.seedDocument(
            text: document.text, caretCharacterIndex: caretScalar,
            path: document.path, isRemote: true, isPreview: false)

        controller.manualTrigger(
            text: document.text, caretCharacterIndex: caretScalar,
            path: document.path, isRemote: true, isPreview: false)
        await expectEventually { controller.presentation.isVisible }
        XCTAssertEqual(controller.presentation.rows.map(\.label), ["print"])

        let preAcceptText = document.text
        let sentinelPrefix = "keep = 1\nvalue = "
        let sentinelSuffix = " + other\nkeep_end = 2"

        XCTAssertTrue(controller.acceptSelected())
        let expected = "keep = 1\nvalue = print(value) + other\nkeep_end = 2"
        XCTAssertEqual(document.text, expected)
        XCTAssertFalse(document.text.contains("$"))
        XCTAssertTrue(document.text.hasPrefix(sentinelPrefix))
        XCTAssertTrue(document.text.hasSuffix(sentinelSuffix))
        XCTAssertEqual(
            String(document.text.dropFirst(sentinelPrefix.count).dropLast(sentinelSuffix.count)),
            "print(value)")
        let insertionScalars = "print(value)".unicodeScalars.count
        let expectedCaret = ("keep = 1\nvalue = " as NSString).length + insertionScalars
        XCTAssertEqual(document.primarySelectionRange, expectedCaret..<expectedCaret)
        XCTAssertFalse(controller.presentation.isVisible)
        XCTAssertEqual(controller.presentation.rows, [])

        // Exactly one undo step restores the pre-accept text.
        _ = try document.undo()
        XCTAssertEqual(document.text, preAcceptText)
    }

    func testAcceptAfterTypedBufferIsSeparateUndoStepFromTyping() async throws {
        // Review S5 (office-appliance P2): type `pri` through the
        // document edit path (a groupable typing group, like real
        // keystrokes), then accept — the accept must land as its own
        // undo step: one undo restores the typed `pri`, a second
        // removes the typing itself.
        let document = NativeEditorDocument(
            path: "/remote/ws/b.py", text: "value =  + other", baseline: .currentText)
        try document.setCursor(at: ("value = " as NSString).length)
        for scalar in "pri".unicodeScalars {
            let caret = document.primarySelectionRange?.lowerBound ?? 0
            _ = try document.replaceRange(
                caret..<caret, with: String(scalar), groupableTyping: true)
        }
        XCTAssertEqual(document.text, "value = pri + other")

        let backend = FakeCompletionBackend()
        backend.fixedItems = [
            completionItem("print", insertText: "print(${1:value})", detail: "builtin")
        ]
        let scheduler = ManualDebounceScheduler()
        let clock = TestClock()
        let controller = CompletionPopupController(
            debounceMilliseconds: 300,
            now: { clock.now },
            scheduler: { delay, work in scheduler.schedule(delay: delay, work: work) })
        controller.backend = backend
        controller.onReplaceText = { range, replacement in
            do {
                _ = try CompletionAcceptPlanner.apply(
                    scalarRange: range, replacement: replacement, to: document)
                return true
            } catch {
                return false
            }
        }
        controller.seedDocument(
            text: document.text,
            caretCharacterIndex: document.primarySelectionRange?.lowerBound ?? 0,
            path: document.path, isRemote: true, isPreview: false)
        controller.manualTrigger(
            text: document.text,
            caretCharacterIndex: document.primarySelectionRange?.lowerBound ?? 0,
            path: document.path, isRemote: true, isPreview: false)
        await expectEventually { controller.presentation.isVisible }

        let preAcceptText = document.text
        XCTAssertTrue(controller.acceptSelected())
        XCTAssertEqual(document.text, "value = print(value) + other")
        _ = try document.undo()
        XCTAssertEqual(document.text, preAcceptText, "one undo restores the typed buffer")
        _ = try document.undo()
        XCTAssertEqual(document.text, "value =  + other", "a second undo removes the typing group")
    }

    // MARK: - Controller lifecycle

    func testStaleGenerationResponseIsDiscarded() async {
        let backend = GatedCompletionBackend()
        let controller = CompletionPopupController(
            debounceMilliseconds: 300,
            now: { 0 },
            scheduler: { _, _ in {} })
        controller.backend = backend

        controller.manualTrigger(
            text: "a", caretCharacterIndex: 1, path: "/p.py", isRemote: true, isPreview: false)
        await expectEventually { backend.pendingCount == 1 }
        controller.manualTrigger(
            text: ".", caretCharacterIndex: 1, path: "/p.py", isRemote: true, isPreview: false)
        await expectEventually { backend.pendingCount == 2 }

        backend.resume(id: 1, with: [completionItem("second")])
        await expectEventually {
            controller.presentation.rows.map(\.label) == ["second"]
        }

        // The older generation N response arrives after N+1 completed.
        backend.resume(id: 0, with: [completionItem("first")])
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(controller.presentation.rows.map(\.label), ["second"])
    }

    func testTypingRefiltersLocallyAndTriggerCharacterRequerys() async {
        let backend = FakeCompletionBackend()
        backend.fixedItems = [
            completionItem("alpha"), completionItem("alpine"), completionItem("beta"),
        ]
        let scheduler = ManualDebounceScheduler()
        let clock = TestClock()
        let controller = CompletionPopupController(
            debounceMilliseconds: 300,
            now: { clock.now },
            scheduler: { delay, work in scheduler.schedule(delay: delay, work: work) })
        controller.backend = backend
        controller.seedDocument(
            text: "", caretCharacterIndex: 0, path: "/p.py", isRemote: true, isPreview: false)

        clock.now = 100
        controller.manualTrigger(
            text: "al", caretCharacterIndex: 2, path: "/p.py", isRemote: true, isPreview: false)
        await expectEventually { controller.presentation.rows.count == 2 }
        XCTAssertEqual(backend.fetchCount, 1)
        XCTAssertEqual(backend.syncCalls.last?.text, "al",
                       "didChange sync is awaited before the completion request")

        // Typing identifier characters refilters locally through the
        // engine fuzzy matcher without a new request.
        controller.documentDidChange(
            text: "alp", caretCharacterIndex: 3, path: "/p.py", isRemote: true, isPreview: false)
        XCTAssertEqual(controller.presentation.rows.count, 2)
        controller.documentDidChange(
            text: "alph", caretCharacterIndex: 4, path: "/p.py", isRemote: true, isPreview: false)
        XCTAssertEqual(controller.presentation.rows.map(\.label), ["alpha"])
        XCTAssertEqual(backend.fetchCount, 1)
        XCTAssertNil(scheduler.pending)

        // Backspace refilters locally and brings the wider list back.
        controller.documentDidChange(
            text: "alp", caretCharacterIndex: 3, path: "/p.py", isRemote: true, isPreview: false)
        XCTAssertEqual(controller.presentation.rows.count, 2)
        XCTAssertEqual(backend.fetchCount, 1)

        // A new trigger character ".". schedules a debounced re-query.
        clock.now = 1_000
        controller.documentDidChange(
            text: "alp.", caretCharacterIndex: 4, path: "/p.py", isRemote: true, isPreview: false)
        XCTAssertEqual(backend.fetchCount, 1)
        XCTAssertNotNil(scheduler.pending)
        XCTAssertEqual(scheduler.delays.last, 300)

        clock.now = 1_299
        scheduler.fire()
        XCTAssertEqual(backend.fetchCount, 1)
        XCTAssertNotNil(scheduler.pending)
        clock.now = 1_300
        scheduler.fire()
        await expectEventually { backend.fetchCount == 2 }
        XCTAssertEqual(backend.syncCalls.last?.text, "alp.")
    }

    func testAutoTriggerSuppressedWhenDocumentNotEligible() async {
        struct Case {
            var isReady = true
            var isPreview = false
            var hasError = false
            var isRemote = true
            var name: String
        }
        let cases = [
            Case(isReady: false, name: "not ready"),
            Case(isPreview: true, name: "preview"),
            Case(hasError: true, name: "error"),
            Case(isRemote: false, name: "not remote"),
        ]
        for testCase in cases {
            let backend = FakeCompletionBackend()
            backend.isReady = testCase.isReady
            backend.hasError = testCase.hasError
            backend.fixedItems = [completionItem("print")]
            let scheduler = ManualDebounceScheduler()
            let controller = CompletionPopupController(
                debounceMilliseconds: 300,
                now: { 1_000 },
                scheduler: { delay, work in scheduler.schedule(delay: delay, work: work) })
            controller.backend = backend
            controller.seedDocument(
                text: "", caretCharacterIndex: 0, path: "/p.py",
                isRemote: testCase.isRemote, isPreview: testCase.isPreview)
            controller.documentDidChange(
                text: "p", caretCharacterIndex: 1, path: "/p.py",
                isRemote: testCase.isRemote, isPreview: testCase.isPreview)
            XCTAssertNil(scheduler.pending, testCase.name)
            XCTAssertEqual(backend.fetchCount, 0, testCase.name)
            XCTAssertFalse(controller.presentation.isVisible, testCase.name)
        }
    }

    func testManualTriggerSurfacesErrorWhileAutoIsSilent() async {
        let backend = FakeCompletionBackend()
        backend.fetchError = RemoteLspError.server("boom")
        let scheduler = ManualDebounceScheduler()
        let clock = TestClock()
        let controller = CompletionPopupController(
            debounceMilliseconds: 300,
            now: { clock.now },
            scheduler: { delay, work in scheduler.schedule(delay: delay, work: work) })
        controller.backend = backend
        var errors: [String] = []
        controller.onError = { errors.append($0.localizedDescription) }
        controller.seedDocument(
            text: "", caretCharacterIndex: 0, path: "/p.py", isRemote: true, isPreview: false)

        controller.manualTrigger(
            text: "p", caretCharacterIndex: 1, path: "/p.py", isRemote: true, isPreview: false)
        await expectEventually { errors.count == 1 }
        XCTAssertEqual(errors, ["boom"])
        XCTAssertFalse(controller.presentation.isVisible)

        // Auto path with the same failure is a silent no-op (after the
        // debounce the auto request runs and its error is swallowed).
        clock.now = 2_000
        controller.documentDidChange(
            text: "pr", caretCharacterIndex: 2, path: "/p.py", isRemote: true, isPreview: false)
        XCTAssertNotNil(scheduler.pending)
        clock.now = 2_300
        scheduler.fire()
        await expectEventually { backend.fetchCount == 2 }
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(errors.count, 1, "auto failures must not surface an error")
        XCTAssertFalse(controller.presentation.isVisible)
    }

    // MARK: - Key routing precedence

    private func routeContext(
        vimEnabled: Bool = true,
        mode: VimMode = .insert,
        popupVisible: Bool
    ) -> VimRouteContext {
        VimRouteContext(
            vimEnabled: vimEnabled, mode: mode,
            hasMarkedText: false, cmdline: nil, popupVisible: popupVisible)
    }

    func testPopupKeyPrecedenceWhileVisibleAndRegressionWhenHidden() {
        let visible = routeContext(mode: .insert, popupVisible: true)
        // Up/Down navigate the popup, Enter/Tab accept, Esc dismisses.
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveUp, modifiers: [], context: visible),
            .completionPopup(.moveUp))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveDown, modifiers: [], context: visible),
            .completionPopup(.moveDown))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\n", context: visible),
            .completionPopup(.accept))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\r", context: visible),
            .completionPopup(.accept))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\t", context: visible),
            .completionPopup(.accept))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\u{1B}", context: visible),
            .completionPopup(.dismiss))
        XCTAssertEqual(
            VimKeyPlanner.routePress(
                charactersIgnoringModifiers: "\u{1B}", isControl: false,
                isCommand: false, context: visible),
            .completionPopup(.dismiss),
            "Esc in Vim insert mode dismisses only the popup — never .feed([.esc])")
        XCTAssertEqual(
            VimKeyPlanner.routePress(
                charactersIgnoringModifiers: "[", isControl: true,
                isCommand: false, context: visible),
            .completionPopup(.dismiss))

        // Left/right, printable chars and backspace fall through to the
        // existing routing.
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveLeft, modifiers: [], context: visible),
            .feed([.left]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveRight, modifiers: [], context: visible),
            .feed([.right]))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("a", context: visible),
            .feed([.char("a")]))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\u{7F}", context: visible),
            .feed([.backspace]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .showCompletions, modifiers: [.control], context: visible),
            .fallThrough, "Ctrl+Space is the app's manual invoke")

        // Plain mode (Vim off) popup precedence is identical.
        let plainVisible = routeContext(vimEnabled: false, mode: .insert, popupVisible: true)
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\n", context: plainVisible),
            .completionPopup(.accept))
        XCTAssertEqual(
            VimKeyPlanner.routePress(
                charactersIgnoringModifiers: "\u{1B}", isControl: false,
                isCommand: false, context: plainVisible),
            .completionPopup(.dismiss))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveUp, modifiers: [], context: plainVisible),
            .completionPopup(.moveUp))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveDown, modifiers: [], context: plainVisible),
            .completionPopup(.moveDown))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("a", context: plainVisible),
            .fallThrough)
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveLeft, modifiers: [], context: plainVisible),
            .fallThrough)

        // Hidden popup: routing is exactly as before.
        let hiddenInsert = routeContext(mode: .insert, popupVisible: false)
        let hiddenNormal = routeContext(mode: .normal, popupVisible: false)
        XCTAssertEqual(
            VimKeyPlanner.routePress(
                charactersIgnoringModifiers: "\u{1B}", isControl: false,
                isCommand: false, context: hiddenInsert),
            .feed([.esc]), "regression: Esc exits insert when no popup is shown")
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\n", context: hiddenInsert),
            .feed([.enter]))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\t", context: hiddenInsert),
            .feed([.tab]))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("a", context: hiddenInsert),
            .feed([.char("a")]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveUp, modifiers: [], context: hiddenInsert),
            .feed([.up]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveDown, modifiers: [], context: hiddenNormal),
            .feed([.down]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .showCompletions, modifiers: [.control], context: hiddenInsert),
            .fallThrough)
    }

    func testCtrlSpaceBindingExistsAndParsesSpaceInput() throws {
        let binding = try XCTUnwrap(
            EditorKeyCommands.all.first { $0.action == .showCompletions })
        XCTAssertEqual(binding.keystroke, EditorKeystroke(coreString: "ctrl-space"))
        XCTAssertEqual(binding.keystroke.uiInput, " ")
        XCTAssertEqual(binding.keystroke.modifiers, [.control])
        XCTAssertEqual(binding.title, "Show Completions")
    }

    func testEscInVimInsertModeWithPopupDismissesOnlyPopup() async throws {
        let document = NativeEditorDocument(
            path: "/remote/ws/a.py", text: "", baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        view.layoutIfNeeded()
        view.vimEnabled = true
        XCTAssertNotNil(view.vimController)

        view.feedVimKey(.char("i"))
        XCTAssertEqual(view.vimCurrentMode, .insert, "precondition: Vim insert mode")

        let backend = FakeCompletionBackend()
        backend.fixedItems = [completionItem("print", detail: "builtin")]
        view.completionPopupController.backend = backend
        view.completionPopupController.manualTrigger(
            text: view.text, caretCharacterIndex: view.caretCharIndex,
            path: document.path, isRemote: true, isPreview: false)
        await expectEventually {
            view.completionPopupController.presentation.isVisible
        }
        view.refreshCompletionPopup()
        XCTAssertTrue(view.hasVisibleCompletionPopup)

        // First Esc: popup dismisses, Vim stays in insert mode.
        view.insertText("\u{1B}")
        XCTAssertFalse(view.hasVisibleCompletionPopup)
        XCTAssertEqual(view.vimCurrentMode, .insert)

        // Second Esc with the popup hidden: existing Vim behaviour,
        // exits insert back to normal.
        view.insertText("\u{1B}")
        XCTAssertEqual(view.vimCurrentMode, .normal)
    }

    // MARK: - Popup view geometry

    func testPopupViewHidesWithoutCaretRectAndFlipsAboveNearBottom() {
        let popup = CompletionPopupView(frame: .zero)
        let rows = (0..<12).map { CompletionPopupRow(label: "item\($0)", detail: "detail") }
        let snapshot = CompletionPopupSnapshot(rows: rows, selectedIndex: 0, isVisible: true)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 800)

        // Unknown caret rect: hide instead of misplacing the popup.
        popup.show(
            snapshot: snapshot, caretRect: nil, editorBounds: bounds, theme: .kestrelNight)
        XCTAssertFalse(popup.isShowingPopup)
        XCTAssertTrue(popup.isHidden)

        // Off-screen caret rect: also hidden.
        popup.show(
            snapshot: snapshot, caretRect: CGRect(x: 10, y: 900, width: 2, height: 18),
            editorBounds: bounds, theme: .kestrelNight)
        XCTAssertFalse(popup.isShowingPopup)

        // Caret near the bottom flips the popup above the caret and
        // clamps inside the editor bounds; at most 8 rows are visible.
        let nearBottom = CGRect(x: 50, y: 780, width: 2, height: 18)
        popup.show(
            snapshot: snapshot, caretRect: nearBottom, editorBounds: bounds,
            theme: .kestrelNight)
        XCTAssertTrue(popup.isShowingPopup)
        XCTAssertLessThanOrEqual(popup.frame.maxY, bounds.maxY)
        XCTAssertLessThan(popup.frame.maxY, nearBottom.minY)
        XCTAssertEqual(
            popup.frame.height,
            CGFloat(CompletionPopupView.maxVisibleRows) * CompletionPopupView.rowHeight)

        // Near the right edge it clamps horizontally.
        let nearRight = CGRect(x: 395, y: 20, width: 2, height: 18)
        popup.show(
            snapshot: snapshot, caretRect: nearRight, editorBounds: bounds,
            theme: .kestrelNight)
        XCTAssertTrue(popup.isShowingPopup)
        XCTAssertLessThanOrEqual(popup.frame.maxX, bounds.maxX)

        // Empty/hidden snapshot hides.
        popup.show(
            snapshot: CompletionPopupSnapshot(rows: [], selectedIndex: 0, isVisible: false),
            caretRect: nearRight, editorBounds: bounds, theme: .kestrelNight)
        XCTAssertFalse(popup.isShowingPopup)
        XCTAssertTrue(popup.isHidden)
    }
}
