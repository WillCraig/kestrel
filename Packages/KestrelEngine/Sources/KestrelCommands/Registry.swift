// Port of `core/crates/commands/src/registry.rs`.
//
// The command registry: every action in Kestrel is a named command with a
// stable id, title, category and optional description.

import Foundation

/// A stable, namespaced command identifier such as `editor.undo`.
public struct CommandId: Hashable, Comparable, Sendable, CustomStringConvertible,
    ExpressibleByStringLiteral, ExpressibleByStringInterpolation
{
    public let rawValue: String

    public init(_ id: String) {
        self.rawValue = id
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    /// Creates an id from anything string-like.
    public static func new(_ id: String) -> CommandId {
        CommandId(id)
    }

    /// The id as a string.
    public var asString: String { rawValue }

    /// Whether the id is empty. Empty ids are rejected by the registry.
    public var isEmpty: Bool { rawValue.isEmpty }

    public var description: String { rawValue }

    public static func < (lhs: CommandId, rhs: CommandId) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A palette grouping for commands, e.g. `editor`, `finder` or `terminal`.
public struct Category: Hashable, Comparable, Sendable, CustomStringConvertible,
    ExpressibleByStringLiteral, ExpressibleByStringInterpolation
{
    public let rawValue: String

    public init(_ category: String) {
        self.rawValue = category
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    public static func new(_ category: String) -> Category {
        Category(category)
    }

    public var asString: String { rawValue }
    public var description: String { rawValue }

    public static func < (lhs: Category, rhs: Category) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A single named action: an id, a human-readable title for the command
/// palette, and a category grouping. An optional longer description can be
/// attached with `withDescription`.
public struct Command: Equatable, Hashable, Sendable {
    /// Stable namespaced id, e.g. `workbench.showCommands`.
    public var id: CommandId
    /// Human-readable title shown in the command palette.
    public var title: String
    /// Palette grouping, e.g. `editor`.
    public var category: Category
    /// Optional longer description shown in the palette.
    public var description: String?

    /// Creates a command from an id, title and category.
    public init(
        id: String,
        title: String,
        category: String,
        description: String? = nil
    ) {
        self.id = CommandId(id)
        self.title = title
        self.category = Category(category)
        self.description = description
    }

    public init(
        id: CommandId,
        title: String,
        category: Category,
        description: String? = nil
    ) {
        self.id = id
        self.title = title
        self.category = category
        self.description = description
    }

    /// Attaches a longer palette description.
    public func withDescription(_ description: String) -> Command {
        var copy = self
        copy.description = description
        return copy
    }
}

/// Why `CommandRegistry.register` rejected a command.
public enum RegisterError: Error, Equatable, Hashable, CustomStringConvertible, LocalizedError, Sendable {
    /// The command id was empty.
    case emptyId
    /// A command with this id is already registered.
    case duplicateId(CommandId)

    public var description: String {
        switch self {
        case .emptyId:
            return "command id must not be empty"
        case .duplicateId(let id):
            return "duplicate command id: \(id)"
        }
    }

    public var errorDescription: String? { description }
}

/// An ordered set of commands, indexed by id.
///
/// Registration order is preserved (the palette lists commands in it) and
/// lookups by id are hash-map fast. There is no interior mutability and no
/// locking: in the editor the registry is built at startup and then read.
public struct CommandRegistry: Sendable {
    private var list: [Command] = []
    private var index: [CommandId: Int] = [:]

    /// Creates an empty registry.
    public init() {}

    /// Creates a registry pre-populated with Kestrel's built-in commands.
    ///
    /// These ids are the defaults the default keymap (`Keymap.withDefaults`,
    /// resource `default.json`) binds against — with one exception:
    /// `vim.toNormalMode` is bound by the Vim layer (resource `vim.json`),
    /// which only applies when Vim mode is on.
    public static func withDefaults() -> CommandRegistry {
        var registry = CommandRegistry()
        for command in [
            Command(id: "workbench.showCommands", title: "Show Commands", category: "workbench")
                .withDescription("Open the command palette"),
            Command(id: "finder.show", title: "Show File Finder", category: "finder"),
            Command(id: "editor.find", title: "Find", category: "editor"),
            Command(id: "editor.undo", title: "Undo", category: "editor"),
            Command(id: "editor.redo", title: "Redo", category: "editor"),
            Command(id: "editor.save", title: "Save", category: "file"),
            Command(
                id: "editor.openKeybindings",
                title: "Open Keyboard Shortcuts",
                category: "editor"
            ),
            Command(id: "workbench.toggleTerminal", title: "Toggle Terminal", category: "terminal"),
            // Additions for the default keymap (issue #53): every command
            // below has a binding in default.json, except `vim.toNormalMode`,
            // which is bound by the Vim layer (vim.json). Raw text input
            // (typing, cut / copy / paste) deliberately has no command here:
            // UIKit and the Vim engine own those keys.
            Command(id: "editor.findNext", title: "Find Next", category: "editor"),
            Command(id: "editor.findPrevious", title: "Find Previous", category: "editor"),
            Command(id: "editor.replace", title: "Find and Replace", category: "editor"),
            Command(id: "editor.goToLine", title: "Go to Line…", category: "editor"),
            Command(id: "editor.selectAll", title: "Select All", category: "editor"),
            Command(id: "editor.addCursorBelow", title: "Add Cursor Below", category: "editor"),
            Command(id: "editor.addCursorAbove", title: "Add Cursor Above", category: "editor"),
            Command(
                id: "editor.selectAllOccurrences",
                title: "Select All Occurrences",
                category: "editor"
            )
            .withDescription("Select every occurrence of the current word"),
            Command(id: "editor.formatDocument", title: "Format Document", category: "editor"),
            Command(id: "editor.toggleLineComment", title: "Toggle Line Comment", category: "editor"),
            Command(id: "editor.saveAll", title: "Save All", category: "file"),
            Command(id: "file.new", title: "New File", category: "file"),
            Command(id: "workbench.closeTab", title: "Close Tab", category: "workbench"),
            Command(id: "workbench.nextTab", title: "Next Tab", category: "workbench"),
            Command(id: "workbench.previousTab", title: "Previous Tab", category: "workbench"),
            Command(id: "workbench.showSettings", title: "Show Settings", category: "workbench"),
            Command(id: "workbench.toggleWordWrap", title: "Toggle Word Wrap", category: "workbench"),
            Command(id: "tasks.run", title: "Run Current Task", category: "tasks")
                .withDescription("Build and run the current file's task"),
            Command(id: "vim.toggleMode", title: "Toggle Vim Mode", category: "vim")
                .withDescription("Toggle modal Vim editing"),
            Command(id: "vim.toNormalMode", title: "Vim: Enter Normal Mode", category: "vim")
                .withDescription("Leave insert, visual or replace mode for normal mode"),
        ] {
            try! registry.register(command)
        }
        return registry
    }

    /// Creates a registry with the built-in defaults plus every IdeaVim
    /// command spec (see `ideavimCommands`). This is the registry the shell
    /// builds when Vim mode is available, so the palette, keymap validation
    /// and `editor.moveLineDown`-style bindings from an ideavimrc resolve.
    public static func withDefaultsAndIdeavim() -> CommandRegistry {
        var registry = withDefaults()
        registry.registerIdeavim()
        return registry
    }

    /// Registers every command from `ideavimCommands` that is not already
    /// registered. Returns how many were added. Registration order of existing
    /// commands is preserved; new commands append in spec order.
    @discardableResult
    public mutating func registerIdeavim() -> Int {
        var added = 0
        for command in ideavimCommands() {
            if (try? register(command)) != nil {
                added += 1
            }
        }
        return added
    }

    /// Registers a command.
    ///
    /// Throws `RegisterError.emptyId` for an empty id and
    /// `RegisterError.duplicateId` when the id is already registered; the
    /// registry is unchanged in both cases.
    public mutating func register(_ command: Command) throws {
        if command.id.isEmpty {
            throw RegisterError.emptyId
        }
        if index[command.id] != nil {
            throw RegisterError.duplicateId(command.id)
        }
        index[command.id] = list.count
        list.append(command)
    }

    /// Looks up a command by id.
    public func get(_ id: CommandId) -> Command? {
        guard let i = index[id] else { return nil }
        return list[i]
    }

    /// Looks up a command by id string.
    public func getByStr(_ id: String) -> Command? {
        get(CommandId(id))
    }

    /// Whether a command with this id is registered.
    public func contains(_ id: CommandId) -> Bool {
        index[id] != nil
    }

    /// Removes a command by id, preserving the order of the rest.
    /// Returns the removed command, if there was one.
    @discardableResult
    public mutating func remove(_ id: CommandId) -> Command? {
        guard let i = index.removeValue(forKey: id) else { return nil }
        let command = list.remove(at: i)
        if i < list.count {
            for pos in i..<list.count {
                index[list[pos].id] = pos
            }
        }
        return command
    }

    /// Drops all commands.
    public mutating func clear() {
        list.removeAll()
        index.removeAll()
    }

    /// All commands in registration order.
    public var commands: [Command] { list }

    /// Number of registered commands.
    public var count: Int { list.count }

    /// Number of registered commands (Rust `len`).
    public var len: Int { list.count }

    /// Whether no commands are registered.
    public var isEmpty: Bool { list.isEmpty }

    /// Iterates over the commands in one category, in registration order.
    public func byCategory(_ category: Category) -> [Command] {
        list.filter { $0.category == category }
    }
}

extension CommandRegistry: Sequence {
    public func makeIterator() -> IndexingIterator<[Command]> {
        list.makeIterator()
    }
}

/// Every command id reachable from an IdeaVim config (`<Action>(…)`
/// mappings plus the buffer/window/vim history commands reachable via `:ex`,
/// `<C-^>`, `gt`/`gT` and `<C-w>` sequences), de-duplicated in first-seen
/// order (issue #207; ids/titles/categories mirror PR #190's vim-side table
/// so both layers agree).
///
/// Debugger, Copilot and blame entries are stubs: they register so bindings
/// resolve, and carry a "Not available yet" description until their
/// subsystems land.
public func ideavimCommands() -> [Command] {
    var commands: [Command] = []

    func push(_ command: Command) {
        if !commands.contains(where: { $0.id == command.id }) {
            commands.append(command)
        }
    }
    func mapped(_ id: String, _ title: String, _ category: String) -> Command {
        Command(id: id, title: title, category: category)
    }
    func stubbed(_ id: String, _ title: String, _ category: String) -> Command {
        Command(id: id, title: title, category: category).withDescription("Not available yet")
    }

    for command in [
        mapped("editor.saveAll", "Save All", "file"),
        mapped("finder.show", "Show File Finder", "finder"),
        mapped("buffer.switcher", "Switch Buffer", "buffer"),
        mapped("buffer.recent", "Recent Files", "buffer"),
        mapped("buffer.newScratch", "New Scratch File", "buffer"),
        mapped("explorer.toggle", "Toggle Explorer", "explorer"),
        mapped("explorer.revealCurrent", "Reveal in Explorer", "explorer"),
        mapped("workbench.toggleTerminal", "Toggle Terminal", "terminal"),
        mapped("buffer.closeOthers", "Close Other Buffers", "buffer"),
        mapped("buffer.togglePin", "Pin Buffer", "buffer"),
        mapped("buffer.closeUnpinned", "Close Unpinned Buffers", "buffer"),
        mapped("buffer.closeToLeft", "Close Buffers to the Left", "buffer"),
        mapped("buffer.closeToRight", "Close Buffers to the Right", "buffer"),
        mapped("search.project", "Search in Project", "search"),
        mapped("editor.find", "Find", "editor"),
        mapped("search.replaceProject", "Replace in Project", "search"),
        mapped("symbol.documentSymbols", "File Structure", "symbol"),
        mapped("symbol.workspaceSymbols", "Go to Symbol", "symbol"),
        mapped("workbench.showCommands", "Show Commands", "workbench"),
        mapped("lsp.gotoDefinition", "Go to Definition", "lsp"),
        mapped("lsp.gotoImplementation", "Go to Implementation", "lsp"),
        mapped("lsp.gotoTypeDefinition", "Go to Type Definition", "lsp"),
        mapped("lsp.references", "Find Usages", "lsp"),
        mapped("lsp.hover", "Show Hover", "lsp"),
        mapped("lsp.signatureHelp", "Signature Help", "lsp"),
        mapped("lsp.codeActions", "Code Actions", "lsp"),
        mapped("lsp.rename", "Rename Symbol", "lsp"),
        mapped("lsp.format", "Format", "lsp"),
        mapped("lsp.organizeImports", "Organize Imports", "lsp"),
        mapped("outline.toggle", "Toggle Outline", "symbol"),
        mapped("diagnostics.showDetail", "Show Diagnostic", "diagnostics"),
        mapped("diagnostics.next", "Next Diagnostic", "diagnostics"),
        mapped("diagnostics.previous", "Previous Diagnostic", "diagnostics"),
        mapped("diagnostics.togglePanel", "Toggle Problems", "diagnostics"),
        mapped("search.toggleResults", "Toggle Search Results", "search"),
        mapped("window.splitBelow", "Split Below", "window"),
        mapped("window.splitRight", "Split Right", "window"),
        mapped("window.toggleMaximize", "Maximize Split", "window"),
        mapped("git.togglePanel", "Toggle Git Panel", "git"),
        mapped("git.commitPanel", "Commit Panel", "git"),
        mapped("git.log", "Git Log", "git"),
        mapped("git.fileHistory", "File History", "git"),
        stubbed("git.toggleBlame", "Toggle Blame", "git"),
        mapped("git.diffFile", "Diff File", "git"),
        mapped("git.nextHunk", "Next Hunk", "git"),
        mapped("git.previousHunk", "Previous Hunk", "git"),
        mapped("task.run", "Run", "task"),
        mapped("task.choose", "Choose Configuration", "task"),
        stubbed("debug.resume", "Resume Debugger", "debug"),
        stubbed("debug.toggleBreakpoint", "Toggle Breakpoint", "debug"),
        stubbed("debug.editBreakpoint", "Edit Breakpoint", "debug"),
        stubbed("debug.runToCursor", "Run to Cursor", "debug"),
        stubbed("debug.stepInto", "Step Into", "debug"),
        stubbed("debug.stepOut", "Step Out", "debug"),
        stubbed("debug.stepOver", "Step Over", "debug"),
        stubbed("debug.pause", "Pause Debugger", "debug"),
        mapped("task.cancel", "Cancel Task", "task"),
        mapped("task.toggleOutput", "Toggle Run Output", "task"),
        stubbed("debug.evaluate", "Evaluate Expression", "debug"),
        mapped("task.runContext", "Run Context", "task"),
        stubbed("ai.chat", "Copilot Chat", "ai"),
        stubbed("ai.inlineChat", "Copilot Inline Chat", "ai"),
        stubbed("ai.status", "Copilot Status", "ai"),
        stubbed("ai.settings", "Copilot Settings", "ai"),
        mapped("completion.accept", "Accept Completion", "completion"),
        mapped("completion.acceptWord", "Accept Completion Word", "completion"),
        mapped("completion.acceptLine", "Accept Completion Line", "completion"),
        mapped("completion.trigger", "Trigger Completion", "completion"),
        mapped("completion.next", "Next Completion", "completion"),
        mapped("completion.previous", "Previous Completion", "completion"),
        mapped("workbench.toggleZen", "Toggle Zen Mode", "workbench"),
        mapped("editor.moveLineDown", "Move Line Down", "editor"),
        mapped("editor.moveLineUp", "Move Line Up", "editor"),
    ] {
        push(command)
    }
    // Non-`<Action>` commands reachable via `:ex`, `<C-^>`, `gt`/`gT`
    // and `<C-w>` sequences.
    for (id, title, category) in [
        ("buffer.alternate", "Alternate Buffer", "buffer"),
        ("buffer.close", "Close Buffer", "buffer"),
        ("buffer.previousTab", "Previous Tab", "buffer"),
        ("buffer.nextTab", "Next Tab", "buffer"),
        ("buffer.firstTab", "First Tab", "buffer"),
        ("buffer.lastTab", "Last Tab", "buffer"),
        ("window.focusLeft", "Focus Split Left", "window"),
        ("window.focusDown", "Focus Split Below", "window"),
        ("window.focusUp", "Focus Split Above", "window"),
        ("window.focusRight", "Focus Split Right", "window"),
        ("window.close", "Close Split", "window"),
        ("window.cycleFocus", "Focus Next Split", "window"),
        ("vim.commandHistory", "Command History", "vim"),
        ("vim.searchHistory", "Search History", "vim"),
        ("vim.showRegisters", "Show Registers", "vim"),
        ("vim.showJumps", "Show Jumps", "vim"),
        ("vim.showMarks", "Show Marks", "vim"),
        ("vim.listMappings", "List Mappings", "vim"),
        ("vim.listLeaderMappings", "List Leader Mappings", "vim"),
        ("vim.clearSearchHighlight", "Clear Search Highlight", "vim"),
        ("editor.toggleLineNumbers", "Toggle Line Numbers", "editor"),
        ("editor.toggleRelativeLineNumbers", "Toggle Relative Line Numbers", "editor"),
        ("editor.toggleWrap", "Toggle Wrap", "editor"),
    ] {
        push(Command(id: id, title: title, category: category))
    }
    return commands
}
