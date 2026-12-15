import Foundation

/// One editable document in a single editor window. Each window scene owns
/// its own model instance, so two Stage Manager windows never share text.
public struct EditorDocument: Identifiable, Equatable {
    public var path: String
    public var text: String
    public var isDirty: Bool = false

    public var id: String { path }

    public init(path: String, text: String, isDirty: Bool = false) {
        self.path = path
        self.text = text
        self.isDirty = isDirty
    }

    public var reference: FileReference { FileReference(path: path) }
    public var displayName: String { reference.displayName }
}

/// Everything needed to restore one editor scene after it is relaunched by
/// the system (scene-state restoration). Serialized with JSON so it can ride
/// in `@SceneStorage`, `NSUserActivity.userInfo`, or `UserDefaults`.
public struct EditorSceneRestorationState: Codable, Equatable {
    public var selectedFilePath: String?
    public var openFilePaths: [String]
    /// Text of documents the user edited (dirty documents only, so restoring
    /// an untouched window stays tiny).
    public var documentTexts: [String: String]
    public var cursorLine: Int
    public var cursorColumn: Int
    public var sidebarVisible: Bool
    public var layoutModeRawValue: String?

    public init(
        selectedFilePath: String? = nil,
        openFilePaths: [String] = [],
        documentTexts: [String: String] = [:],
        cursorLine: Int = 1,
        cursorColumn: Int = 1,
        sidebarVisible: Bool = true,
        layoutModeRawValue: String? = nil
    ) {
        self.selectedFilePath = selectedFilePath
        self.openFilePaths = openFilePaths
        self.documentTexts = documentTexts
        self.cursorLine = max(1, cursorLine)
        self.cursorColumn = max(1, cursorColumn)
        self.sidebarVisible = sidebarVisible
        self.layoutModeRawValue = layoutModeRawValue
    }

    public static let empty = EditorSceneRestorationState()

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public var encodedJSONString: String {
        guard let data = try? encoded() else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    public static func decoded(from data: Data) -> EditorSceneRestorationState? {
        try? JSONDecoder().decode(EditorSceneRestorationState.self, from: data)
    }

    public static func decoded(fromJSONString json: String) -> EditorSceneRestorationState? {
        guard !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
        return decoded(from: data)
    }
}

/// Per-window editor state: the documents open in this scene, the selection,
/// and restoration. Swift owns this platform glue; buffer/engine work stays
/// in kestrel-core behind `KestrelCore` (issue #1).
public final class EditorWindowModel: ObservableObject {
    @Published public private(set) var documents: [EditorDocument]
    @Published public var selectedFileID: String?
    @Published public var sidebarVisible: Bool = true
    @Published public var cursorLine: Int = 1
    @Published public var cursorColumn: Int = 1

    public static let userActivityType = "com.willcraig.kestrel.editorScene"
    public static let userActivityRestorationKey = "restorationState"

    public init(restoration: EditorSceneRestorationState? = nil, initialFile: FileReference? = nil) {
        let texts = restoration?.documentTexts ?? [:]
        documents = SampleProject.documents(documentTexts: texts)
        sidebarVisible = restoration?.sidebarVisible ?? true
        cursorLine = restoration?.cursorLine ?? 1
        cursorColumn = restoration?.cursorColumn ?? 1

        if let restoration, !restoration.openFilePaths.isEmpty {
            apply(restoration)
        }
        if let initialFile, !initialFile.path.isEmpty {
            _ = open(initialFile)
        }
        if selectedFileID == nil {
            selectedFileID = documents.first?.id
        }
        if restoration?.selectedFilePath != nil, documents.contains(where: { $0.id == restoration?.selectedFilePath }) {
            selectedFileID = restoration?.selectedFilePath
        }
    }

    public var selectedDocument: EditorDocument? {
        documents.first { $0.id == selectedFileID }
    }

    public func document(forPath path: String) -> EditorDocument? {
        documents.first { $0.path == path }
    }

    /// Opens (or focuses) a file in this window and selects it.
    @discardableResult
    public func open(_ reference: FileReference) -> EditorDocument {
        if let existing = document(forPath: reference.path) {
            selectedFileID = existing.id
            return existing
        }
        let document = EditorDocument(path: reference.path, text: "")
        documents.append(document)
        selectedFileID = document.id
        return document
    }

    public func select(path: String) {
        guard document(forPath: path) != nil else { return }
        selectedFileID = path
    }

    public func updateText(_ text: String, forPath path: String) {
        guard let index = documents.firstIndex(where: { $0.path == path }) else { return }
        if documents[index].text != text {
            documents[index].text = text
            documents[index].isDirty = true
        }
    }

    /// Imports a file dropped from the Files app (or another window) into
    /// this window's document list. Returns nil for unreadable files.
    @discardableResult
    public func importFile(at url: URL) -> EditorDocument? {
        if let existing = document(forPath: url.path) {
            selectedFileID = existing.id
            return existing
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let document = EditorDocument(path: url.path, text: contents, isDirty: true)
        documents.append(document)
        selectedFileID = document.id
        return document
    }

    /// Opens a real UTF-8 file from disk clean (not dirty), or focuses it
    /// if already open (preserving unsaved edits). Returns false if the
    /// file can't be read as UTF-8 text. Used for workspace files, whose
    /// folder access is held by `WorkspaceSession` (issue #10).
    @discardableResult
    public func openTextFile(at url: URL) -> Bool {
        if let existing = document(forPath: url.path) {
            selectedFileID = existing.id
            return true
        }
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }
        documents.append(EditorDocument(path: url.path, text: contents))
        selectedFileID = url.path
        return true
    }

