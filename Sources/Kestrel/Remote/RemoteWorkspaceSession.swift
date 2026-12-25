import Foundation

/// Connection lifecycle for the remote workspace session.
enum RemoteConnectionState: Equatable {
    case disconnected
    case connecting
    case connected(hostName: String)
    case failed(String)
}

/// The remote folder currently open: which configured host, and the
/// absolute (or `~/`-prefixed) root path on that host.
struct OpenRemoteWorkspace: Equatable {
    var host: RemoteHost
    var rootPath: String

    var displayName: String {
        let name = (rootPath as NSString).lastPathComponent
        return name.isEmpty ? rootPath : name
    }
}

/// One row of the remote file tree (mirrors the local `DirectoryEntry`).
struct RemoteDirectoryEntry: Identifiable, Equatable {
    var path: String
    var name: String
    var isDirectory: Bool
    var size: UInt64?

    var id: String { path }
}

/// Owns the remote-development session for one editor window: connects
/// to a configured ``RemoteHost``'s `kestrel-remote` daemon, browses and
/// opens a remote folder, streams live watch refreshes, runs host-side
/// project search, and lazily spawns the folder's language server.
///
/// The view layer wires document IO through this type: reads/writes go
/// to the daemon, and `onRemoteFileChanged` lets the window reload
/// clean buffers that changed on the host. All state is main-actor
/// published state; every operation is async against the daemon client.
@MainActor
final class RemoteWorkspaceSession: ObservableObject {
    @Published private(set) var connectionState: RemoteConnectionState = .disconnected
    @Published private(set) var openWorkspace: OpenRemoteWorkspace?
    @Published private(set) var entriesByPath: [String: [RemoteDirectoryEntry]] = [:]
    @Published private(set) var isLoading = false
    @Published private(set) var isSearching = false
    @Published var errorMessage: String?

    /// Called with a remote path that changed on the host (created,
    /// modified, removed, or either side of a rename). The window uses
    /// it to refresh listings and reload clean open buffers.
    var onRemoteFileChanged: ((String) -> Void)?

    private(set) var client: RemoteDaemonClient?
    private(set) var lspSession: RemoteLspSession?
    private var watchTask: Task<Void, Never>?
    /// Language-server spawn that already failed for this workspace, so
    /// opening files does not respawn a broken server every tap.
    private var lspStartFailed = false

    /// Builds the frame channel for a connect attempt. Tests inject
    /// a scripted daemon channel; production derives the transport
    /// from the host (SSH when a key is configured, plaintext TCP
    /// otherwise) via `RemoteFrameChannelFactory`.
    typealias ChannelFactory = (RemoteHost, Int) -> RemoteFrameChannel

    /// Legacy TCP-only factory, kept for callers that explicitly
    /// want the daemon endpoint. Production connects go through
    /// `RemoteFrameChannelFactory.makeChannel` (see `connect`).
    static func defaultChannelFactory(host: RemoteHost, daemonPort: Int) -> RemoteFrameChannel {
        TCPRemoteFrameChannel(host: host.host, port: daemonPort)
    }

    var isConnected: Bool {
        if case .connected = connectionState { return true }
        return false
    }

    // MARK: - Connect / disconnect

    /// Connects to `host`'s daemon (Hello handshake included). On
    /// success the session is ready for `openFolder(at:)`.
    ///
    /// Transport: an injected `channelFactory` wins (tests); otherwise
    /// the transport is derived from the host via
    /// `RemoteFrameChannelFactory` using `channelContext` (SSH when
    /// the host has a key — `daemonPort` then applies to nothing and
    /// is ignored; plaintext TCP when it does not). A keyed host
    /// without a context fails visibly as SSH, never over TCP.
    func connect(host: RemoteHost,
                 daemonPort: Int? = nil,
                 authToken: String? = nil,
                 channelContext: RemoteFrameChannelContext? = nil,
                 channelFactory: ChannelFactory? = nil) async {
        disconnect()
        connectionState = .connecting
        errorMessage = nil
        let client = RemoteDaemonClient()
        self.client = client
        do {
            let port = daemonPort ?? host.effectiveDaemonPort
            let makeChannel = channelFactory ?? { pendingHost, pendingPort in
                RemoteFrameChannelFactory.makeChannel(
                    host: pendingHost,
                    daemonPortOverride: pendingPort,
                    context: channelContext)
            }
            try await client.connect(channel: makeChannel(host, port), authToken: authToken)
            pendingHost = host
            connectionState = .connected(hostName: host.displayName)
        } catch {
            self.client = nil
            connectionState = .failed(error.localizedDescription)
            errorMessage = "Couldn't connect to \(host.displayName). \(error.localizedDescription)"
        }
    }

