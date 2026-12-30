import Foundation
import KestrelLsp

/// One row shown in the caret completion popup.
struct CompletionPopupRow: Equatable {
    var label: String
    var detail: String?
}

/// Presentation snapshot the host's UIKit popup view renders.
struct CompletionPopupSnapshot: Equatable {
    var rows: [CompletionPopupRow] = []
    var selectedIndex: Int = 0
    var isVisible: Bool = false
}

/// Language-server seam for the completion popup. The shell supplies
/// the remote LSP-backed implementation; tests supply scripted fakes.
@MainActor
protocol CompletionPopupBackend: AnyObject {
    var isReady: Bool { get }
    var hasError: Bool { get }
    var triggerCharacters: [String] { get }
    func syncDocument(path: String, text: String) async
    func fetchCompletions(
        path: String,
        text: String,
        line: Int,
        character: Int
    ) async throws -> [RemoteCompletionItem]
}

/// Remote LSP implementation of `CompletionPopupBackend`: syncs the
/// current text through `didChangeIfOpen` and then asks the session
/// for completions. Capabilities are read through the engine's
/// already-parsed `completionProvider` (no new parsing here).
@MainActor
final class RemoteLspCompletionBackend: CompletionPopupBackend {
    var lspProvider: () -> RemoteLspSession?

    init(lspProvider: @escaping () -> RemoteLspSession? = { nil }) {
        self.lspProvider = lspProvider
    }

    private var lsp: RemoteLspSession? { lspProvider() }

    var isReady: Bool { lsp?.isReady ?? false }

    var hasError: Bool { lsp?.failureMessage != nil }

    var triggerCharacters: [String] {
        guard let capabilities = lsp?.serverCapabilities,
              let policy = TriggerPolicy.fromCapabilities(capabilities) else { return [] }
        return policy.triggerCharacters
    }

    func syncDocument(path: String, text: String) async {
        guard let lsp else { return }
        await lsp.didChangeIfOpen(path: path, text: text)
    }

    func fetchCompletions(
        path: String,
        text: String,
        line: Int,
        character: Int
    ) async throws -> [RemoteCompletionItem] {
        guard let lsp else { throw RemoteLspError.notStarted }
        return try await lsp.completion(path: path, line: line, character: character)
    }
}

/// Coordination logic for the caret completion popup: runs the pure
/// trigger planner, owns the generation counter and the single
/// "current" in-flight request slot (a newer request supersedes an
/// older one, whose response is discarded by generation), refilters
/// locally through the engine's `CompletionSession.refilter`, and
/// turns accepts into word-range replacement plans. No UIKit or
/// SwiftUI view dependency; the host renders `presentation`.
@MainActor
final class CompletionPopupController {
    typealias DebounceScheduler = @MainActor (
        _ delayMilliseconds: Int,
        _ work: @escaping @MainActor () -> Void
    ) -> @MainActor () -> Void

    struct DocumentSnapshot: Equatable {
        var text: String
        var caretCharacterIndex: Int
        var path: String
        var isRemote: Bool
        var isPreview: Bool
    }

    var backend: CompletionPopupBackend?
    /// Called whenever `presentation` changes.
    var onChange: (() -> Void)?
    /// Manual request failures (auto failures are silent no-ops).
    var onError: ((Error) -> Void)?
    /// Manual invoke when no server is ready/available.
    var onUnavailable: (() -> Void)?
    /// Host apply hook for an accepted completion: scalar range in the
    /// document's replaceRange units and the expanded replacement.
    /// Returns whether the replace actually applied; `false` (or no
    /// hook) rolls the controller back to document truth.
    var onReplaceText: ((Range<Int>, String) -> Bool)?

    private(set) var presentation = CompletionPopupSnapshot()
    private(set) var planner: CompletionTriggerPlanner

    private var document = DocumentSnapshot(
        text: "", caretCharacterIndex: 0, path: "", isRemote: false, isPreview: false)
    private var hasDocumentSnapshot = false
    private var engineSession: CompletionSession?
    private var matches: [CompletionMatch] = []
    private var selectedIndex = 0
    private var generation: UInt64 = 0
    private var requestInFlightGeneration: UInt64?
    private var debounceCancel: (() -> Void)?