    /// Writes a document's text back to its path atomically and clears its
    /// dirty flag. Only absolute paths (real workspace files) are saved —
    /// starter-sample documents use relative paths with no backing file.
    /// Returns false if there is no such document or the write fails.
    @discardableResult
    public func saveDocument(forPath path: String) -> Bool {
        guard path.hasPrefix("/"),
              let index = documents.firstIndex(where: { $0.path == path }) else {
            return false
        }
        do {
            try documents[index].text.write(
                to: URL(fileURLWithPath: path),
                atomically: true,
                encoding: .utf8
            )
            documents[index].isDirty = false
            return true
        } catch {
            return false
        }
    }

    public func restorationState(layoutMode: AdaptiveLayoutMode? = nil) -> EditorSceneRestorationState {
        var dirtyTexts: [String: String] = [:]
        for document in documents where document.isDirty {
            dirtyTexts[document.path] = document.text
        }
        return EditorSceneRestorationState(
            selectedFilePath: selectedFileID,
            openFilePaths: documents.map(\.path),
            documentTexts: dirtyTexts,
            cursorLine: cursorLine,
            cursorColumn: cursorColumn,
            sidebarVisible: sidebarVisible,
            layoutModeRawValue: layoutMode?.rawValue
        )
    }

    public func apply(_ restoration: EditorSceneRestorationState) {
        for path in restoration.openFilePaths where document(forPath: path) == nil {
            documents.append(EditorDocument(path: path, text: restoration.documentTexts[path] ?? ""))
        }
        for (path, text) in restoration.documentTexts {
            if let imported = document(forPath: path) {
                updateText(text, forPath: path)
                _ = imported
            } else {
                documents.append(EditorDocument(path: path, text: text, isDirty: true))
            }
        }
        if let selected = restoration.selectedFilePath, document(forPath: selected) != nil {
            selectedFileID = selected
        }
        sidebarVisible = restoration.sidebarVisible
        cursorLine = restoration.cursorLine
        cursorColumn = restoration.cursorColumn
    }

    // MARK: - Per-scene persistence (`UserDefaults`, keyed by scene)

    public static func persistenceKey(scenePersistentIdentifier: String) -> String {
        "kestrel.editorScene.\(scenePersistentIdentifier)"
    }

    public func saveRestoration(to defaults: UserDefaults, key: String, layoutMode: AdaptiveLayoutMode? = nil) {
        guard let data = try? restorationState(layoutMode: layoutMode).encoded() else { return }
        defaults.set(data, forKey: key)
    }

    public static func loadRestoration(from defaults: UserDefaults, key: String) -> EditorSceneRestorationState? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return EditorSceneRestorationState.decoded(from: data)
    }

    // MARK: - `NSUserActivity` restoration

    public func makeUserActivity(layoutMode: AdaptiveLayoutMode? = nil) -> NSUserActivity {
        let activity = NSUserActivity(activityType: Self.userActivityType)
        if let data = try? restorationState(layoutMode: layoutMode).encoded() {
            activity.userInfo = [Self.userActivityRestorationKey: data]
        }
        return activity
    }

    public static func restorationState(from activity: NSUserActivity?) -> EditorSceneRestorationState? {
        guard let activity,
              activity.activityType == userActivityType,
              let data = activity.userInfo?[userActivityRestorationKey] as? Data
        else { return nil }
        return EditorSceneRestorationState.decoded(from: data)
    }
}

/// The starter project every new window opens with — an Advent of Code
/// workspace the user can immediately edit in. Kept in Swift (platform
/// glue) until kestrel-core owns real file IO (issue #1).
public enum SampleProject {
    public static let solutionPath = "advent-of-code/day-01/solution.py"
    public static let inputPath = "advent-of-code/day-01/input.txt"
    public static let notesPath = "advent-of-code/day-01/notes.md"

    public static func documents(documentTexts: [String: String]) -> [EditorDocument] {
        var documents: [EditorDocument] = [
            EditorDocument(path: solutionPath, text: documentTexts[solutionPath] ?? """
            # Advent of Code — Day 1
            # Paste your real input into input.txt (sidebar), then run solve()
            # on your Mac / remote host. The sample input checks the template.

            import pathlib


            def solve(text: str) -> int:
                numbers = [int(line) for line in text.split() if line.strip()]
                return sum(numbers)


            if __name__ == "__main__":
                here = pathlib.Path(__file__).parent
                data = (here / "input.txt").read_text(encoding="utf-8")
                print(solve(data))
            """),
            EditorDocument(path: inputPath, text: documentTexts[inputPath] ?? """
            1000
            2000
            3000
            """),
            EditorDocument(path: notesPath, text: documentTexts[notesPath] ?? """
            # Day 1 notes

            - [ ] Read the puzzle twice
            - [ ] Replace the sample input with today's input
            - [ ] solve() returns the part 1 answer
            - [ ] Double-check against the sample in the puzzle text
            """),
        ]
        // Texts carried in a restoration state are edits the user made
        // before the scene was relaunched, so they come back dirty.
        for index in documents.indices where documentTexts[documents[index].path] != nil {
            documents[index].isDirty = true
        }
        return documents
    }
}