    /// Drops the daemon session, watch subscription, and language
    /// server. Published workspace state clears with it.
    func disconnect() {
        watchTask?.cancel()
        watchTask = nil
        if let lspSession {
            let stopping = lspSession
            self.lspSession = nil
            Task { await stopping.stop() }
        }
        // The client is an actor; closing is fire-and-forget from this
        // main-actor boundary. Its pending calls fail immediately.
        if let client {
            self.client = nil
            Task { await client.disconnect() }
        }
        entriesByPath = [:]
        openWorkspace = nil
        pendingHost = nil
        lspStartFailed = false
        if connectionState != .disconnected {
            connectionState = .disconnected
        }
    }

    // MARK: - Open folder

    /// Opens a remote folder as the workspace: validates it against the
    /// host's configured roots, loads the top-level listing, and starts
    /// the recursive watch that drives live refresh.
    func openFolder(at path: String) async {
        guard let host = connectedHost else {
            errorMessage = "Connect to a remote host first."
            return
        }
        let cleaned = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            errorMessage = "Enter the remote folder path."
            return
        }
        guard Self.isPath(cleaned, insideRoots: host.roots) else {
            errorMessage = "“\(cleaned)” is outside this host's workspace roots (\(host.roots.joined(separator: ", "))). The daemon will refuse it too — add the folder to the host's roots in Remote Hosts."
            return
        }
        do {
            let stat = try await requireClient().stat(path: cleaned)
            guard stat.kind == .directory else {
                errorMessage = "“\(cleaned)” is not a folder on \(host.displayName)."
                return
            }
        } catch {
            errorMessage = "Couldn't open “\(cleaned)” on \(host.displayName). \(error.localizedDescription)"
            return
        }
        watchTask?.cancel()
        if let existingLsp = lspSession {
            lspSession = nil
            Task { await existingLsp.stop() }
        }
        lspStartFailed = false
        openWorkspace = OpenRemoteWorkspace(host: host, rootPath: cleaned)
        entriesByPath = [:]
        errorMessage = nil
        await loadDirectory(cleaned)
        startWatching(rootPath: cleaned)
    }

    /// Whether `path` may live under any configured root. The daemon
    /// enforces confinement authoritatively; this pre-check turns the
    /// common mistake (a folder outside the host's roots) into an
    /// immediate, actionable message. `~/…` roots match by path-suffix
    /// segment because `$HOME` differs between macOS and Linux hosts;
    /// empty root lists defer entirely to the daemon.
    static func isPath(_ path: String, insideRoots roots: [String]) -> Bool {
        guard !roots.isEmpty else { return true }
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        for rawRoot in roots {
            var root = rawRoot.trimmingCharacters(in: .whitespacesAndNewlines)
            if root == "~" {
                return cleanPath.hasPrefix("/")
            }
            if root.hasPrefix("~/") {
                // $HOME is the host's, unknown here: match the suffix
                // segments so "~/code" accepts "/Users/willy/code/…"
                // and "/home/willy/code/…" alike. The daemon still has
                // the final say.
                let suffix = String(root.dropFirst()) // "/code"
                if cleanPath == suffix || cleanPath.hasPrefix(suffix + "/")
                    || cleanPath.contains(suffix + "/") || cleanPath.hasSuffix(suffix) {
                    return true
                }
                continue
            }
            if root.hasSuffix("/") { root = String(root.dropLast()) }
            if cleanPath == root || cleanPath.hasPrefix(root + "/") {
                return true
            }
        }
        return false
    }

    private var connectedHost: RemoteHost? {
        openWorkspace?.host ?? pendingHost
    }

    /// Host from the last successful `connect`, kept so `openFolder`
    /// can validate roots before an `OpenRemoteWorkspace` exists.
    /// `openWorkspace.host` takes over once a folder is open.
    private var pendingHost: RemoteHost?

    // MARK: - Browsing

    /// Cached listing for `path` (empty until loaded).
    func entries(for path: String) -> [RemoteDirectoryEntry] {
        entriesByPath[path] ?? []
    }

    func isLoaded(_ path: String) -> Bool {
        entriesByPath[path] != nil
    }

    /// (Re)lists one directory from the host, folders first.
    func loadDirectory(_ path: String) async {
        guard let client else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let remoteEntries = try await client.listDirectory(path: path)
            entriesByPath[path] = Self.directoryEntries(from: remoteEntries)
        } catch {
            errorMessage = "Couldn't list “\(Self.baseName(path))”. \(error.localizedDescription)"
        }
    }

    /// Maps daemon entries to sidebar rows, sorted folders-first.
    static func directoryEntries(from entries: [RemoteFsEntry]) -> [RemoteDirectoryEntry] {
        entries
            .map { RemoteDirectoryEntry(path: $0.path, name: $0.name,
                                         isDirectory: $0.kind == .directory, size: $0.size) }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    // MARK: - File IO

    /// Reads a remote text file. Throws the daemon's error (not found,
    /// forbidden, …) for the caller to surface.
    func readText(at path: String) async throws -> String {
        try await requireClient().readFile(path: path).data
    }

    /// Reads a bounded prefix of a remote file (large-file previews).
    func readText(at path: String, maxBytes: Int) async throws -> (text: String, eof: Bool) {
        let result = try await requireClient().readFile(path: path, maxBytes: maxBytes)
        return (result.data, result.eof)
    }

    func stat(at path: String) async throws -> RemoteFsStat {
        try await requireClient().stat(path: path)
    }

    /// Writes a remote text file atomically (temp file + rename on the
    /// host), so a dropped connection never leaves a torn file.
    func writeText(_ text: String, at path: String) async throws {
        try await requireClient().writeFile(path: path, data: text, atomic: true)
    }

    /// Opens the first readable remote file among `candidates`
    /// into `model` (Vim `gf`/`:e` inside a remote workspace,
    /// wave 2d): each candidate is stat'ed and read through the
    /// daemon (`fs_read`, with the same large-file preview tier
    /// the sidebar open uses), and the winner lands as a genuine
    /// remote document — edits and saves round-trip through this
    /// session via `EditorWindowModel.remoteTextSaver`, never a
    /// local temp file. Already-open candidates are focused
    /// without clobbering unsaved edits. Returns the opened host
    /// path, or nil when no candidate could be read (missing,
    /// forbidden, a directory, …) or no workspace is open; the
    /// caller surfaces one message, mirroring the local failure.
    @discardableResult
    func openFirstReadableRemoteFile(
        candidates: [String],
        into model: EditorWindowModel
    ) async -> String? {
        guard let workspace = openWorkspace else { return nil }
        for candidate in candidates where !candidate.isEmpty {
            if model.document(forPath: candidate) != nil {
                model.openRemoteTextFile(
                    atRemotePath: candidate,
                    text: model.document(forPath: candidate)?.text ?? "",
                    hostID: workspace.host.id,
                    hostName: workspace.host.displayName)
                return candidate
            }
            do {
                let stat = try await stat(at: candidate)
                guard stat.kind != .directory else { continue }
                let fileBytes = stat.size ?? 0
                model.memoryWatchdog.pollOnce()
                let assessment = LargeFileAssessor.assess(
                    fileBytes: fileBytes,
                    availableBytes: model.memoryWatchdog.availableBytes,
                    thresholds: model.memoryWatchdog.thresholds,
                    limits: model.largeFileLimits)
                let text: String
                let holdsFullText: Bool
                if assessment.degradation == .previewOnly {
                    text = try await readText(
                        at: candidate, maxBytes: assessment.previewByteLimit).text
                    holdsFullText = false
                } else {
                    text = try await readText(at: candidate)
                    holdsFullText = true
                }
                model.openRemoteTextFile(
                    atRemotePath: candidate,
                    text: text,
                    hostID: workspace.host.id,
                    hostName: workspace.host.displayName,
                    fileBytes: fileBytes,
                    degradation: holdsFullText ? assessment.degradation : .previewOnly,
                    largeFileAssessment: assessment,
                    holdsFullText: holdsFullText)
                if let lsp = await ensureLsp(forFileAt: candidate) {
                    try? await lsp.didOpen(path: candidate, text: text)
                }
                return candidate
            } catch {
                // Missing/forbidden/unreadable candidate: try the
                // next resolution, like the local planner loop.
                continue
            }
        }
        return nil
    }

    // MARK: - Search

    /// Host-side project search under the open workspace root. Collects
    /// the streamed hits (bounded by `maxResults`) for the results list.
    /// Failures land in `errorMessage` and read as no hits — the
    /// non-throwing convenience the search sheet uses.
    func search(pattern: String, regex: Bool, caseSensitive: Bool,
                glob: String? = nil, maxResults: Int = 200) async -> [RemoteSearchHit] {
        do {
            return try await performSearch(pattern: pattern, regex: regex,
                                           caseSensitive: caseSensitive,
                                           glob: glob, maxResults: maxResults)
        } catch {
            errorMessage = "Search failed. \(error.localizedDescription)"
            return []
        }
    }

    /// Throwing host-side search (the panel transport's path):
    /// the streamed hits, or the client's error (not connected,
    /// daemon refusal, dropped connection) for the caller to
    /// surface. Cancelling the calling task cancels the daemon
    /// search.
    func performSearch(pattern: String, regex: Bool, caseSensitive: Bool,
                       glob: String? = nil, maxResults: Int = 200) async throws -> [RemoteSearchHit] {
        guard let client, let openWorkspace else {
            throw RemoteClientError.notConnected
        }
        isSearching = true
        defer { isSearching = false }
        var hits: [RemoteSearchHit] = []
        let stream = try await client.search(root: openWorkspace.rootPath, pattern: pattern,
                                       regex: regex, caseSensitive: caseSensitive,
                                       glob: glob, maxResults: maxResults)
        for try await hit in stream {
            hits.append(hit)
        }
        return hits
    }

    // MARK: - Language server

    /// Returns the workspace language-server session, spawning the
    /// suggested server for `path`'s file type on first use. Returns
    /// nil (leaving a one-line `errorMessage`) when no server is
    /// suggested or the spawn failed — editing never blocks on LSP.
    @discardableResult
    func ensureLsp(forFileAt path: String) async -> RemoteLspSession? {
        guard let openWorkspace, let client else { return nil }
        if let lspSession { return lspSession }
        guard !lspStartFailed else { return nil }
        guard let server = RemoteLspConfiguration.server(forRemotePath: path) else {
            return nil
        }
        let session = RemoteLspSession(client: client)
        do {
            try await session.start(program: server.program, args: server.args,
                                    cwd: openWorkspace.rootPath)
            lspSession = session
            return session
        } catch {
            lspStartFailed = true
            errorMessage = "Couldn't start \(server.program) on \(openWorkspace.host.displayName). \(error.localizedDescription) Install it on the host or keep editing without completions."
            return nil
        }
    }

    /// Opens or focuses a host file in `model`, reading it only through
    /// this remote session (never local FileManager) and syncing it with
    /// the workspace language server. Returns false (with `errorMessage`)
    /// when the file cannot be read or is a directory.
    @discardableResult
    func openRemoteFile(at path: String, into model: EditorWindowModel) async -> Bool {
        guard let workspace = openWorkspace else { return false }
        if let existing = model.document(forPath: path) {
            model.select(path: existing.path)
            return true
        }
        do {
            let stat = try await stat(at: path)
            guard stat.kind != .directory else { return false }
            let fileBytes = stat.size ?? 0
            model.memoryWatchdog.pollOnce()
            let assessment = LargeFileAssessor.assess(
                fileBytes: fileBytes,
                availableBytes: model.memoryWatchdog.availableBytes,
                thresholds: model.memoryWatchdog.thresholds,
                limits: model.largeFileLimits)
            let text: String
            let holdsFullText: Bool
            if assessment.degradation == .previewOnly {
                text = try await readText(
                    at: path, maxBytes: assessment.previewByteLimit).text
                holdsFullText = false
            } else {
                text = try await readText(at: path)
                holdsFullText = true
            }
            model.openRemoteTextFile(
                atRemotePath: path,
                text: text,
                hostID: workspace.host.id,
                hostName: workspace.host.displayName,
                fileBytes: fileBytes,
                degradation: holdsFullText ? assessment.degradation : .previewOnly,
                largeFileAssessment: assessment,
                holdsFullText: holdsFullText)
            if let lsp = await ensureLsp(forFileAt: path) {
                try? await lsp.didOpen(path: path, text: text)
            }
            return true
        } catch {
            errorMessage = "Couldn't open “\(Self.baseName(path))” on \(workspace.host.displayName). \(error.localizedDescription)"
            return false
        }
    }

    // MARK: - Language server navigation (issue #193)

    /// Hover at a 1-based editor position. Nil when no server is
    /// running, the server doesn't advertise hover, or it has no info.
    func hover(atPath path: String, line: Int, column: Int) async throws -> RemoteHoverInfo? {
        guard let lsp = lspSession else { return nil }
        return try await lsp.hover(
            path: path, line: max(0, line - 1), character: max(0, column - 1))
    }

    /// Definition targets at a 1-based editor position, resolved to
    /// host paths.
    func definition(
        atPath path: String, line: Int, column: Int
    ) async throws -> [RemoteNavigationTarget] {
        guard let lsp = lspSession else { return [] }
        return try await lsp.definition(
            path: path, line: max(0, line - 1), character: max(0, column - 1))
    }

    func typeDefinition(
        atPath path: String, line: Int, column: Int
    ) async throws -> [RemoteNavigationTarget] {
        guard let lsp = lspSession else { return [] }
        return try await lsp.typeDefinition(
            path: path, line: max(0, line - 1), character: max(0, column - 1))
    }

    /// References at a 1-based editor position, with host line
    /// previews read through the remote session for the result rows.
    func references(
        atPath path: String, line: Int, column: Int,
        includeDeclaration: Bool = true
    ) async throws -> [RemoteReferenceItem] {
        guard let lsp = lspSession else { return [] }
        let targets = try await lsp.references(
            path: path, line: max(0, line - 1), character: max(0, column - 1),
            includeDeclaration: includeDeclaration)
        var lineCache: [String: [String]] = [:]
        var items: [RemoteReferenceItem] = []
        items.reserveCapacity(targets.count)
        for target in targets {
            if lineCache[target.path] == nil {
                if let text = try? await readText(at: target.path) {
                    lineCache[target.path] = text.components(separatedBy: "\n")
                } else {
                    lineCache[target.path] = []
                }
            }
            let lines = lineCache[target.path] ?? []
            let index = target.line - 1
            let preview = lines.indices.contains(index)
                ? lines[index].trimmingCharacters(in: .whitespaces)
                : nil
            items.append(RemoteReferenceItem(target: target, preview: preview))
        }
        return items
    }

    func prepareRename(
        atPath path: String, line: Int, column: Int
    ) async throws -> RemoteRenamePlaceholder? {
        guard let lsp = lspSession else { return nil }
        return try await lsp.prepareRename(
            path: path, line: max(0, line - 1), character: max(0, column - 1))
    }

    /// Renames the symbol at a 1-based editor position, returning the
    /// host-path workspace edit (nil when rename isn't advertised).
    func renameSymbol(
        atPath path: String, line: Int, column: Int, newName: String
    ) async throws -> RemoteWorkspaceEdit? {
        guard let lsp = lspSession else { return nil }
        return try await lsp.rename(
            path: path, line: max(0, line - 1), character: max(0, column - 1),
            newName: newName)
    }

    /// Applies a workspace edit through the remote write path: every
    /// affected host file is read, patched, and written atomically
    /// through the daemon (never local FileManager). Open remote
    /// documents update in place, and the language server receives
    /// didChange for documents it has open. If a later write fails,
    /// already-written host files are restored.
    func applyWorkspaceEdit(
        _ edit: RemoteWorkspaceEdit,
        updating model: EditorWindowModel? = nil
    ) async throws -> RemoteRenameOutcome {
        guard !edit.isEmpty else {
            return RemoteRenameOutcome(changedPaths: [], editCount: 0)
        }
        let paths = edit.editsByPath.keys.sorted()
        var originals: [String: String] = [:]
        var updates: [(path: String, text: String)] = []
        for path in paths {
            guard let edits = edit.editsByPath[path], !edits.isEmpty else { continue }
            let hostText = try await readText(at: path)
            let openDirtyText = model?.document(forPath: path).flatMap { document -> String? in
                guard document.isRemote, document.holdsFullText,
                      !document.isPreviewOnly, document.isDirty else { return nil }
                return document.text
            }
            let base = openDirtyText ?? hostText
            let newText = try RemoteTextEditApplier.apply(edits, to: base)
            originals[path] = hostText
            updates.append((path, newText))
        }
        var written: [String] = []
        do {
            for update in updates {
                try await writeText(update.text, at: update.path)
                written.append(update.path)
            }
        } catch {
            for path in written.reversed() {
                if let original = originals[path] {
                    try? await writeText(original, at: path)
                }
            }
            throw error
        }
        if let model {
            for update in updates {
                _ = model.applyRemoteHostText(update.text, forPath: update.path)
            }
        }
        if let lsp = lspSession {
            for update in updates {
                await lsp.didChangeIfOpen(path: update.path, text: update.text)
            }
        }
        return RemoteRenameOutcome(
            changedPaths: updates.map(\.path),
            editCount: edit.editCount)
    }

    // MARK: - Tasks and run plans on the host

    /// Whether `path` exists on the host (file or directory).
    func pathExists(at path: String) async -> Bool {
        guard let client else { return false }
        do {
            _ = try await client.stat(path: path)
            return true
        } catch {
            return false
        }
    }

    /// Discovers the tasks available in the open remote workspace:
    /// the host's `.kestrel/tasks.json` when present, otherwise the
    /// built-in defaults for the kinds detected from the host root
    /// listing. Mirrors `discoveredTasks(in:)` for local folders so
    /// a remote workspace offers the same task menu.
    func discoverTasks() async -> (tasks: [TaskSpec], error: String?) {
        guard let client, let workspace = openWorkspace else { return ([], nil) }
        let tasksPath = Self.joined(workspace.rootPath, tasksFileRelativePath)
        do {
            let data = try await client.readFile(path: tasksPath).data
            let parsed = try parseTasksFile(data)
            return (parsed.tasks, nil)
        } catch let error as TasksFileParseError {
            return ([], error.localizedDescription)
        } catch let error as RemoteClientError {
            if case .daemon(let code, _) = error, code == .notFound {
                // No tasks file on the host: fall through to marker detection.
            } else {
                return ([], "Couldn't read `.kestrel/tasks.json`: \(error.localizedDescription)")
            }
        } catch {
            return ([], "Couldn't read `.kestrel/tasks.json`: \(error.localizedDescription)")
        }
        let names = ((try? await client.listDirectory(path: workspace.rootPath)) ?? [])
            .map(\.name)
        return (tasksFile(for: detectProjectKinds(paths: names)).tasks, nil)
    }

    /// Discovers debug launch configurations for the open remote
    /// workspace (issue #194): `.kestrel/launch.json` read through the
    /// daemon (never local disk) plus the built-in lldb-dap default.
    /// A missing file is normal (built-ins only); a malformed file or a
    /// daemon read failure returns the built-ins with an explicit error
    /// message for the picker.
    func discoverLaunchConfigurations() async
        -> (configs: [LaunchConfiguration], error: String?)
    {
        let builtIns = LaunchConfiguration.builtInConfigurations
        guard let client, let workspace = openWorkspace else {
            return (builtIns, nil)
        }
        let launchPath = Self.joined(workspace.rootPath, ".kestrel/launch.json")
        do {
            let data = try await client.readFile(path: launchPath).data
            let parsed = try LaunchConfiguration.parse(data)
            return (parsed + builtIns, nil)
        } catch let error as LaunchConfigError {
            return (builtIns, error.localizedDescription)
        } catch let error as RemoteClientError {
            if case .daemon(let code, _) = error, code == .notFound {
                return (builtIns, nil)
            }
            return (
                builtIns,
                "Couldn't read `.kestrel/launch.json`: \(error.localizedDescription)")
        } catch {
            return (
                builtIns,
                "Couldn't read `.kestrel/launch.json`: \(error.localizedDescription)")
        }
    }

    /// Resolves the ⌘R "run what I'm looking at" plan for a file in
    /// the open remote workspace, probing project markers and puzzle
    /// inputs on the host (not on this device). The returned plan's
    /// `root` is the host workspace root and `file` is the host path,
    /// ready for `expandedTasks(for:root:file:readStdinFile:)`.
    func resolveRunPlan(forFile file: String, line: Int? = nil) async
        -> (plan: RunPlanConfig, root: String, file: String)? {
        guard let workspace = openWorkspace else { return nil }
        let root = workspace.rootPath
        let context = DayRunContext(root: root, file: file, line: line)
        let markerPaths = [
            "gradlew", "build.gradle.kts", "build.gradle",
            "Cargo.toml", "Package.swift",
        ].map { Self.joined(root, $0) }
        let inputPaths = inputCandidates(root: root, file: file)
        var existing = Set<String>()
        for path in markerPaths + inputPaths where await pathExists(at: path) {
            existing.insert(path)
        }
        guard let plan = runPlan(context: context, exists: { existing.contains($0) }) else {
            return nil
        }
        return (plan, root, file)
    }

    /// Reads a run-plan puzzle input from the host for inlining as
    /// the run step's stdin. Returns nil when unreadable, mirroring
    /// `expandedTasks`'s local `readStdinFile` failure behavior.
    func readTextForRunPlan(_ path: String) async -> String? {
        try? await readText(at: path)
    }

    /// Resolves a problem's file path on the host: absolute paths
    /// pass through when they exist; root-relative paths join the
    /// workspace root; bare stack-frame names (`Day01.java`) search
    /// the host tree by basename with the same bounded ranking as the
    /// local `resolveProblemFile`. Returns nil when nothing matches.
    func resolveProblemPath(_ file: String) async -> String? {
        guard let client, let workspace = openWorkspace else { return nil }
        let root = Self.normalizedRoot(workspace.rootPath)
        if file.hasPrefix("/") {
            return await pathExists(at: file) ? file : nil
        }
        if file.contains("/") {
            let direct = Self.joined(root, file)
            if await pathExists(at: direct) { return direct }
        }
        let baseName = (file as NSString).lastPathComponent
        guard !baseName.isEmpty else { return nil }
        let skippedDirs: Set<String> = [
            ".git", ".gradle", ".build", "build", "node_modules",
        ]
        let maxFiles = 5_000
        let maxDepth = 12
        var examined = 0
        var stack: [(path: String, depth: Int)] = [(root, 0)]
        var best: (rank: Int, depth: Int, path: String)?
        while let next = stack.popLast() {
            if examined >= maxFiles { break }
            guard let entries = try? await client.listDirectory(path: next.path) else {
                continue
            }
            for entry in entries {
                if entry.kind == .directory {
                    if next.depth + 1 < maxDepth && !skippedDirs.contains(entry.name) {
                        stack.append((entry.path, next.depth + 1))
                    }
                    continue
                }
                examined += 1
                if entry.name != baseName { continue }
                let relative = String(entry.path.dropFirst(root.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let candidate = (rank: Self.problemRank(relative),
                                 depth: next.depth + 1,
                                 path: entry.path)
                if let current = best {
                    if (candidate.rank, candidate.depth, candidate.path)
                        < (current.rank, current.depth, current.path) {
                        best = candidate
                    }
                } else {
                    best = candidate
                }
            }
        }
        return best?.path
    }

    private static func problemRank(_ relativePath: String) -> Int {
        if relativePath.contains("/src/main/java/")
            || relativePath.hasPrefix("src/main/java/") { return 0 }
        if relativePath.contains("/src/test/java/")
            || relativePath.hasPrefix("src/test/java/") { return 1 }
        if relativePath.contains("/src/") || relativePath.hasPrefix("src/") { return 2 }
        return 3
    }

    private static func joined(_ base: String, _ component: String) -> String {
        if base.isEmpty { return component }
        if base.hasSuffix("/") { return base + component }
        return base + "/" + component
    }

    private static func normalizedRoot(_ root: String) -> String {
        var value = root
        while value.count > 1 && value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }

    // MARK: - Watch

    private func startWatching(rootPath: String) {
        guard let client else { return }
        watchTask?.cancel()
        watchTask = Task { [weak self] in
            do {
                let events = try await client.watch(path: rootPath, recursive: true)
                for try await event in events {
                    guard let self else { return }
                    await self.handleWatchEvent(event)
                }
            } catch {
                guard let self else { return }
                await self.handleWatchEnd(error)
            }
        }
    }

    private func handleWatchEvent(_ event: RemoteWatchEvent) async {
        for path in event.affectedPaths {
            let parent = Self.parentPath(of: path)
            if entriesByPath[parent] != nil {
                await loadDirectory(parent)
            }
            onRemoteFileChanged?(path)
        }
    }

    private func handleWatchEnd(_ error: Error) {
        // The daemon ends watches on disconnect; only surface real
        // failures while the session still believes it is connected.
        guard isConnected, openWorkspace != nil else { return }
        errorMessage = "Live file refresh stopped. \(error.localizedDescription)"
    }

    // MARK: - Helpers

    private func requireClient() throws -> RemoteDaemonClient {
        guard let client else { throw RemoteClientError.notConnected }
        return client
    }

    static func baseName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    static func parentPath(of path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }
}