    private let debounceMilliseconds: Int
    private let refilterLimit: Int
    private let now: () -> Int
    private let scheduler: DebounceScheduler

    init(
        debounceMilliseconds: Int = 300,
        refilterLimit: Int = DEFAULT_COMPLETION_LIMIT,
        now: @escaping () -> Int = { Int(ProcessInfo.processInfo.systemUptime * 1000) },
        scheduler: @escaping DebounceScheduler = CompletionPopupController.dispatchScheduler
    ) {
        self.debounceMilliseconds = max(0, debounceMilliseconds)
        self.refilterLimit = refilterLimit
        self.now = now
        self.scheduler = scheduler
        self.planner = CompletionTriggerPlanner(debounceMilliseconds: max(0, debounceMilliseconds))
    }

    static let dispatchScheduler: DebounceScheduler = { delayMilliseconds, work in
        let item = DispatchWorkItem {
            MainActor.assumeIsolated { work() }
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(max(0, delayMilliseconds)), execute: item)
        return { item.cancel() }
    }

    // MARK: - Host lifecycle

    /// Seeds the current document/caret without treating it as an edit
    /// (document open / attach).
    func seedDocument(
        text: String,
        caretCharacterIndex: Int,
        path: String,
        isRemote: Bool,
        isPreview: Bool
    ) {
        document = DocumentSnapshot(
            text: text, caretCharacterIndex: caretCharacterIndex, path: path,
            isRemote: isRemote, isPreview: isPreview)
        hasDocumentSnapshot = true
        planner.reset()
    }

    /// Clears session, presentation and trigger state (document switch).
    func reset() {
        cancelDebounce()
        generation &+= 1
        requestInFlightGeneration = nil
        engineSession = nil
        matches = []
        selectedIndex = 0
        planner.reset()
        hasDocumentSnapshot = false
        publishPresentation()
    }

    /// Document edit/caret callback. Diffs the text against the last
    /// snapshot to classify the edit (single inserted character /
    /// deletion / other) and feeds the pure planner.
    func documentDidChange(
        text: String,
        caretCharacterIndex: Int,
        path: String,
        isRemote: Bool,
        isPreview: Bool
    ) {
        let previous = document
        let updated = DocumentSnapshot(
            text: text, caretCharacterIndex: caretCharacterIndex, path: path,
            isRemote: isRemote, isPreview: isPreview)
        document = updated
        guard hasDocumentSnapshot else {
            hasDocumentSnapshot = true
            return
        }
        if previous.path != path {
            reset()
            document = updated
            hasDocumentSnapshot = true
            return
        }
        if previous.text == text {
            guard previous.caretCharacterIndex != caretCharacterIndex else { return }
            handle(planner.cursorMoved(conditions: currentConditions()))
            return
        }
        guard let backend, backend.isReady else {
            // No ready language server: dismiss stale UI but never
            // issue an auto request (silent no-op).
            if currentConditions().isSessionActive {
                handle(.dismiss)
            } else {
                cancelDebounce()
                planner.cursorMoved(conditions: currentConditions())
            }
            return
        }
        switch CompletionDocumentEditClassifier.classify(
            oldText: previous.text, newText: text) {
        case .inserted(let character):
            handle(planner.inserted(
                String(character), at: now(), conditions: currentConditions()))
        case .deleted:
            handle(planner.deletedBackward(at: now(), conditions: currentConditions()))
        case .other:
            handle(planner.cursorMoved(conditions: currentConditions()))
        }
    }

    /// Manual trigger (Ctrl+Space) with a fresh document snapshot from
    /// the editor view. Works regardless of the last typed character
    /// when the server is ready; may surface an unavailable/error state.
    func manualTrigger(
        text: String,
        caretCharacterIndex: Int,
        path: String,
        isRemote: Bool,
        isPreview: Bool
    ) {
        document = DocumentSnapshot(
            text: text, caretCharacterIndex: caretCharacterIndex, path: path,
            isRemote: isRemote, isPreview: isPreview)
        hasDocumentSnapshot = true
        let conditions = currentConditions()
        let decision = planner.manual(at: now(), conditions: conditions)
        if case .none = decision, !conditions.isEligibleForAuto {
            onUnavailable?()
        }
        handle(decision)
    }

