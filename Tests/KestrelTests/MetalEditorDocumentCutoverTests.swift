import KestrelBuffer
import KestrelEditor
import UIKit
import XCTest

@testable import Kestrel

/// Focused U1c1 document-authority cutover coverage: MetalEditorView /
/// MetalEditorRepresentable attach to NativeEditorDocument, route all
/// edits/selection/undo/IME through the document's single Editor, and
/// refresh from external document mutations without stale text/caret.
@MainActor
final class MetalEditorDocumentCutoverTests: XCTestCase {

    private func makeView(
        _ text: String, path: String = "/tmp/cutover.txt"
    ) -> (MetalEditorView, NativeEditorDocument) {
        let document = NativeEditorDocument(
            path: path, text: text, baseline: .currentText)
        let view = MetalEditorView(document: document)
        return (view, document)
    }

    private func placedCaret(
        at charIndex: Int, in view: MetalEditorView
    ) {
        let offset16 = view.utf16Offset(forCharIndex: charIndex)
        view.setSelectedTextRange(EditorTextRange(
            startOffset16: offset16, endOffset16: offset16))
    }

    private func select(
        _ range: Range<Int>, in view: MetalEditorView
    ) {
        view.setSelectedTextRange(EditorTextRange(
            startOffset16: view.utf16Offset(forCharIndex: range.lowerBound),
            endOffset16: view.utf16Offset(forCharIndex: range.upperBound)))
    }

    // MARK: - Attach / detach

    func testViewAttachAndDetachReadDocumentState() {
        let (view, document) = makeView("hello")
        XCTAssertTrue(view.document === document)
        XCTAssertEqual(view.text, "hello")
        XCTAssertEqual(view.selectedRange, 0..<0)

        view.detach()
        XCTAssertNil(view.document)
        XCTAssertEqual(view.text, "")
        XCTAssertEqual(view.caretCharIndex, 0)
        XCTAssertFalse(view.undoManager?.canUndo ?? true)
    }

    // MARK: - Single authority + model projection

    func testViewEditsFlowThroughAttachedDocumentAndModelProjection() throws {
        let model = EditorWindowModel(memoryWatchdog: MemoryWatchdog(
            availableMemoryProvider: { 8 * 1024 * 1024 * 1024 },
            observeMemoryWarnings: false))
        let path = SampleProject.solutionPath
        let document = try XCTUnwrap(model.nativeDocument(forPath: path))
        let original = document.text
        let view = MetalEditorView(document: document)
        placedCaret(at: 0, in: view)

        view.insertText("X")

        XCTAssertEqual(document.text, "X" + original)
        XCTAssertEqual(view.text, document.text)
        XCTAssertEqual(view.caretCharIndex, 1)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(model.document(forPath: path)?.text, document.text,
                       "the model's projection refreshes from the same document")
        XCTAssertTrue(model.document(forPath: path)?.isDirty ?? false)
        document.flushUndoGroup()
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        // The view must not have replaced the model's onChange hook:
        // direct document mutations still refresh the @Published projection.
        let before = document.undoTree.transactionCount
        let replaced = try document.replaceRange(
            0..<1, with: "Y",
            selectionsAfter: SelectionSet([.cursor(1)]))
        XCTAssertEqual(replaced.transaction?.edits.count, 1)
        XCTAssertEqual(document.text, "Y" + original)
        XCTAssertEqual(model.document(forPath: path)?.text, "Y" + original)
        XCTAssertEqual(document.undoTree.transactionCount, before + 1)

        // Selection/status projection updates from the document change.
        var changes: [NativeEditorDocument.Change] = []
        let token = document.addChangeObserver { changes.append($0) }
        placedCaret(at: 2, in: view)
        document.removeChangeObserver(token)
        let change = try XCTUnwrap(changes.last)
        XCTAssertEqual(change.selectedRange, 2..<2)
        XCTAssertEqual(change.caretLine, 1)
        XCTAssertEqual(change.caretColumn, 3)
    }

    // MARK: - Undo / redo via document (no local Snapshot stack)

