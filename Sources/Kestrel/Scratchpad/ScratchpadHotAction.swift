import Foundation

/// What ⌘⇧J / "Open Scratchpad" should do for the window's current folder.
enum ScratchpadOpenEffect: Equatable {
    /// The window is already rooted at the Scratchpad. Tabs and cursor stay.
    case none
    /// Open the Scratchpad root and restore the session saved for it.
    case openAndRestore
}

/// Where the current workspace sits relative to the Scratchpad folder.
enum ScratchpadRelationship: Equatable {
    case outside
    case root
    case descendant
}

/// Pure decision for the Scratchpad hot action (issue #71).
enum ScratchpadHotAction {
    static func relationship(currentWorkspace: URL?, scratchpadRoot: URL) -> ScratchpadRelationship {
        guard let currentWorkspace else { return .outside }
        let current = standardizedPath(currentWorkspace)
        let root = standardizedPath(scratchpadRoot)
        if current == root { return .root }
        if current.hasPrefix(root + "/") { return .descendant }
        return .outside
    }

    /// Already at the Scratchpad root: do nothing. Anywhere else,
    /// including a project subfolder opened as its own workspace,
    /// open the root and restore the Scratchpad's own session.
    static func effect(currentWorkspace: URL?, scratchpadRoot: URL) -> ScratchpadOpenEffect {
        switch relationship(currentWorkspace: currentWorkspace, scratchpadRoot: scratchpadRoot) {
        case .root:
            return .none
        case .outside, .descendant:
            return .openAndRestore
        }
    }

    static func standardizedPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path
        if path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }
}

/// Palette id, title, and shortcut hint for "Open Scratchpad".
enum ScratchpadCommand {
    static let openID = "open-scratchpad"
    static let openTitle = "Open Scratchpad"
    static let openShortcut = "⌘⇧J"
    /// Palette id and title for "New Scratch File" (issue #73).
    static let newFileID = "new-scratch-file"
    static let newFileTitle = "New Scratch File"
}

/// Home Screen quick actions. `newFile` is routed through the same
/// scene path as Open Scratchpad; creating the timestamped file is
/// issue #73.
enum ScratchpadQuickAction: String, Equatable {
    case open = "com.willcraig.kestrel.scratchpad.open"
    case newFile = "com.willcraig.kestrel.scratchpad.new-file"

    init?(shortcutType: String) {
        self.init(rawValue: shortcutType)
    }
}

extension Notification.Name {
    static let kestrelScratchpadQuickAction = Notification.Name("kestrel.scratchpad.quickAction")
}

/// Holds a quick action that arrived before the editor window existed,
/// and posts it when the app is already running.
final class ScratchpadQuickActionCenter {
    static let shared = ScratchpadQuickActionCenter()

    static let userInfoKey = "action"

    private let lock = NSLock()
    private var pendingAction: ScratchpadQuickAction?
    private let notificationCenter: NotificationCenter

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }

    /// Cold launch: the shortcut is in the scene connection options.
    /// The window takes it when it appears.
    func rememberForLaunch(_ action: ScratchpadQuickAction) {
        lock.lock()
        pendingAction = action
        lock.unlock()
    }

    /// App already running: `application(_:performActionFor:completionHandler:)`.
    func deliver(_ action: ScratchpadQuickAction) {
        lock.lock()
        pendingAction = action
        lock.unlock()
        notificationCenter.post(
            name: .kestrelScratchpadQuickAction,
            object: nil,
            userInfo: [Self.userInfoKey: action.rawValue])
    }

    func takePending() -> ScratchpadQuickAction? {
        lock.lock()
        defer { lock.unlock() }
        let action = pendingAction
        pendingAction = nil
        return action
    }

    static func action(from notification: Notification) -> ScratchpadQuickAction? {
        guard let raw = notification.userInfo?[userInfoKey] as? String else { return nil }
        return ScratchpadQuickAction(shortcutType: raw)
    }
}

/// The Scratchpad's tabs, selection, and cursor, stored apart from
/// per-scene restoration so jumping back does not depend on whichever
/// workspace the window had open last.
struct ScratchpadSessionStore {
    static let defaultsKey = "kestrel.scratchpad.session"

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = ScratchpadSessionStore.defaultsKey) {
        self.defaults = defaults
        self.key = key
    }

    func load() -> EditorSceneRestorationState? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return EditorSceneRestorationState.decoded(from: data)
    }

    func save(_ state: EditorSceneRestorationState) {
        guard let data = try? state.encoded() else { return }
        defaults.set(data, forKey: key)
    }
}