    /// Debounce timer callback (the scheduler invokes this).
    func debounceTimerFired() {
        debounceCancel = nil
        let decision = planner.timerFired(at: now(), conditions: currentConditions())
        if case .none = decision, let deadline = planner.pendingAutoDeadlineMilliseconds {
            // Fired before the deadline (clock granularity): re-arm for
            // the remaining time instead of dropping the request.
            armAutoDebounce(deadlineMilliseconds: deadline)
            return
        }
        handle(decision)
    }

    /// Esc / explicit dismissal: closes the popup and suppresses
    /// identifier auto-triggers until the next trigger character or
    /// manual invoke. Never feeds the Vim engine.
    func dismissByUser() {
        cancelDebounce()
        planner.suppressAfterDismissal()
        dismissSession()
    }

    // MARK: - Selection / accept

    func moveSelection(by delta: Int) {
        guard presentation.isVisible, !matches.isEmpty else { return }
        let target = max(0, min(matches.count - 1, selectedIndex + delta))
        guard target != selectedIndex else { return }
        selectedIndex = target
        publishPresentation()
    }

    func select(index: Int) {
        guard presentation.isVisible, matches.indices.contains(index) else { return }
        selectedIndex = index
        publishPresentation()
    }

    /// Accepts the highlighted item. Returns true when an item was
    /// replaced into the document through `onReplaceText`.
    @discardableResult
    func acceptSelected() -> Bool {
        guard presentation.isVisible, matches.indices.contains(selectedIndex) else { return false }
        let item = matches[selectedIndex].item
        let rawInsertion = item.insertText ?? item.label
        let plan = CompletionAcceptPlanner.plan(
            text: document.text,
            caretCharacterIndex: document.caretCharacterIndex,
            insertionText: rawInsertion)

        // Compute the expected post-edit snapshot; it is committed to
        // the controller state only after the host confirms the
        // replaceRange actually applied (a failed accept must leave the
        // snapshot aligned with document truth so the next edit
        // classifies correctly — review S4, office-appliance P2).
        let characters = Array(document.text)
        let lower = plan.characterRange.lowerBound
        let upper = plan.characterRange.upperBound
        let newText = String(characters[..<lower]) + plan.replacement
            + String(characters[upper...])
        let newCaret = lower + plan.replacement.count
        var updated = document
        updated.text = newText
        updated.caretCharacterIndex = newCaret

        guard onReplaceText?(plan.scalarRange, plan.replacement) == true else {
            return false
        }
        document = updated
        hasDocumentSnapshot = true

        cancelDebounce()
        planner.reset()
        dismissSession()
        return true
    }

    // MARK: - Request lifecycle

    private func currentConditions() -> CompletionTriggerConditions {
        let backend = backend
        let inFlight = requestInFlightGeneration != nil
            && requestInFlightGeneration == generation
        return CompletionTriggerConditions(
            isRemote: document.isRemote,
            isPreview: document.isPreview,
            isServerReady: backend?.isReady ?? false,
            hasError: backend?.hasError ?? false,
            isSessionActive: engineSession != nil || inFlight,
            triggerCharacters: backend?.triggerCharacters ?? [])
    }

    private func handle(_ decision: CompletionTriggerDecision) {
        switch decision {
        case .none:
            break
        case .scheduleAuto(let deadline):
            cancelDebounce()
            armAutoDebounce(deadlineMilliseconds: deadline)
        case .requestAuto:
            cancelDebounce()
            startRequest(manual: false)
        case .requestManual:
            cancelDebounce()
            startRequest(manual: true)
        case .refilter:
            cancelDebounce()
            refilterLocally()
        case .dismiss:
            cancelDebounce()
            dismissSession()
        }
    }