    func testViewUndoRedoRoutesThroughDocumentUndoManager() throws {
        let (view, document) = makeView("abc")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        placedCaret(at: 3, in: view)
        view.insertText("d")
        XCTAssertEqual(view.text, "abcd")
        XCTAssertTrue(document.canUndo)
        document.flushUndoGroup()
        XCTAssertEqual(document.undoTree.transactionCount, 1,
                       "the edit belongs to the document's undo tree")
        XCTAssertTrue(view.undoManager?.canUndo == true)

        view.undoManager?.undo()
        XCTAssertEqual(document.text, "abc")
        XCTAssertEqual(view.text, "abc")
        XCTAssertTrue(document.canRedo)
        XCTAssertTrue(view.undoManager?.canRedo == true)

        view.undoManager?.redo()
        XCTAssertEqual(document.text, "abcd")
        XCTAssertEqual(view.text, "abcd")

        // Find/replace through the view is one standalone document undo step.
        let countBefore = document.undoTree.transactionCount
        view.applyFindReplace(EditorFindReplaceRequest(
            range: 0..<view.text.count, insertion: "xyz"))
        XCTAssertEqual(view.text, "xyz")
        XCTAssertEqual(document.undoTree.transactionCount, countBefore + 1)
        view.undoManager?.undo()
        XCTAssertEqual(view.text, "abcd")
    }

    // MARK: - Document switches

    func testDocumentSwitchResetsViewStateAndPreservesPerDocumentSelection() {
        let a = NativeEditorDocument(
            path: "/tmp/a.txt",
            text: "alpha\nbeta\ngamma\ndelta\nepsilon",
            baseline: .currentText)
        let b = NativeEditorDocument(
            path: "/tmp/b.txt", text: "gamma", baseline: .currentText)
        let view = MetalEditorView(document: a)
        view.frame = CGRect(x: 0, y: 0, width: 200, height: 10)
        select(2..<5, in: view)
        XCTAssertEqual(view.selectedRange, 2..<5)
        XCTAssertEqual(view.caretCharIndex, 5)
        XCTAssertEqual(view.selectionAnchor, 2)

        // Dirty state and undo belong to a.
        placedCaret(at: 5, in: view)
        view.insertText("!")
        XCTAssertEqual(a.text, "alpha!\nbeta\ngamma\ndelta\nepsilon")

        // Switch to b: selection comes from b, transient state resets.
        view.attach(document: b)
        XCTAssertTrue(view.document === b)
        XCTAssertEqual(view.text, "gamma")
        XCTAssertEqual(view.selectedRange, 0..<0)
        XCTAssertEqual(view.caretCharIndex, 0)
        XCTAssertEqual(view.scrollOffset, .zero)
        view.applyPointerScrollOffset(CGPoint(x: 0, y: 50))
        XCTAssertNotEqual(view.scrollOffset, .zero)
        select(1..<4, in: view)
        XCTAssertEqual(b.primarySelectionRange, 1..<4)
        placedCaret(at: 5, in: view)
        view.insertText("?")
        XCTAssertEqual(b.text, "gamma?")

        // Switch back to a: its selection was stored on the document and
        // the view's scroll resets rather than leaking b's offset.
        view.attach(document: a)
        XCTAssertTrue(view.document === a)
        XCTAssertEqual(view.text, "alpha!\nbeta\ngamma\ndelta\nepsilon")
        XCTAssertEqual(view.caretCharIndex, 6)
        XCTAssertEqual(view.selectedRange, 6..<6)
        XCTAssertEqual(view.scrollOffset, .zero)

        // Per-document undo stacks stay isolated.
        view.undoManager?.undo()
        XCTAssertEqual(a.text, "alpha\nbeta\ngamma\ndelta\nepsilon")
        XCTAssertEqual(b.text, "gamma?")
        view.attach(document: b)
        XCTAssertTrue(b.canUndo)
        view.undoManager?.undo()
        XCTAssertEqual(b.text, "gamma")
        XCTAssertEqual(view.text, "gamma")
    }

    // MARK: - External document updates / reloads

    func testExternalDocumentMutationRefreshesAttachedView() throws {
        let (view, document) = makeView("abc")
        placedCaret(at: 3, in: view)

        _ = try document.insertText("!")

        XCTAssertEqual(document.text, "abc!")
        XCTAssertEqual(view.text, "abc!",
                       "view reads the refreshed document snapshot")
        XCTAssertEqual(view.caretCharIndex, 4)
        XCTAssertEqual(view.selectedRange, 4..<4)

        _ = try document.setCursor(at: 1)
        XCTAssertEqual(view.caretCharIndex, 1)
        XCTAssertEqual(view.selectedRange, 1..<1)

        // View edit after an external change still mutates the same document.
        view.insertText("X")
        XCTAssertEqual(document.text, "aXbc!")
        XCTAssertEqual(view.text, "aXbc!")
    }

