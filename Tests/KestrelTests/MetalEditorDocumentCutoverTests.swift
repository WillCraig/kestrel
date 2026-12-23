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
}