    private func startRequest(manual: Bool) {
        guard let backend else {
            if manual { onUnavailable?() }
            return
        }
        guard backend.isReady else {
            if manual { onUnavailable?() }
            return
        }
        let snapshot = document
        guard !snapshot.path.isEmpty else { return }
        let position = CompletionLspPosition.position(
            in: snapshot.text, caretCharacterIndex: snapshot.caretCharacterIndex)

        generation &+= 1
        let requestGeneration = generation
        requestInFlightGeneration = requestGeneration

        Task { @MainActor [weak self, weak backend] in
            guard let self, let backend else { return }
            await backend.syncDocument(path: snapshot.path, text: snapshot.text)
            guard requestGeneration == self.generation else { return }
            do {
                let items = try await backend.fetchCompletions(
                    path: snapshot.path,
                    text: snapshot.text,
                    line: position.line,
                    character: position.character)
                guard requestGeneration == self.generation else { return }
                if self.requestInFlightGeneration == requestGeneration {
                    self.requestInFlightGeneration = nil
                }
                self.applyFetchedItems(items)
            } catch {
                guard requestGeneration == self.generation else { return }
                if self.requestInFlightGeneration == requestGeneration {
                    self.requestInFlightGeneration = nil
                }
                if manual {
                    self.onError?(error)
                }
                // Auto-trigger errors are a silent no-op.
            }
        }
    }

    private func applyFetchedItems(_ items: [RemoteCompletionItem]) {
        let mapped = items.map { item in
            CompletionItem(
                label: item.label,
                detail: item.detail,
                insertText: item.insertText)
        }
        let policy = TriggerPolicy(
            triggerCharacters: backend?.triggerCharacters ?? [],
            resolveProvider: false)
        engineSession = CompletionSession(
            policy: policy, items: mapped, isIncomplete: false)
        selectedIndex = 0
        refilterLocally()
    }

    /// Local refilter through the engine's fuzzy `CompletionSession`;
    /// never touches the network.
    private func refilterLocally() {
        guard let engineSession else { return }
        let query = CompletionWordRange.query(
            in: document.text, caretCharacterIndex: document.caretCharacterIndex)
        matches = engineSession.refilter(query: query, limit: refilterLimit)
        selectedIndex = 0
        publishPresentation()
    }

    private func dismissSession() {
        generation &+= 1
        requestInFlightGeneration = nil
        engineSession = nil
        matches = []
        selectedIndex = 0
        publishPresentation()
    }

    private func publishPresentation() {
        let rows = matches.map {
            CompletionPopupRow(label: $0.item.label, detail: $0.item.detail)
        }
        presentation = CompletionPopupSnapshot(
            rows: rows,
            selectedIndex: max(0, min(selectedIndex, max(0, rows.count - 1))),
            isVisible: engineSession != nil && !rows.isEmpty)
        onChange?()
    }

    private func armAutoDebounce(deadlineMilliseconds: Int) {
        let delay = max(0, deadlineMilliseconds - now())
        debounceCancel = scheduler(delay) { [weak self] in
            self?.debounceTimerFired()
        }
    }

    private func cancelDebounce() {
        debounceCancel?()
        debounceCancel = nil
    }
}

/// Single-character edit classifier used by the controller's
/// document-diff hook. Multi-character replacements (paste, undo,
/// selection replacement) are `.other` and only dismiss the session.
enum CompletionDocumentEditClassifier {
    enum Kind: Equatable {
        case inserted(Character)
        case deleted
        case other
    }

    static func classify(oldText: String, newText: String) -> Kind {
        let old = Array(oldText)
        let new = Array(newText)
        let shared = min(old.count, new.count)
        var prefix = 0
        while prefix < shared, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] {
            suffix += 1
        }
        let removed = old.count - prefix - suffix
        let insertedCount = new.count - prefix - suffix
        if removed == 0, insertedCount == 1 {
            return .inserted(new[prefix])
        }
        if removed == 1, insertedCount == 0 {
            return .deleted
        }
        return .other
    }
}