    func testExternalDocumentReloadClearsStaleTextAndCaret() throws {
        let (view, document) = makeView("old\nlines")
        placedCaret(at: 9, in: view)
        XCTAssertEqual(view.caretCharIndex, 9)

        let metadata = NativeEditorDocument.DocumentMetadata(
            origin: .local,
            fileBytes: 11,
            degradation: .none,
            holdsFullText: true,
            baseline: .currentText)
        XCTAssertTrue(document.reloadFromBuffer(
            Buffer.fromText("new\ncontent"), metadata: metadata))

        XCTAssertEqual(view.text, "new\ncontent")
        XCTAssertEqual(document.text, "new\ncontent")
        let expectedHead = document.primarySelection?.head ?? 0
        XCTAssertEqual(view.caretCharIndex, expectedHead)
        XCTAssertLessThanOrEqual(view.caretCharIndex, document.text.count)
        XCTAssertEqual(view.selectedRange,
                       (document.primarySelectionRange ?? 0..<0))

        // Stale cache is gone: next edit still lands in the reloaded buffer.
        placedCaret(at: 3, in: view)
        view.insertText("!")
        XCTAssertEqual(document.text, "new!\ncontent")
        XCTAssertEqual(view.text, "new!\ncontent")
    }

    // MARK: - IME marked text through document composition

    func testViewMarkedCompositionCommitsOneUndoAndRoutesThroughDocument() throws {
        let (view, document) = makeView("ab")
        placedCaret(at: 2, in: view)

        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertEqual(view.text, "abに")
        XCTAssertEqual(document.text, "abに")
        XCTAssertTrue(document.isComposingMarkedText)
        XCTAssertNotNil(view.markedTextRange)
        XCTAssertEqual(document.undoTree.transactionCount, 0,
                       "composition preview records no undo branch")

        view.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertEqual(view.text, "abにほ",
                       "marked update replaces the previous span, never appends")
        XCTAssertEqual(document.markedCompositionRange, 2..<4)
        XCTAssertEqual(document.undoTree.transactionCount, 0)

        view.unmarkText()
        XCTAssertEqual(view.text, "abにほ")
        XCTAssertNil(view.markedTextRange)
        XCTAssertFalse(document.isComposingMarkedText)
        XCTAssertEqual(document.undoTree.transactionCount, 1,
                       "the committed composition is one undo step")
        XCTAssertEqual(view.caretCharIndex, 4)

        view.undoManager?.undo()
        XCTAssertEqual(view.text, "ab")
        XCTAssertEqual(document.text, "ab")
        view.undoManager?.redo()
        XCTAssertEqual(view.text, "abにほ")
        XCTAssertEqual(document.text, "abにほ")
    }

    func testViewMarkedCancelRestoresReplacedSelectionWithoutUndo() {
        let (view, document) = makeView("hello world")
        select(6..<11, in: view)
        var hostChanges: [NativeEditorDocument.Change] = []
        view.onDocumentChange = { hostChanges.append($0) }

        view.setMarkedText("わーるど", selectedRange: NSRange(location: 4, length: 0))
        XCTAssertEqual(view.text, "hello わーるど")
        XCTAssertTrue(document.isComposingMarkedText)

        view.setMarkedText(nil, selectedRange: NSRange())
        XCTAssertEqual(view.text, "hello world")
        XCTAssertEqual(document.text, "hello world")
        XCTAssertFalse(document.isComposingMarkedText)
        XCTAssertNil(view.markedTextRange)
        XCTAssertEqual(view.selectedRange, 6..<11,
                       "cancel restores the pre-composition selection")
        XCTAssertEqual(document.undoTree.transactionCount, 0,
                       "cancel records no undo branch")
        assertHostChangeMatchesDocument(hostChanges.last, document: document)
        XCTAssertEqual(hostChanges.last?.selectedRange, 6..<11)
        XCTAssertEqual(hostChanges.last?.caretLine, 1)
        XCTAssertEqual(hostChanges.last?.caretColumn, 12)
    }

    func testViewMarkedCompositionSkipsVimMirrorUntilCommit() {
        let (view, document) = makeView("abc")
        view.vimEnabled = true
        XCTAssertNotNil(view.vimController)
        placedCaret(at: 2, in: view)

        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertEqual(document.text, "abにc")
        XCTAssertEqual(view.vimController?.lastSnapshot?.text, "abc",
                       "marked-text preview must not route to Vim")

        view.unmarkText()
        XCTAssertEqual(document.text, "abにc")
        XCTAssertEqual(view.vimController?.lastSnapshot?.text, "abにc",
                       "committed composition syncs to the Vim mirror once")
    }

    func testViewMarkedCompositionHandlesEmojiSurrogateBoundary() {
        let (view, document) = makeView("a🇺🇸b")
        // Select the flag grapheme (UTF-16 1..<5).
        view.setSelectedTextRange(EditorTextRange(startOffset16: 1, endOffset16: 5))
        XCTAssertEqual(view.selectedRange, 1..<2)

        view.setMarkedText("😀x", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertEqual(document.text, "a😀xb")
        XCTAssertEqual(view.text, "a😀xb")
        XCTAssertEqual(document.markedCompositionRange, 1..<3)
        XCTAssertEqual(document.markedCompositionUTF16Range, 1..<4)
        // Caret at UTF-16 2 is after the emoji scalar, never mid-surrogate.
        XCTAssertEqual(view.caretCharIndex, 2)
        XCTAssertEqual(view.selectedRange, 2..<2)

        view.unmarkText()
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        view.undoManager?.undo()
        XCTAssertEqual(view.text, "a🇺🇸b")
        XCTAssertEqual(view.selectedRange, 1..<2,
                       "undo restores the flag selection without splitting it")
    }

    // MARK: - Host change callbacks (B1)

    func testHostDocumentChangeFiresForViewEditsCaretMovesAndSwitch() throws {
        let document = NativeEditorDocument(
            path: "/tmp/host.txt", text: "one\ntwo", baseline: .currentText)
        let view = MetalEditorView(document: document)
        var changes: [NativeEditorDocument.Change] = []
        view.onDocumentChange = { changes.append($0) }

        placedCaret(at: 5, in: view)
        let caretChange = try XCTUnwrap(changes.last)
        XCTAssertEqual(caretChange.selectedRange, 5..<5)
        XCTAssertEqual(caretChange.caretLine, 2)
        XCTAssertEqual(caretChange.caretColumn, 2)
        XCTAssertEqual(view.caretCharIndex, 5)

        view.insertText("!")
        let editChange = try XCTUnwrap(changes.last)
        XCTAssertEqual(document.text, "one\nt!wo")
        XCTAssertEqual(editChange.selectedRange, 6..<6)
        XCTAssertEqual(editChange.caretLine, 2)
        XCTAssertEqual(editChange.caretColumn, 3)
        XCTAssertEqual(view.caretCharIndex, 6)

        view.deleteBackward()
        let deleteChange = try XCTUnwrap(changes.last)
        XCTAssertEqual(document.text, "one\ntwo")
        XCTAssertEqual(deleteChange.selectedRange, 5..<5)
        XCTAssertEqual(deleteChange.caretLine, 2)
        XCTAssertEqual(deleteChange.caretColumn, 2)

        // Text setter also emits a current host projection.
        view.text = "alpha\nbeta"
        let setterChange = try XCTUnwrap(changes.last)
        XCTAssertEqual(setterChange.selectedRange, document.primarySelectionRange)
        XCTAssertEqual(setterChange.caretLine, document.currentChange().caretLine)
        XCTAssertEqual(setterChange.caretColumn, document.currentChange().caretColumn)

        // IME commit emits even though the composed text was already
        // previewed and no fold/text field changed at commit boundary.
        var commitChanges: [NativeEditorDocument.Change] = []
        view.onDocumentChange = { commitChanges.append($0) }
        placedCaret(at: 2, in: view)
        commitChanges.removeAll()
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertEqual(commitChanges.last?.caretColumn, 4)
        commitChanges.removeAll()
        view.unmarkText()
        let commitChange = try XCTUnwrap(commitChanges.last)
        XCTAssertEqual(commitChange.id, document.id)
        XCTAssertEqual(commitChange.caretLine, 1)
        XCTAssertEqual(commitChange.caretColumn, 4)

        // Attach/switch emits the selected document's caret/line/column.
        let other = NativeEditorDocument(
            path: "/tmp/other.txt", text: "gamma\ndelta", baseline: .currentText)
        _ = try other.setSelection(anchor: 6, head: 11)
        var switched: [NativeEditorDocument.Change] = []
        view.onDocumentChange = { switched.append($0) }
        view.attach(document: other)
        let switchChange = try XCTUnwrap(switched.last)
        XCTAssertEqual(switchChange.id, "/tmp/other.txt")
        XCTAssertEqual(switchChange.selectedRange, 6..<11)
        XCTAssertEqual(switchChange.caretLine, 2)
        XCTAssertEqual(switchChange.caretColumn, 6)
    }

    func testDeferredHostBatchCoalescesUntilNextMainTurn() {
        let (view, document) = makeView("ab")
        var changes: [NativeEditorDocument.Change] = []
        let delivered = expectation(description: "deferred host change delivered")
        view.onDocumentChange = { change in
            changes.append(change)
            if changes.count == 1 { delivered.fulfill() }
        }
        view.withDeferredHostDocumentChange {
            view.insertText("X")
            viewedCaretMove(view)
        }
        XCTAssertEqual(document.text, "Xab")
        XCTAssertTrue(changes.isEmpty,
                      "no synchronous host state mutation inside a view update batch")
        wait(for: [delivered], timeout: 1.0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(changes.count, 1,
                       "coalesced batch emits one current projection")
        XCTAssertEqual(changes.last?.selectedRange, document.primarySelectionRange)
        XCTAssertEqual(view.caretCharIndex, 1)
    }

    private func viewedCaretMove(_ view: MetalEditorView) {
        placedCaret(at: 1, in: view)
    }

    func testHostTextSetterClampsScrollAndNotifies() {
        let longText = (0..<100).map { "line \($0)" }.joined(separator: "\n")
        let (view, document) = makeView(longText)
        view.frame = CGRect(x: 0, y: 0, width: 200, height: 1000)
        view.applyPointerScrollOffset(CGPoint(x: 0, y: 500))
        XCTAssertGreaterThan(view.scrollOffset.y, 0)
        var changes: [NativeEditorDocument.Change] = []
        view.onDocumentChange = { changes.append($0) }
        view.text = "short"
        XCTAssertEqual(document.text, "short")
        XCTAssertEqual(view.text, "short")
        XCTAssertEqual(view.scrollOffset, .zero,
                       "host text setter clamps scroll after content shrinks")
        XCTAssertEqual(changes.last?.selectedRange, document.primarySelectionRange)
    }

    // MARK: - IME fold-sync safety (B2)

    func testFoldSyncDuringCompositionDoesNotCommitUntilUnmark() throws {
        let source = "class A {\n    int alpha = 1;\n    int beta = 2;\n}\n"
        let document = NativeEditorDocument(
            path: "/tmp/Compose.java", text: source, baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.highlightFilename = "/tmp/Compose.java"
        _ = view.syncFoldsForCurrentText()
        XCTAssertFalse(document.foldRanges.isEmpty)
        XCTAssertTrue(view.applyFoldActionInView("close", line: 0))
        XCTAssertFalse(document.foldState.hiddenLines.isEmpty)

        placedCaret(at: 0, in: view)
        view.setMarkedText("X", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertTrue(document.isComposingMarkedText)
        XCTAssertNotNil(view.markedTextRange)
        let foldVersionDuringPreview = document.foldVersion

        // Display-link / filename / Vim callers share syncFolds and must
        // not terminate the active composition or install folds.
        XCTAssertFalse(view.syncFoldsForCurrentText())
        view.highlightFilename = "/tmp/Other.java"
        view.vimFilename = "/tmp/Other.java"
        XCTAssertTrue(document.isComposingMarkedText)
        XCTAssertNotNil(view.markedTextRange)
        XCTAssertEqual(document.foldVersion, foldVersionDuringPreview)
        XCTAssertEqual(document.undoTree.transactionCount, 0)

        // Commit clears marked text, records one undo step, refreshes
        // folds and notifies delegate/host observers.
        let spy = CutoverInputDelegateSpy()
        view.inputDelegate = spy
        var textChanges = 0
        var hostChanges: [NativeEditorDocument.Change] = []
        view.onTextChange = { _, _ in textChanges += 1 }
        view.onDocumentChange = { hostChanges.append($0) }
        view.unmarkText()

        XCTAssertFalse(document.isComposingMarkedText)
        XCTAssertNil(view.markedTextRange)
        XCTAssertEqual(document.text, "X" + source)
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        XCTAssertGreaterThanOrEqual(spy.textChangeCount, 1)
        XCTAssertGreaterThanOrEqual(textChanges, 1)
        XCTAssertEqual(hostChanges.last?.selectedRange, document.primarySelectionRange)
        XCTAssertEqual(hostChanges.last?.foldVersion, document.foldVersion)
    }

    // MARK: - Priority follow-ups

    func testPreviewOnlyDocumentFailsClosedForAllViewMutations() {
        let document = NativeEditorDocument(
            path: "/tmp/preview.txt",
            text: "bounded excerpt",
            baseline: .currentText,
            degradation: .previewOnly,
            holdsFullText: false)
        XCTAssertTrue(document.isPreviewOnly)
        let view = MetalEditorView(document: document)
        var hostChanges: [NativeEditorDocument.Change] = []
        view.onDocumentChange = { hostChanges.append($0) }

        view.insertText("X")
        view.deleteBackward()
        view.applyFindReplace(EditorFindReplaceRequest(range: 0..<1, insertion: "Y"))
        view.performColumnEdit(ranges: [0..<1], insertions: ["Z"])
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        view.text = "changed"

        XCTAssertEqual(document.text, "bounded excerpt")
        XCTAssertEqual(view.text, "bounded excerpt")
        XCTAssertFalse(document.isComposingMarkedText)
        XCTAssertNil(view.markedTextRange)
        XCTAssertFalse(document.canUndo)
        XCTAssertEqual(document.undoTree.transactionCount, 0)
        XCTAssertTrue(hostChanges.isEmpty)
    }

    func testVimEnabledToggleAndDocumentSwitchPreserveSelectionAnchor() throws {
        let a = NativeEditorDocument(
            path: "/tmp/a.txt", text: "alpha beta", baseline: .currentText)
        let view = MetalEditorView(document: a)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        view.setSelectedTextRange(EditorTextRange(startOffset16: 0, endOffset16: 5))
        XCTAssertEqual(view.selectedRange, 0..<5)
        var hostChanges: [NativeEditorDocument.Change] = []
        view.onDocumentChange = { hostChanges.append($0) }

        view.vimEnabled = true
        XCTAssertEqual(view.selectedRange, 0..<5,
                       "enabling Vim preserves the existing selection anchor")
        XCTAssertEqual(view.selectionAnchor, 0)
        XCTAssertEqual(view.caretCharIndex, 5)
        XCTAssertEqual(hostChanges.last?.selectedRange, 0..<5,
                       "last host callback is the restored selection, not the collapsed install step")
        XCTAssertFalse(view.selectionStartHandleView.isHidden,
                       "restored selection refreshes handles/overlays")

        let b = NativeEditorDocument(
            path: "/tmp/b.txt", text: "gamma delta", baseline: .currentText)
        _ = try b.setSelection(anchor: 6, head: 11)
        view.attach(document: b)
        XCTAssertEqual(view.selectedRange, 6..<11,
                       "Vim-enabled attach preserves the new document's anchor")
        XCTAssertEqual(view.selectionAnchor, 6)
        XCTAssertEqual(view.caretCharIndex, 11)
        XCTAssertEqual(hostChanges.last?.selectedRange, 6..<11)

        view.attach(document: a)
        XCTAssertEqual(view.selectedRange, 0..<5,
                       "switching back restores the preserved anchor with Vim on")
        XCTAssertEqual(view.selectionAnchor, 0)
        XCTAssertEqual(hostChanges.last?.selectedRange, 0..<5)
    }

    func testVimRuntimePreservesSelectionAcrossLoadVimrcAndPendingSwitch() throws {
        let suiteName = "MetalEditorDocumentCutoverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let vimUI = VimUIState(defaults: defaults)
        XCTAssertTrue(vimUI.isEnabled)

        let a = NativeEditorDocument(
            path: "/tmp/vim-a.txt", text: "alpha beta", baseline: .currentText)
        let view = MetalEditorView(document: a)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        var hostChanges: [NativeEditorDocument.Change] = []
        view.onDocumentChange = { hostChanges.append($0) }
        view.setSelectedTextRange(EditorTextRange(startOffset16: 0, endOffset16: 5))
        view.vimEnabled = true
        XCTAssertEqual(view.selectedRange, 0..<5)

        // Direct vimrc load (startup/file-watcher path) must not collapse
        // the preserved selection via its applied snapshot.
        let warnings = view.loadVimrc("set number\n")
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertEqual(view.selectedRange, 0..<5)
        XCTAssertEqual(hostChanges.last?.selectedRange, 0..<5)

        // Representable switch ordering with the persistent pending
        // vimrc request: reset coordinator, attach with deferred Vim,
        // then scheduled Vim install + pending vimrc application.
        vimUI.requestVimrcLoad(text: "set number\n")
        let b = NativeEditorDocument(
            path: "/tmp/vim-b.txt", text: "gamma delta", baseline: .currentText)
        _ = try b.setSelection(anchor: 6, head: 11)
        let representable = MetalEditorRepresentable(document: b, vimUI: vimUI)
        let coordinator = representable.makeCoordinator()
        coordinator.parent = representable
        coordinator.resetForDocumentSwitch()
        view.attach(
            document: b,
            vimFilename: nil,
            highlightFilename: nil,
            vimWorkspaceRoot: nil,
            deferVimInstall: true)
        coordinator.scheduleVimAfterDocumentSwitch(on: view)
        coordinator.applyPendingVimrcIfNeeded(to: view)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        XCTAssertTrue(view.document === b)
        XCTAssertEqual(view.selectedRange, 6..<11)
        XCTAssertEqual(hostChanges.last?.selectedRange, 6..<11)
        XCTAssertTrue(vimUI.vimrcWarnings.isEmpty)
        XCTAssertNotNil(view.vimController)
        XCTAssertEqual(view.vimController?.lastSnapshot?.text, b.text)
    }

    func testIMECompositionSurvivesVimHardwareKeysAndVimrcLoad() throws {
        let source = "class A {\n    int alpha = 1;\n}\n"
        let document = NativeEditorDocument(
            path: "/tmp/ime-vim.java", text: source, baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.highlightFilename = "/tmp/ime-vim.java"
        _ = view.syncFoldsForCurrentText()
        view.vimEnabled = true
        XCTAssertNotNil(view.vimController)
        placedCaret(at: 0, in: view)

        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertTrue(document.isComposingMarkedText)
        XCTAssertNotNil(view.markedTextRange)
        let previewText = document.text
        let undoBefore = document.undoTree.transactionCount
        let snapshotText = view.vimController?.lastSnapshot?.text
        XCTAssertEqual(snapshotText, source,
                       "marked preview stays out of the Vim mirror")

        // Hardware arrow key while composing must not feed Vim, apply a
        // stale snapshot, or pre-commit the composition.
        let commands = EditorKeyCommands.makeUIKeyCommands(actionSelector: #selector(
            MetalEditorView.handleEditorKeyCommand(_:)))
        let binding = try XCTUnwrap(EditorKeyCommands.all.first { $0.action == .moveRight })
        let command = try XCTUnwrap(commands.first {
            $0.input == binding.keystroke.uiInput
                && $0.modifierFlags == binding.keystroke.modifiers.uiKeyModifierFlags
        })
        view.handleEditorKeyCommand(command)
        XCTAssertTrue(document.isComposingMarkedText)
        XCTAssertNotNil(view.markedTextRange)
        XCTAssertEqual(document.text, previewText)
        XCTAssertEqual(document.undoTree.transactionCount, undoBefore)
        XCTAssertEqual(view.vimController?.lastSnapshot?.text, snapshotText)

        // Vimrc load during composition must keep the marked preview.
        let warnings = view.loadVimrc("set number\n")
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertTrue(document.isComposingMarkedText)
        XCTAssertNotNil(view.markedTextRange)
        XCTAssertEqual(document.text, previewText)
        XCTAssertEqual(document.undoTree.transactionCount, undoBefore)

        // Commit is the first point Vim sees the composed text.
        view.unmarkText()
        XCTAssertFalse(document.isComposingMarkedText)
        XCTAssertNil(view.markedTextRange)
        XCTAssertEqual(document.text, "に" + source)
        XCTAssertEqual(document.undoTree.transactionCount, undoBefore + 1)
        XCTAssertEqual(view.vimController?.lastSnapshot?.text, "に" + source)
    }

    func testDocumentObserverRemovalAndReentrantMutationCoalesce() throws {
        let document = NativeEditorDocument(
            path: "/tmp/obs.txt", text: "abc", baseline: .currentText)
        var firstChanges: [NativeEditorDocument.Change] = []
        var secondCalls = 0
        var secondToken: UUID?
        let firstToken = document.addChangeObserver { change in
            firstChanges.append(change)
            if let token = secondToken {
                document.removeChangeObserver(token)
                secondToken = nil
            }
            if firstChanges.count == 1 {
                // Reentrant mutation from inside an observer must not
                // recurse; it coalesces into the trailing notification.
                _ = try? document.insertText("!")
            }
        }
        secondToken = document.addChangeObserver { _ in
            secondCalls += 1
        }
        _ = try document.insertText("X")

        XCTAssertEqual(document.text, "X!abc")
        XCTAssertEqual(firstChanges.count, 2,
                       "outer change plus one coalesced trailing change")
        XCTAssertEqual(secondCalls, 0,
                       "observer removed during notification is skipped")
        XCTAssertEqual(firstChanges.last?.selectedRange,
                       document.primarySelectionRange)

        document.removeChangeObserver(firstToken)
        let emitted = firstChanges.count
        _ = try document.setCursor(at: 0)
        XCTAssertEqual(firstChanges.count, emitted,
                       "removed observer receives no later change")
        XCTAssertEqual(document.currentChange().selectedRange, 0..<0)
    }

    func testViewEditEmitsOneDocumentChangeWithoutRecursiveFoldSync() throws {
        let source = "class A {\n    int alpha = 1;\n    int beta = 2;\n}\n"
        let document = NativeEditorDocument(
            path: "/tmp/One.java", text: source, baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.highlightFilename = "/tmp/One.java"
        _ = view.syncFoldsForCurrentText()
        XCTAssertFalse(document.foldRanges.isEmpty)
        placedCaret(at: 0, in: view)
        var onChangeChanges: [NativeEditorDocument.Change] = []
        document.onChange = { onChangeChanges.append($0) }
        var observerChanges: [NativeEditorDocument.Change] = []
        let token = document.addChangeObserver { observerChanges.append($0) }
        defer {
            document.removeChangeObserver(token)
            document.onChange = nil
        }
        var hostChanges: [NativeEditorDocument.Change] = []
        view.onDocumentChange = { hostChanges.append($0) }

        view.insertText("X")

        XCTAssertEqual(onChangeChanges.count, 1)
        XCTAssertEqual(observerChanges.count, 1,
                       "syntax fold install coalesces into the edit change")
        XCTAssertEqual(observerChanges.last?.foldVersion, document.foldVersion,
                       "observer Change carries the final fold version")
        XCTAssertEqual(onChangeChanges.last?.foldVersion, document.foldVersion)
        XCTAssertEqual(hostChanges.count, 1)
        XCTAssertEqual(hostChanges.last?.foldVersion, document.foldVersion,
                       "host projection carries the final fold version")
        XCTAssertEqual(hostChanges.last?.selectedRange, document.primarySelectionRange)
    }

    func testHostPayloadsForColumnFindRevealAndUndo() throws {
        let document = NativeEditorDocument(
            path: "/tmp/payloads.txt", text: "abcd\nef\nghijkl", baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        var changes: [NativeEditorDocument.Change] = []
        view.onDocumentChange = { changes.append($0) }

        view.performColumnEdit(
            ranges: [1..<3, 6..<7, 9..<11], insertions: ["X", "X", "X"])
        XCTAssertEqual(view.text, "aXd\neX\ngXjkl")
        assertHostChangeMatchesDocument(changes.last, document: document)

        changes.removeAll()
        view.applyFindReplace(EditorFindReplaceRequest(range: 0..<3, insertion: "Y"))
        XCTAssertEqual(view.text, "Y\neX\ngXjkl")
        assertHostChangeMatchesDocument(changes.last, document: document)

        changes.removeAll()
        view.reveal(line: 2, column: 1, selectionRange: 2..<4)
        XCTAssertEqual(view.selectedRange, 2..<4)
        assertHostChangeMatchesDocument(changes.last, document: document)

        changes.removeAll()
        view.undoManager?.undo()
        XCTAssertEqual(view.text, "aXd\neX\ngXjkl")
        assertHostChangeMatchesDocument(changes.last, document: document)

        changes.removeAll()
        view.undoManager?.undo()
        XCTAssertEqual(view.text, "abcd\nef\nghijkl")
        assertHostChangeMatchesDocument(changes.last, document: document)
    }

    func testFilenameFoldInstallOutsideEditRefreshesHostAndVersions() {
        let source = "class A {\n    int alpha = 1;\n}\n"
        let document = NativeEditorDocument(
            path: "/tmp/FileFold.java", text: source, baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        var changes: [NativeEditorDocument.Change] = []
        view.onDocumentChange = { changes.append($0) }

        let beforeInstall = document.foldVersion
        view.highlightFilename = "/tmp/FileFold.java"
        XCTAssertGreaterThan(document.foldVersion, beforeInstall)
        XCTAssertEqual(changes.last?.foldVersion, document.foldVersion)
        XCTAssertFalse(document.foldRanges.isEmpty)

        changes.removeAll()
        let beforeClear = document.foldVersion
        view.highlightFilename = nil
        XCTAssertGreaterThan(document.foldVersion, beforeClear)
        XCTAssertEqual(changes.last?.foldVersion, document.foldVersion,
                       "silent fold clear outside edit still emits current host version")
        XCTAssertTrue(document.foldRanges.isEmpty)
    }

    private func assertHostChangeMatchesDocument(
        _ change: NativeEditorDocument.Change?,
        document: NativeEditorDocument,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let change else {
            XCTFail("expected host document change", file: file, line: line)
            return
        }
        XCTAssertEqual(change, document.currentChange(), file: file, line: line)
    }
}

private final class CutoverInputDelegateSpy: NSObject, UITextInputDelegate {
    private(set) var textChangeCount = 0
    private(set) var selectionChangeCount = 0

    func textWillChange(_ textInput: UITextInput?) {}
    func selectionWillChange(_ textInput: UITextInput?) {}

    func textDidChange(_ textInput: UITextInput?) {
        textChangeCount += 1
    }

    func selectionDidChange(_ textInput: UITextInput?) {
        selectionChangeCount += 1
    }

    @available(iOS 18.4, *)
    func conversationContext(_ context: UIConversationContext?, didChange textInput: UITextInput?) {}
}
