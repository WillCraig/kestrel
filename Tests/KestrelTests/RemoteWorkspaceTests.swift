import XCTest

@testable import Kestrel

/// Timeout race for async waits in these tests: fails the test instead
/// of hanging the suite when production code stops responding.
private func withTimeout<T: Sendable>(_ seconds: TimeInterval = 5,
                                     _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw RemoteTestTimeout()
        }
        guard let result = try await group.next() else {
            throw RemoteTestTimeout()
        }
        group.cancelAll()
        return result
    }
}

private struct RemoteTestTimeout: Error, LocalizedError {
    var errorDescription: String? { "Timed out waiting for remote test condition." }
}

@MainActor
private func waitUntil(timeout: TimeInterval = 5,
                       _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

// MARK: - Frame state machine tests

/// Pins the `RemoteWorkspaceFrames` state machine: frame shapes it
/// builds, and the typed events it queues for daemon response frames
/// (the same wire shapes `ScriptedDaemonChannel` below speaks).
final class RemoteWorkspaceTests: XCTestCase {
    private func json(of frame: Data) throws -> [String: Any] {
        try XCTUnwrap(RemoteProtoFrame.decodeJSON(frame))
    }

    func testHelloFrameShape() throws {
        let workspace = RemoteWorkspaceFrames()
        let hello = try workspace.hello(version: "0.1.0", capabilitiesJSON: nil)
        XCTAssertNotEqual(hello.id, 0)
        let json = try self.json(of: hello.frame)
        XCTAssertEqual(json["type"] as? String, "hello")
        XCTAssertEqual((json["id"] as? NSNumber)?.uint64Value, hello.id)
        // Hello asks protocol 2 (remote-proto v2); a v2 daemon
        // answers a v1 hello at protocol 1, ours asks 2.
        XCTAssertEqual((json["protocol"] as? NSNumber)?.intValue, 2)
        let caps = try XCTUnwrap(json["capabilities"] as? [String: Any])
        // Nil capabilities advertises the workspace surface set.
        XCTAssertEqual((caps["fs_read"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((caps["lsp"] as? NSNumber)?.boolValue, true)
        // Issue #192: the workspace client now also asks for the
        // interactive terminal capability.
        XCTAssertEqual((caps["pty"] as? NSNumber)?.boolValue, true)
    }

    // Issue #194: DAP frame builders + workspace capability + event routing.
    func testDapFramesCapabilityAndPendingRouting() throws {
        XCTAssertTrue(RemoteCapabilities.workspace.dap)
        XCTAssertTrue(RemoteCapabilities.workspace.isEnabled(.dap))
        let workspace = RemoteWorkspaceFrames()
        let hello = try workspace.hello(version: "0.1.0", capabilitiesJSON: nil)
        let helloJSON = try self.json(of: hello.frame)
        let caps = try XCTUnwrap(helloJSON["capabilities"] as? [String: Any])
        XCTAssertEqual((caps["dap"] as? NSNumber)?.boolValue, true)

        let spawn = try workspace.dapSpawn(
            program: "lldb-dap", args: ["--stdio"], cwd: "/remote/ws",
            env: ["LLDB_LOG": "1"])
        let spawnJSON = try self.json(of: spawn.frame)
        XCTAssertEqual(spawnJSON["type"] as? String, "dap_spawn")
        XCTAssertEqual(spawnJSON["program"] as? String, "lldb-dap")
        XCTAssertEqual(spawnJSON["args"] as? [String], ["--stdio"])
        XCTAssertEqual(spawnJSON["cwd"] as? String, "/remote/ws")
        let env = try XCTUnwrap(spawnJSON["env"] as? [[String: Any]])
        XCTAssertEqual(env.first?["key"] as? String, "LLDB_LOG")
        XCTAssertEqual(env.first?["value"] as? String, "1")

        let data = try workspace.dapData(sessionID: spawn.id, data: "dap-bytes")
        let dataJSON = try self.json(of: data)
        XCTAssertEqual(dataJSON["type"] as? String, "dap_data")
        XCTAssertEqual((dataJSON["id"] as? NSNumber)?.uint64Value, spawn.id)
        XCTAssertEqual(dataJSON["data"] as? String, "dap-bytes")
        let close = try workspace.dapClose(sessionID: spawn.id)
        XCTAssertEqual(try self.json(of: close)["type"] as? String, "dap_close")
        XCTAssertThrowsError(try workspace.dapData(sessionID: 987_654, data: "x"))

        // Feed daemon frames: spawned + chunks queue typed events while the
        // session stays pending until its terminal exit.
        let spawnedFrame = RemoteProtoFrame.encode(json: ["type": "dap_spawned", "id": spawn.id])
        XCTAssertEqual(try workspace.feed(frame: spawnedFrame), [.dapSpawned(id: spawn.id)])
        XCTAssertEqual(try workspace.status().dapIDs, [spawn.id])
        let chunkFrame = RemoteProtoFrame.encode(json: [
            "type": "dap_data", "id": spawn.id, "data": "chunk",
        ])
        XCTAssertEqual(
            try workspace.feed(frame: chunkFrame), [.dapData(id: spawn.id, data: "chunk")])
        let stderrFrame = RemoteProtoFrame.encode(json: [
            "type": "dap_stderr", "id": spawn.id, "data": "adapter log\n",
        ])
        XCTAssertEqual(
            try workspace.feed(frame: stderrFrame),
            [.dapStderr(id: spawn.id, data: "adapter log\n")])
        let exitFrame = RemoteProtoFrame.encode(json: [
            "type": "exit", "id": spawn.id, "code": 0,
        ])
        XCTAssertEqual(try workspace.feed(frame: exitFrame), [.exit(id: spawn.id, code: 0)])
        XCTAssertTrue(try workspace.status().dapIDs.isEmpty)
        XCTAssertThrowsError(try workspace.dapClose(sessionID: spawn.id))
    }

    func testHelloWithAuthTokenSendsTokenAndOmitsWhenAbsent() throws {
        let workspace = RemoteWorkspaceFrames()
        // No token: field absent (byte-identical to the plain hello).
        let plain = try workspace.hello(version: "0.1.0", capabilitiesJSON: nil)
        let plainJSON = try self.json(of: plain.frame)
        XCTAssertNil(plainJSON["auth_token"] as? String)
        // An empty token is also "no token".
        let empty = try workspace.hello(version: "0.1.0", capabilitiesJSON: nil, authToken: "")
        XCTAssertNil(try self.json(of: empty.frame)["auth_token"] as? String)

        // With a token: the additive field carries it verbatim.
        let authed = try workspace.hello(
            version: "0.1.0", capabilitiesJSON: nil, authToken: "test-token-0123456789")
        let authedJSON = try self.json(of: authed.frame)
        XCTAssertEqual(authedJSON["auth_token"] as? String, "test-token-0123456789")
        XCTAssertEqual((authedJSON["protocol"] as? NSNumber)?.intValue, 2)
    }

    func testFsWriteFrameShape() throws {
        let workspace = RemoteWorkspaceFrames()
        let built = try workspace.fsWrite(path: "/w/a.txt", data: "héllo", atomic: true)
        let json = try self.json(of: built.frame)
        XCTAssertEqual(json["type"] as? String, "fs_write")
        XCTAssertEqual((json["id"] as? NSNumber)?.uint64Value, built.id)
        XCTAssertEqual(json["data"] as? String, "héllo")
        XCTAssertEqual((json["atomic"] as? NSNumber)?.boolValue, true)
    }

    func testFsWriteInteriorNulNotTruncated() throws {
        // Issue #104: fsWrite is length-prefixed, so content past an
        // interior NUL reaches the frame whole instead of truncating
        // at the NUL (C-string builder).
        let workspace = RemoteWorkspaceFrames()
        let built = try workspace.fsWrite(path: "/w/a.txt", data: "a\u{0}b", atomic: true)
        let json = try self.json(of: built.frame)
        XCTAssertEqual(json["data"] as? String, "a\u{0}b")
        XCTAssertEqual((json["atomic"] as? NSNumber)?.boolValue, true)
    }

    func testFeedDecodesFsListResultAndStatusTracksPending() throws {
        let workspace = RemoteWorkspaceFrames()
        let built = try workspace.fsList(path: "/remote/ws", includeHidden: true)
        XCTAssertEqual(try workspace.status().pendingCount, 1)
        XCTAssertEqual(try workspace.status().nextID, built.id + 1)

        let frame = RemoteProtoFrame.encode(json: [
            "type": "fs_list_result", "id": built.id, "path": "/remote/ws",
            "entries": [
                ["name": "Day01.java", "path": "/remote/ws/Day01.java", "kind": "file",
                 "size": 42, "modified_unix_secs": 1700000000],
                ["name": "lib", "path": "/remote/ws/lib", "kind": "directory"],
            ],
        ])
        let events = try workspace.feed(frame: frame)
        guard case .fsList(let id, let path, let entries) = events.first else {
            return XCTFail("expected fsList event, got \(events)")
        }
        XCTAssertEqual(id, built.id)
        XCTAssertEqual(path, "/remote/ws")
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].kind, .file)
        XCTAssertEqual(entries[0].size, 42)
        XCTAssertEqual(entries[1].kind, .directory)
        XCTAssertNil(entries[1].size)
        // Terminal reply leaves the pending set.
        XCTAssertEqual(try workspace.status().pendingCount, 0)
    }

    func testFeedDecodesSearchHitAndRenamedWatchEvent() throws {
        let workspace = RemoteWorkspaceFrames()
        let search = try workspace.search(
            root: "/remote/ws", pattern: "TODO", regex: false,
            caseSensitive: true, glob: nil, maxResults: -1)
        let hitFrame = RemoteProtoFrame.encode(json: [
            "type": "search_result", "id": search.id,
            "hit": ["path": "/remote/ws/Day01.java", "line": 3, "column": 5, "text": "// TODO fix"],
        ])
        let hitEvents = try workspace.feed(frame: hitFrame)
        guard case .searchHit(let id, let hit) = hitEvents.first else {
            return XCTFail("expected searchHit event, got \(hitEvents)")
        }
        XCTAssertEqual(id, search.id)
        XCTAssertEqual(hit.line, 3)
        XCTAssertEqual(hit.column, 5)
        XCTAssertEqual(hit.text, "// TODO fix")
        // Search stays pending until its terminal exit.
        XCTAssertEqual(try workspace.status().searchIDs, [search.id])

        let watch = try workspace.fsWatch(path: "/remote/ws", recursive: true)
        let watchFrame = RemoteProtoFrame.encode(json: [
            "type": "fs_watch_event", "id": watch.id,
            "event": ["type": "renamed", "from": "/w/a", "to": "/w/b"],
        ])
        let watchEvents = try workspace.feed(frame: watchFrame)
        guard case .fsWatch(_, let event) = watchEvents.first else {
            return XCTFail("expected fsWatch event, got \(watchEvents)")
        }
        XCTAssertEqual(event, .renamed(from: "/w/a", to: "/w/b"))
        XCTAssertEqual(event.affectedPaths, ["/w/a", "/w/b"])
        XCTAssertEqual(try workspace.status().watchIDs, [watch.id])
    }

    func testFeedIgnoresForeignIDAndRejectsGarbage() throws {
        let workspace = RemoteWorkspaceFrames()
        let foreign = RemoteProtoFrame.encode(json: [
            "type": "fs_list_result", "id": 999, "path": "/remote/ws", "entries": [],
        ])
        XCTAssertTrue(try workspace.feed(frame: foreign).isEmpty)
        XCTAssertThrowsError(try workspace.feed(frame: RemoteProtoFrame.framed(payload: Data("not json".utf8))))
    }

    func testFeedRejectsUnknownErrorCodeAndMapsKnownOnes() throws {
        let workspace = RemoteWorkspaceFrames()
        let built = try workspace.fsStat(path: "/remote/ws/Day01.java")
        // The proto error-code enum is closed: a frame from a newer
        // daemon is malformed input — feed throws and the handle is
        // untouched (the request stays pending).
        let future = RemoteProtoFrame.encode(json: [
            "type": "error", "id": built.id, "code": "brand_new_code", "message": "boom",
        ])
        XCTAssertThrowsError(try workspace.feed(frame: future))
        XCTAssertEqual(try workspace.status().pendingCount, 1)

        let known = RemoteProtoFrame.encode(json: [
            "type": "error", "id": built.id, "code": "not_found", "message": "no such path",
        ])
        let events = try workspace.feed(frame: known)
        XCTAssertEqual(events, [.error(id: built.id, code: .notFound, message: "no such path")])
        XCTAssertEqual(try workspace.status().pendingCount, 0)
    }

    // MARK: - Interactive PTY frames (issue #192)

    func testPtyOpenInputResizeCloseFrameShapes() throws {
        let workspace = RemoteWorkspaceFrames()
        let open = try workspace.ptyOpen(
            command: "/bin/zsh", args: ["-l"], cwd: "/remote/ws",
            env: ["FOO": "bar"], cols: 100, rows: 30)
        let openJSON = try self.json(of: open.frame)
        XCTAssertEqual(openJSON["type"] as? String, "pty_open")
        XCTAssertEqual((openJSON["id"] as? NSNumber)?.uint64Value, open.id)
        XCTAssertEqual(openJSON["command"] as? String, "/bin/zsh")
        XCTAssertEqual(openJSON["args"] as? [String], ["-l"])
        XCTAssertEqual(openJSON["cwd"] as? String, "/remote/ws")
        XCTAssertEqual((openJSON["cols"] as? NSNumber)?.intValue, 100)
        XCTAssertEqual((openJSON["rows"] as? NSNumber)?.intValue, 30)
        let env = try XCTUnwrap(openJSON["env"] as? [[String: Any]])
        XCTAssertEqual(env.first?["key"] as? String, "FOO")
        XCTAssertEqual(env.first?["value"] as? String, "bar")
        XCTAssertEqual(try workspace.status().ptyIDs, [open.id])

        let inputFrame = try workspace.ptyInput(sessionID: open.id, data: "\u{03}")
        let inputJSON = try self.json(of: inputFrame)
        XCTAssertEqual(inputJSON["type"] as? String, "pty_input")
        XCTAssertEqual((inputJSON["id"] as? NSNumber)?.uint64Value, open.id)
        XCTAssertEqual(inputJSON["data"] as? String, "\u{03}")

        let resizeFrame = try workspace.ptyResize(sessionID: open.id, cols: 120, rows: 40)
        let resizeJSON = try self.json(of: resizeFrame)
        XCTAssertEqual(resizeJSON["type"] as? String, "pty_resize")
        XCTAssertEqual((resizeJSON["cols"] as? NSNumber)?.intValue, 120)
        XCTAssertEqual((resizeJSON["rows"] as? NSNumber)?.intValue, 40)

        let closeFrame = try workspace.ptyClose(sessionID: open.id)
        let closeJSON = try self.json(of: closeFrame)
        XCTAssertEqual(closeJSON["type"] as? String, "pty_close")
        XCTAssertEqual((closeJSON["id"] as? NSNumber)?.uint64Value, open.id)

        // Invalid sizes and unknown session ids are rejected locally.
        XCTAssertThrowsError(try workspace.ptyOpen(
            command: nil, args: [], cwd: nil, env: nil, cols: 0, rows: 24))
        XCTAssertThrowsError(try workspace.ptyInput(sessionID: open.id + 99, data: "x"))
        XCTAssertThrowsError(try workspace.ptyResize(sessionID: open.id + 99, cols: 80, rows: 24))
        XCTAssertThrowsError(try workspace.ptyClose(sessionID: open.id + 99))
    }

    func testFeedPtyOpenedOutputAndTerminalExit() throws {
        let workspace = RemoteWorkspaceFrames()
        let open = try workspace.ptyOpen(
            command: nil, args: [], cwd: nil, env: nil, cols: 80, rows: 24)
        let opened = try workspace.feed(frame: RemoteProtoFrame.encode(json: [
            "type": "pty_opened", "id": open.id,
        ]))
        XCTAssertEqual(opened, [.ptyOpened(id: open.id)])
        let output = try workspace.feed(frame: RemoteProtoFrame.encode(json: [
            "type": "pty_output", "id": open.id, "data": "hello\r\n",
        ]))
        XCTAssertEqual(output, [.ptyOutput(id: open.id, data: "hello\r\n")])
        XCTAssertEqual(try workspace.status().ptyIDs, [open.id])
        let exit = try workspace.feed(frame: RemoteProtoFrame.encode(json: [
            "type": "exit", "id": open.id, "code": 7,
        ]))
        XCTAssertEqual(exit, [.exit(id: open.id, code: 7)])
        XCTAssertEqual(try workspace.status().ptyIDs, [])
        // Frames after the terminal exit are ignored (id no longer pending).
        XCTAssertTrue(try workspace.feed(frame: RemoteProtoFrame.encode(json: [
            "type": "pty_output", "id": open.id, "data": "late",
        ])).isEmpty)
    }
}

// MARK: - Small pure helpers

final class RemoteHelpersTests: XCTestCase {
    func testURIPathMapping() {
        XCTAssertEqual(RemoteURI.uri(forRemotePath: "/remote/ws/My Day.java"),
                       "file:///remote/ws/My%20Day.java")
        XCTAssertEqual(RemoteURI.remotePath(forURI: "file:///remote/ws/My%20Day.java"),
                       "/remote/ws/My Day.java")
        XCTAssertEqual(RemoteURI.remotePath(forURI: "file://macbook/remote/ws/Day01.java"),
                       "/remote/ws/Day01.java")
        XCTAssertNil(RemoteURI.remotePath(forURI: "https://example.com/x"))
        let path = "/remote/ws/café.java"
        XCTAssertEqual(RemoteURI.remotePath(forURI: RemoteURI.uri(forRemotePath: path)), path)
    }

    func testSnippetExpansion() {
        XCTAssertEqual(SnippetExpander.expandedText("print(${1:value})"), "print(value)")
        XCTAssertEqual(SnippetExpander.expandedText("fn $1($2) $0"), "fn () ")
        XCTAssertEqual(SnippetExpander.expandedText("${1}"), "")
        XCTAssertEqual(SnippetExpander.expandedText("${TM_SELECTED_TEXT:hi}"), "")
        XCTAssertEqual(SnippetExpander.expandedText("plainLabel"), "plainLabel")
    }

    func testCompletionInserterOffsets() {
        let text = "ab\ncd\nef"
        XCTAssertEqual(RemoteCompletionInserter.inserting("X", into: text, atLine: 1, column: 1),
                       "Xab\ncd\nef")
        XCTAssertEqual(RemoteCompletionInserter.inserting("X", into: text, atLine: 2, column: 2),
                       "ab\ncXd\nef")
        XCTAssertEqual(RemoteCompletionInserter.inserting("X", into: text, atLine: 3, column: 99),
                       "ab\ncd\nefX")
        XCTAssertEqual(RemoteCompletionInserter.characterOffset(line: 2, column: 1, in: text), 3)
    }

    func testLanguageServerSuggestions() {
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/Day01.java")?.program, "jdtls")
        XCTAssertEqual(RemoteLspConfiguration.languageID(forRemotePath: "/w/Day01.java"), "java")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/solve.py")?.program,
                       "pyright-langserver")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/solve.py")?.languageID, "python")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/app.ts")?.program,
                       "typescript-language-server")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/app.ts")?.languageID, "typescript")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/app.tsx")?.languageID, "typescriptreact")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/app.js")?.languageID, "javascript")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/app.jsx")?.languageID, "javascriptreact")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/main.swift")?.program, "sourcekit-lsp")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/main.swift")?.languageID, "swift")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/main.rs")?.program, "rust-analyzer")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/main.rs")?.languageID, "rust")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/main.c")?.program, "clangd")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/main.c")?.languageID, "c")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/main.cpp")?.program, "clangd")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/main.cpp")?.languageID, "cpp")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/main.hpp")?.languageID, "cpp")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/main.go")?.program, "gopls")
        XCTAssertEqual(RemoteLspConfiguration.server(forRemotePath: "/w/main.go")?.languageID, "go")
        XCTAssertNil(RemoteLspConfiguration.server(forRemotePath: "/w/input.txt"))
        XCTAssertEqual(RemoteLspConfiguration.languageID(forRemotePath: "/w/input.txt"), "plaintext")
    }
}

// MARK: - Fake daemon (test double speaking real protocol v1 frames)

/// In-process `kestrel-remote` stand-in behind the `RemoteFrameChannel`
/// seam (#34): roots-confined in-memory filesystem, watch events,
/// host search, and a scripted fake LSP server (TODO-line
/// diagnostics + fixed completions). Client frames are decoded as
/// JSON and answered with genuine protocol v1 response frames, so
/// the `RemoteWorkspaceFrames` state machine is exercised end to end.
/// Lives only in tests; the app target contains no fake.
struct RecordedPtyResize: Equatable {
    var cols: Int
    var rows: Int
}

final class ScriptedDaemonChannel: RemoteFrameChannel {
    var onData: ((Data) -> Void)?
    var onClose: ((String?) -> Void)?

    let root: String
    /// Whether the fake daemon advertises/serves the `pty` capability.
    /// Set false to stand in for an older `kestrel-remote` (issue #192
    /// "host daemon too old" path).
    let supportsPty: Bool
    /// Whether the fake daemon advertises/serves the `dap` capability
    /// (issue #194). False stands in for an older `kestrel-remote`.
    let supportsDap: Bool
    /// When true the fake adapter reports two threads, two stack frames
    /// on thread 1, and per-frame scopes (phase 2 picker/selection tests).
    let dapMultiThread: Bool
    private let queue = DispatchQueue(label: "com.willcraig.kestrel.fakeDaemonChannel")
    private var files: [String: String]
    private var dirs: Set<String>
    private var watchers: [(id: UInt64, path: String, recursive: Bool)] = []
    private var activeSearches: Set<UInt64> = []
    private var lspBuffers: [UInt64: Data] = [:]
    private var lspOpenDocs: [UInt64: [String: String]] = [:]
    private let lspCapabilities: [String: Any]
    private var recordedLspMethods: [String] = []
    private(set) var receivedCancels: [UInt64] = []
    private var ptySessions: [UInt64: RecordedPtyResize] = [:]
    private var ptyOpenSizes: [RecordedPtyResize] = []
    private var ptyInputs: [String] = []
    private var ptyResizes: [RecordedPtyResize] = []
    private var ptyCloseCount = 0
    private var dapBuffers: [UInt64: Data] = [:]
    private var dapNextSeq: [UInt64: Int] = [:]
    private var dapCommands: [String] = []
    private var dapLaunchArgs: [[String: Any]] = []
    private var dapBreakpoints: [String: [Int]] = [:]
    private var dapBreakpointPayloads: [String: [[String: Any]]] = [:]
    private var dapStackLine = 7
    private var dapDisconnectCount = 0
    private var dapLastSessionID: UInt64?
    private var dapEvaluateArguments: [[String: Any]] = []
    private var dapExtraCapabilities: [String: Any] = [:]
    /// Responses the app sent back to adapter→client requests.
    private var dapClientResponses: [[String: Any]] = []
    private var dapRestartArgs: [[String: Any]] = []
    private var dapRestartFrameArgs: [[String: Any]] = []

    init(root: String, files: [String: String], dirs: Set<String>,
         lspCapabilities: [String: Any]? = nil, supportsPty: Bool = true,
         supportsDap: Bool = true, dapMultiThread: Bool = false,
         dapExtraCapabilities: [String: Any] = [:]) {
        self.root = root
        self.files = files
        self.dirs = dirs
        self.supportsPty = supportsPty
        self.supportsDap = supportsDap
        self.dapMultiThread = dapMultiThread
        self.dapExtraCapabilities = dapExtraCapabilities
        let defaultCapabilities: [String: Any] = [
            "textDocumentSync": 1,
            "completionProvider": [String: Any](),
            "hoverProvider": true,
            "definitionProvider": true,
            "typeDefinitionProvider": true,
            "referencesProvider": true,
            "renameProvider": ["prepareProvider": true] as [String: Any],
        ]
        self.lspCapabilities = lspCapabilities ?? defaultCapabilities
    }

    func sendFrame(_ frame: Data) {
        guard let json = RemoteProtoFrame.decodeJSON(frame) else { return }
        queue.async { [weak self] in self?.handle(json) }
    }

    func close() {}

    // Test-facing state access (serial queue).

    func fileContents(_ path: String) -> String? {
        queue.sync { files[path] }
    }

    func simulateExternalWrite(path: String, text: String) {
        queue.async { [weak self] in
            guard let self else { return }
            let existed = files[path] != nil
            files[path] = text
            notifyWatchers(path: path, created: !existed)
        }
    }

    func recordedCancels() -> [UInt64] {
        queue.sync { receivedCancels }
    }

    func watcherCount() -> Int {
        queue.sync { watchers.count }
    }

    func lspMethods() -> [String] {
        queue.sync { recordedLspMethods }
    }

    func ptyOpenSizesReceived() -> [RecordedPtyResize] {
        queue.sync { ptyOpenSizes }
    }

    func ptyInputsReceived() -> [String] {
        queue.sync { ptyInputs }
    }

    func ptyResizesReceived() -> [RecordedPtyResize] {
        queue.sync { ptyResizes }
    }

    func ptyClosesReceived() -> Int {
        queue.sync { ptyCloseCount }
    }

    func ptySessionSize(_ id: UInt64) -> RecordedPtyResize? {
        queue.sync { ptySessions[id] }
    }

    func dapCommandsReceived() -> [String] {
        queue.sync { dapCommands }
    }

    func dapBreakpointsReceived() -> [String: [Int]] {
        queue.sync { dapBreakpoints }
    }

    func dapLaunchArgumentsReceived() -> [[String: Any]] {
        queue.sync { dapLaunchArgs }
    }

    func dapDisconnectsReceived() -> Int {
        queue.sync { dapDisconnectCount }
    }

    func dapEvaluateArgumentsReceived() -> [[String: Any]] {
        queue.sync { dapEvaluateArguments }
    }

    /// Full breakpoint objects sent by the app in each `setBreakpoints`
    /// request (phase 3: condition/hitCondition/logMessage assertions).
    func dapBreakpointPayloadsReceived() -> [String: [[String: Any]]] {
        queue.sync { dapBreakpointPayloads }
    }

    /// Responses the app wrote back for adapter→client requests.
    func dapResponsesReceived() -> [[String: Any]] {
        queue.sync { dapClientResponses }
    }

    func dapRestartArgumentsReceived() -> [[String: Any]] {
        queue.sync { dapRestartArgs }
    }

    func dapRestartFrameArgumentsReceived() -> [[String: Any]] {
        queue.sync { dapRestartFrameArgs }
    }

    /// Sends an adapter→client request (e.g. `source`, `runInTerminal`)
    /// mid-session on the live DAP buffer (phase 3).
    func emitDapAdapterRequest(command: String, arguments: [String: Any] = [:]) {
        queue.async { [weak self] in
            guard let self, let id = self.dapLastSessionID else { return }
            self.sendDapMessage(sessionID: id, [
                "type": "request", "command": command, "arguments": arguments,
            ])
        }
    }

    /// Emits a daemon-level `dap_stderr` frame (adapter process stderr),
    /// as the real daemon does for adapter diagnostics.
    func emitDapAdapterStderr(_ text: String) {
        queue.async { [weak self] in
            guard let self, let id = dapLastSessionID else { return }
            send(["type": "dap_stderr", "id": id, "data": text])
        }
    }

    /// Emits a DAP `output` event directly (debuggee/adapter output).
    func emitDapOutput(category: String, output: String) {
        queue.async { [weak self] in
            guard let self, let id = dapLastSessionID else { return }
            sendDapEvent(sessionID: id, name: "output", body: [
                "category": category, "output": output,
            ])
        }
    }

    /// Emits a DAP `stopped` event directly (e.g. an exception stop).
    func emitDapStopped(reason: String, threadID: Int = 1) {
        queue.async { [weak self] in
            guard let self, let id = dapLastSessionID else { return }
            sendDapEvent(sessionID: id, name: "stopped", body: [
                "reason": reason, "threadId": threadID, "allThreadsStopped": true,
            ])
        }
    }

    // MARK: Frame handling

    private func handle(_ json: [String: Any]) {
        guard let type = json["type"] as? String else { return }
        let id = (json["id"] as? NSNumber)?.uint64Value ?? 0
        func string(_ key: String) -> String { json[key] as? String ?? "" }
        func flag(_ key: String) -> Bool { (json[key] as? NSNumber)?.boolValue ?? false }
        func nonNegativeInt(_ key: String) -> Int? {
            guard let number = json[key] as? NSNumber else { return nil }
            let value = number.intValue
            return value >= 0 ? value : nil
        }
        switch type {
        case "hello":
            let proto = (json["protocol"] as? NSNumber)?.intValue ?? 0
            // Protocol 2 (remote-proto v2): answer at the client's
            // major, like the real
            // daemon; anything newer is refused loudly.
            guard proto == 1 || proto == 2 else {
                sendError(id: id, code: "unsupported_protocol", message: "unsupported protocol \(proto)")
                return
            }
            // Advertise everything; negotiation is the intersection
            // with what the client asked for (mirrors the real daemon).
            let caps = json["capabilities"] as? [String: Any] ?? [:]
            func asked(_ key: String) -> Bool { (caps[key] as? NSNumber)?.boolValue ?? false }
            send(["type": "pong", "id": id, "protocol": proto, "version": "0.9.9-fake",
                  "capabilities": [
                    "exec": asked("exec"), "pty": supportsPty && asked("pty"),
                    "lsp": asked("lsp"),
                    "fs_read": asked("fs_read"), "fs_write": asked("fs_write"),
                    "fs_watch": asked("fs_watch"), "search": asked("search"),
                    "fs_mutate": asked("fs_mutate"),
                    "dap": supportsDap && asked("dap"),
                  ]])
        case "cancel":
            let target = (json["target"] as? NSNumber)?.uint64Value ?? 0
            receivedCancels.append(target)
            let wasWatching = watchers.contains { $0.id == target }
            watchers.removeAll { $0.id == target }
            let wasSearching = activeSearches.remove(target) != nil
            let wasLsp = lspBuffers[target] != nil
            lspBuffers.removeValue(forKey: target)
            let wasPty = ptySessions.removeValue(forKey: target) != nil
            if wasPty { ptyCloseCount += 1 }
            let wasDap = dapBuffers.removeValue(forKey: target) != nil
            send(["type": "ack", "id": id])
            if wasWatching || wasSearching || wasLsp || wasPty || wasDap {
                sendError(id: target, code: "cancelled", message: "cancelled by client")
            }
        case "pty_open":
            guard supportsPty else {
                sendError(id: id, code: "not_implemented", message: "not implemented yet")
                return
            }
            let cols = nonNegativeInt("cols") ?? 0
            let rows = nonNegativeInt("rows") ?? 0
            guard cols >= 1, rows >= 1 else {
                sendError(id: id, code: "invalid_input", message: "invalid terminal size")
                return
            }
            let size = RecordedPtyResize(cols: cols, rows: rows)
            ptySessions[id] = size
            ptyOpenSizes.append(size)
            send(["type": "pty_opened", "id": id])
        case "pty_input":
            guard ptySessions[id] != nil else { return }
            let data = string("data")
            ptyInputs.append(data)
            // Fake shell echo: every input chunk comes back as PTY output.
            send(["type": "pty_output", "id": id, "data": data])
        case "pty_resize":
            guard var session = ptySessions[id] else { return }
            let cols = nonNegativeInt("cols") ?? 0
            let rows = nonNegativeInt("rows") ?? 0
            guard cols >= 1, rows >= 1 else {
                sendError(id: id, code: "invalid_input", message: "invalid terminal size")
                return
            }
            session.cols = cols
            session.rows = rows
            ptySessions[id] = session
            ptyResizes.append(session)
        case "pty_close":
            guard ptySessions.removeValue(forKey: id) != nil else { return }
            ptyCloseCount += 1
            send(["type": "exit", "id": id, "code": 0])
        case "fs_read":
            let path = string("path")
            guard isInside(path) else { return sendError(id: id, code: "forbidden", message: "outside root") }
            guard let contents = files[path] else {
                return sendError(id: id, code: "not_found", message: "no such file")
            }
            let bytes = Array(contents.utf8)
            let start = min(nonNegativeInt("offset") ?? 0, bytes.count)
            let end = nonNegativeInt("max_bytes").map { min(bytes.count, start + $0) } ?? bytes.count
            let slice = String(decoding: bytes[start..<end], as: UTF8.self)
            send(["type": "fs_read_result", "id": id, "path": path, "data": slice,
                  "eof": end >= bytes.count])
        case "fs_write":
            let path = string("path")
            guard isInside(path) else { return sendError(id: id, code: "forbidden", message: "outside root") }
            let existed = files[path] != nil
            files[path] = string("data")
            send(["type": "ack", "id": id])
            notifyWatchers(path: path, created: !existed)
        case "fs_list":
            let path = string("path")
            guard isInside(path) else { return sendError(id: id, code: "forbidden", message: "outside root") }
            guard dirs.contains(path) else {
                return sendError(id: id, code: "not_found", message: "no such directory")
            }
            var entries: [[String: Any]] = []
            for dir in dirs.sorted() where dir != path && parent(of: dir) == path {
                entries.append(entry(name: base(dir), path: dir, kind: "directory", size: nil))
            }
            for (file, contents) in files.sorted(by: { $0.key < $1.key }) where parent(of: file) == path {
                entries.append(entry(name: base(file), path: file, kind: "file",
                                     size: contents.utf8.count))
            }
            if !flag("include_hidden") {
                entries.removeAll { (($0["name"] as? String) ?? "").hasPrefix(".") }
            }
            send(["type": "fs_list_result", "id": id, "path": path, "entries": entries])
        case "fs_stat":
            let path = string("path")
            guard isInside(path) else { return sendError(id: id, code: "forbidden", message: "outside root") }
            if dirs.contains(path) {
                send(["type": "fs_stat_result", "id": id, "stat": [
                    "path": path, "kind": "directory", "modified_unix_secs": 1700000000,
                ]])
            } else if let contents = files[path] {
                send(["type": "fs_stat_result", "id": id, "stat": [
                    "path": path, "kind": "file", "size": contents.utf8.count,
                    "modified_unix_secs": 1700000000, "readonly": false,
                ]])
            } else {
                sendError(id: id, code: "not_found", message: "no such path")
            }
        case "fs_watch":
            let path = string("path")
            guard isInside(path) else { return sendError(id: id, code: "forbidden", message: "outside root") }
            watchers.append((id: id, path: path, recursive: flag("recursive")))
        case "search":
            let searchRoot = string("root")
            guard isInside(searchRoot) else { return sendError(id: id, code: "forbidden", message: "outside root") }
            activeSearches.insert(id)
            handleSearch(id: id, root: searchRoot, pattern: string("pattern"),
                         regex: flag("regex"), caseSensitive: flag("case_sensitive"),
                         glob: json["glob"] as? String,
                         maxResults: nonNegativeInt("max_results"))
            activeSearches.remove(id)
        case "lsp_spawn":
            lspBuffers[id] = Data()
            send(["type": "lsp_spawned", "id": id])
        case "lsp_data":
            guard lspBuffers[id] != nil else { return }
            lspBuffers[id]?.append(Data(string("data").utf8))
            drainLsp(id: id)
        case "lsp_close":
            lspBuffers.removeValue(forKey: id)
            send(["type": "exit", "id": id, "code": 0])
        case "dap_spawn":
            guard supportsDap else {
                sendError(id: id, code: "not_implemented", message: "dap not supported")
                return
            }
            dapBuffers[id] = Data()
            dapNextSeq[id] = 1
            dapLastSessionID = id
            send(["type": "dap_spawned", "id": id])
        case "dap_data":
            guard dapBuffers[id] != nil else { return }
            dapBuffers[id]?.append(Data(string("data").utf8))
            drainDap(id: id)
        case "dap_close":
            guard dapBuffers.removeValue(forKey: id) != nil else { return }
            send(["type": "exit", "id": id, "code": 0])
        default:
            break
        }
    }

    // MARK: Fake DAP adapter (issue #194)

    private func drainDap(id: UInt64) {
        while let message = nextDapMessage(id: id) {
            handleDapMessage(sessionID: id, message: message)
        }
    }

    private func nextDapMessage(id: UInt64) -> [String: Any]? {
        guard var buffer = dapBuffers[id] else { return nil }
        let marker = Data([13, 10, 13, 10])
        guard let range = buffer.range(of: marker) else { return nil }
        let header = String(data: buffer.subdata(in: 0..<range.lowerBound), encoding: .ascii) ?? ""
        var length: Int?
        for line in header.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2,
               parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                length = Int(parts[1].trimmingCharacters(in: .whitespaces))
            }
        }
        guard let length, buffer.count >= range.upperBound + length else { return nil }
        let body = buffer.subdata(in: range.upperBound..<(range.upperBound + length))
        buffer.removeSubrange(0..<(range.upperBound + length))
        dapBuffers[id] = buffer
        return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    }

    private func sendDapMessage(sessionID: UInt64, _ raw: [String: Any]) {
        var payload = raw
        let seq = dapNextSeq[sessionID] ?? 1
        dapNextSeq[sessionID] = seq + 1
        payload["seq"] = seq
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let frame = "Content-Length: \(data.count)\r\n\r\n" + String(decoding: data, as: UTF8.self)
        send(["type": "dap_data", "id": sessionID, "data": frame])
    }

    private func sendDapResponse(
        sessionID: UInt64, request: [String: Any], success: Bool = true,
        body: [String: Any]? = nil, message: String? = nil
    ) {
        var payload: [String: Any] = [
            "type": "response",
            "request_seq": (request["seq"] as? NSNumber)?.intValue ?? 0,
            "command": request["command"] as? String ?? "",
            "success": success,
        ]
        if let body { payload["body"] = body }
        if let message { payload["message"] = message }
        sendDapMessage(sessionID: sessionID, payload)
    }

    private func sendDapEvent(
        sessionID: UInt64, name: String, body: [String: Any]? = nil
    ) {
        var payload: [String: Any] = ["type": "event", "event": name]
        if let body { payload["body"] = body }
        sendDapMessage(sessionID: sessionID, payload)
    }

    private func handleDapMessage(sessionID: UInt64, message: [String: Any]) {
        // Adapter→client requests are answered by the app with a DAP
        // response; record it instead of treating it as a client request.
        if (message["type"] as? String) == "response" {
            dapClientResponses.append(message)
            return
        }
        guard (message["type"] as? String) == "request" else { return }
        let command = message["command"] as? String ?? ""
        dapCommands.append(command)
        let arguments = message["arguments"] as? [String: Any] ?? [:]
        switch command {
        case "initialize":
            var capabilities: [String: Any] = [
                "supportsConfigurationDoneRequest": true,
                "supportsConditionalBreakpoints": true,
                "supportsTerminateRequest": true,
                "supportsExceptionInfoRequest": true,
            ]
            for (key, value) in dapExtraCapabilities { capabilities[key] = value }
            sendDapResponse(sessionID: sessionID, request: message, body: capabilities)
            sendDapEvent(sessionID: sessionID, name: "initialized")
        case "launch", "attach":
            dapLaunchArgs.append(arguments)
            sendDapResponse(sessionID: sessionID, request: message)
        case "setBreakpoints":
            let source = arguments["source"] as? [String: Any] ?? [:]
            let path = source["path"] as? String ?? ""
            let breakpoints = arguments["breakpoints"] as? [[String: Any]] ?? []
            let lines = breakpoints.compactMap { ($0["line"] as? NSNumber)?.intValue }
            dapBreakpoints[path] = lines
            dapBreakpointPayloads[path] = breakpoints
            if let first = lines.first { dapStackLine = first }
            sendDapResponse(sessionID: sessionID, request: message, body: [
                "breakpoints": lines.enumerated().map { index, line in
                    ["id": index + 1, "verified": true, "line": line] as [String: Any]
                },
            ])
        case "configurationDone":
            sendDapResponse(sessionID: sessionID, request: message)
            let hasBreakpoints = dapBreakpoints.values.contains { !$0.isEmpty }
            sendDapEvent(sessionID: sessionID, name: "stopped", body: [
                "reason": hasBreakpoints ? "breakpoint" : "entry",
                "threadId": 1,
                "allThreadsStopped": true,
            ])
        case "threads":
            let threadList: [[String: Any]] = dapMultiThread
                ? [["id": 1, "name": "main"], ["id": 2, "name": "worker"]]
                : [["id": 1, "name": "main"]]
            sendDapResponse(sessionID: sessionID, request: message, body: [
                "threads": threadList,
            ])
        case "stackTrace":
            let path = dapBreakpoints.keys.sorted().first {
                !(dapBreakpoints[$0] ?? []).isEmpty
            } ?? root + "/src/main.swift"
            let threadID = (arguments["threadId"] as? NSNumber)?.intValue ?? 1
            let source: [String: Any] = [
                "name": (path as NSString).lastPathComponent,
                "path": path,
            ]
            var stackFrames: [[String: Any]] = [[
                "id": threadID == 2 ? 200 : 100,
                "name": threadID == 2 ? "workerLoop" : "main",
                "source": source,
                "line": threadID == 2 ? 20 : dapStackLine,
                "column": 1,
            ]]
            if dapMultiThread, threadID != 2 {
                stackFrames.append([
                    "id": 101,
                    "name": "helper",
                    "source": source,
                    "line": 11,
                    "column": 1,
                ])
            }
            sendDapResponse(sessionID: sessionID, request: message, body: [
                "stackFrames": stackFrames,
                "totalFrames": stackFrames.count,
            ])
        case "scopes":
            let frameID = (arguments["frameId"] as? NSNumber)?.intValue ?? 0
            if frameID == 101 {
                sendDapResponse(sessionID: sessionID, request: message, body: [
                    "scopes": [
                        ["name": "HelperLocals", "variablesReference": 1010, "expensive": false],
                    ],
                ])
            } else if frameID == 200 {
                sendDapResponse(sessionID: sessionID, request: message, body: [
                    "scopes": [
                        ["name": "WorkerLocals", "variablesReference": 2000, "expensive": false],
                    ],
                ])
            } else {
                sendDapResponse(sessionID: sessionID, request: message, body: [
                    "scopes": [
                        ["name": "Locals", "variablesReference": 1000, "expensive": false],
                        ["name": "Globals", "variablesReference": 0, "expensive": false],
                    ],
                ])
            }
        case "variables":
            let reference = (arguments["variablesReference"] as? NSNumber)?.intValue ?? 0
            if reference == 1000 {
                sendDapResponse(sessionID: sessionID, request: message, body: [
                    "variables": [
                        ["name": "x", "value": "42", "type": "int", "variablesReference": 0],
                        ["name": "obj", "value": "Object", "type": "Obj", "variablesReference": 1001],
                    ],
                ])
            } else if reference == 1001 {
                sendDapResponse(sessionID: sessionID, request: message, body: [
                    "variables": [
                        ["name": "field", "value": "hello", "type": "String", "variablesReference": 0],
                    ],
                ])
            } else if reference == 1010 {
                sendDapResponse(sessionID: sessionID, request: message, body: [
                    "variables": [
                        ["name": "helperValue", "value": "99", "type": "int", "variablesReference": 0],
                    ],
                ])
            } else if reference == 2000 {
                sendDapResponse(sessionID: sessionID, request: message, body: [
                    "variables": [
                        ["name": "job", "value": "render", "type": "String", "variablesReference": 0],
                    ],
                ])
            } else {
                sendDapResponse(
                    sessionID: sessionID, request: message, success: false,
                    message: "unknown variablesReference")
            }
        case "exceptionInfo":
            sendDapResponse(sessionID: sessionID, request: message, body: [
                "exceptionId": "TestException",
                "description": "test exception description",
                "breakMode": "always",
                "details": ["message": "boom at line 7"],
            ])
        case "evaluate":
            dapEvaluateArguments.append(arguments)
            let expression = arguments["expression"] as? String ?? ""
            if expression == "missing" {
                sendDapResponse(
                    sessionID: sessionID, request: message, success: false,
                    message: "no variable named missing")
            } else if expression == "counter" {
                sendDapResponse(sessionID: sessionID, request: message, body: [
                    "result": "\(dapStackLine)", "type": "int", "variablesReference": 0,
                ])
            } else if expression == "x + 1" || expression == "a + b" {
                sendDapResponse(sessionID: sessionID, request: message, body: [
                    "result": "43", "type": "int", "variablesReference": 0,
                ])
            } else {
                sendDapResponse(sessionID: sessionID, request: message, body: [
                    "result": "ok", "type": "String", "variablesReference": 0,
                ])
            }
        case "continue":
            sendDapResponse(sessionID: sessionID, request: message, body: [
                "allThreadsContinued": true,
            ])
            sendDapEvent(sessionID: sessionID, name: "output", body: [
                "category": "stdout", "output": "debuggee stdout\n",
            ])
            sendDapEvent(sessionID: sessionID, name: "output", body: [
                "category": "stderr", "output": "debuggee stderr\n",
            ])
            sendDapEvent(sessionID: sessionID, name: "exited", body: ["exitCode": 0])
            sendDapEvent(sessionID: sessionID, name: "terminated")
        case "next", "stepIn", "stepOut":
            dapStackLine += 1
            sendDapResponse(sessionID: sessionID, request: message)
            sendDapEvent(sessionID: sessionID, name: "stopped", body: [
                "reason": "step", "threadId": 1, "allThreadsStopped": true,
            ])
        case "pause":
            sendDapResponse(sessionID: sessionID, request: message)
            sendDapEvent(sessionID: sessionID, name: "stopped", body: [
                "reason": "pause", "threadId": 1, "allThreadsStopped": true,
            ])
        case "restart":
            dapRestartArgs.append(arguments)
            sendDapResponse(sessionID: sessionID, request: message)
            sendDapEvent(sessionID: sessionID, name: "stopped", body: [
                "reason": "entry", "threadId": 1, "allThreadsStopped": true,
            ])
        case "restartFrame":
            dapRestartFrameArgs.append(arguments)
            sendDapResponse(sessionID: sessionID, request: message)
            sendDapEvent(sessionID: sessionID, name: "stopped", body: [
                "reason": "restart", "threadId": 1, "allThreadsStopped": true,
            ])
        case "disconnect":
            dapDisconnectCount += 1
            sendDapResponse(sessionID: sessionID, request: message)
        default:
            sendDapResponse(
                sessionID: sessionID, request: message, success: false,
                message: "unsupported command \(command)")
        }
    }

    private func handleSearch(id: UInt64, root: String, pattern: String, regex: Bool,
                              caseSensitive: Bool, glob: String?, maxResults: Int?) {
        let regexObject: NSRegularExpression?
        if regex {
            do {
                regexObject = try NSRegularExpression(
                    pattern: pattern,
                    options: caseSensitive ? [] : [.caseInsensitive])
            } catch {
                sendError(id: id, code: "invalid_input", message: "invalid regex")
                return
            }
        } else {
            regexObject = nil
        }
        var emitted = 0
        for path in files.keys.sorted() where isInside(path, root: root) {
            if let glob, !globMatches(glob, path: path) { continue }
            guard let contents = files[path] else { continue }
            for (index, line) in contents.components(separatedBy: "\n").enumerated() {
                let column: Int?
                let matched: Bool
                if let regexObject {
                    let range = NSRange(line.startIndex..., in: line)
                    if let m = regexObject.firstMatch(in: line, range: range) {
                        matched = true
                        column = Range(m.range, in: line).map {
                            line.distance(from: line.startIndex, to: $0.lowerBound) + 1
                        }
                    } else { matched = false; column = nil }
                } else if caseSensitive {
                    matched = line.contains(pattern)
                    column = line.range(of: pattern).map {
                        line.distance(from: line.startIndex, to: $0.lowerBound) + 1
                    }
                } else {
                    matched = line.localizedCaseInsensitiveContains(pattern)
                    column = line.range(of: pattern, options: .caseInsensitive).map {
                        line.distance(from: line.startIndex, to: $0.lowerBound) + 1
                    }
                }
                guard matched else { continue }
                var hit: [String: Any] = ["path": path, "line": index + 1, "text": line]
                if let column { hit["column"] = column }
                send(["type": "search_result", "id": id, "hit": hit])
                emitted += 1
                if let maxResults, emitted >= maxResults {
                    send(["type": "exit", "id": id, "code": 0])
                    return
                }
            }
        }
        send(["type": "exit", "id": id, "code": 0])
    }

    // MARK: Fake LSP server

    private func drainLsp(id: UInt64) {
        while let message = nextLspMessage(id: id) {
            handleLspMessage(sessionID: id, message: message)
        }
    }

    private func nextLspMessage(id: UInt64) -> [String: Any]? {
        guard var buffer = lspBuffers[id] else { return nil }
        let marker = Data([13, 10, 13, 10])
        guard let range = buffer.range(of: marker) else { return nil }
        let header = String(data: buffer.subdata(in: 0..<range.lowerBound), encoding: .ascii) ?? ""
        var length: Int?
        for line in header.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2,
               parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                length = Int(parts[1].trimmingCharacters(in: .whitespaces))
            }
        }
        guard let length, buffer.count >= range.upperBound + length else { return nil }
        let body = buffer.subdata(in: range.upperBound..<(range.upperBound + length))
        buffer.removeSubrange(0..<(range.upperBound + length))
        lspBuffers[id] = buffer
        return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    }

    private func handleLspMessage(sessionID: UInt64, message: [String: Any]) {
        let method = message["method"] as? String
        if let method { recordedLspMethods.append(method) }
        let requestID = message["id"]
        let params = (message["params"] as? [String: Any]) ?? [:]
        switch method {
        case "initialize":
            respondLsp(sessionID: sessionID, id: requestID, result: [
                "capabilities": lspCapabilities,
                "serverInfo": ["name": "FakeLS", "version": "1.0"],
            ])
        case "shutdown":
            respondLsp(sessionID: sessionID, id: requestID, result: NSNull())
        case "exit":
            send(["type": "exit", "id": sessionID, "code": 0])
            lspBuffers.removeValue(forKey: sessionID)
            lspOpenDocs.removeValue(forKey: sessionID)
        case "textDocument/didOpen":
            let doc = (params["textDocument"] as? [String: Any]) ?? [:]
            let uri = doc["uri"] as? String ?? ""
            let text = doc["text"] as? String ?? ""
            lspOpenDocs[sessionID, default: [:]][uri] = text
            publishDiagnostics(sessionID: sessionID, uri: uri, text: text)
        case "textDocument/didChange":
            let uri = ((params["textDocument"] as? [String: Any])?["uri"] as? String) ?? ""
            let changes = params["contentChanges"] as? [[String: Any]]
            let text = (changes?.first?["text"] as? String) ?? ""
            lspOpenDocs[sessionID, default: [:]][uri] = text
            publishDiagnostics(sessionID: sessionID, uri: uri, text: text)
        case "textDocument/didClose":
            let uri = ((params["textDocument"] as? [String: Any])?["uri"] as? String) ?? ""
            lspOpenDocs[sessionID]?.removeValue(forKey: uri)
        case "textDocument/completion":
            respondLsp(sessionID: sessionID, id: requestID, result: [
                ["label": "print", "insertText": "print(${1:value})", "detail": "Built-in function"],
                ["label": "TODO", "detail": "Marker comment"],
            ])
        case "textDocument/hover":
            guard lspCapabilityEnabled("hoverProvider") else {
                respondLspMethodNotFound(sessionID: sessionID, id: requestID, method: method ?? "")
                return
            }
            let (uri, line, character) = lspTextPosition(params)
            let text = lspText(sessionID: sessionID, uri: uri)
            guard let word = lspWordAt(text: text, line: line, character: character) else {
                respondLsp(sessionID: sessionID, id: requestID, result: NSNull())
                return
            }
            respondLsp(sessionID: sessionID, id: requestID, result: [
                "contents": [
                    "kind": "markdown",
                    "value": "**\(word.word)**\n\nDocs for \(word.word).",
                ],
                "range": lspRangeDict(line: line, start: word.start, end: word.end),
            ])
        case "textDocument/definition":
            guard lspCapabilityEnabled("definitionProvider") else {
                respondLspMethodNotFound(sessionID: sessionID, id: requestID, method: method ?? "")
                return
            }
            guard let location = lspDeclaration(for: params, sessionID: sessionID) else {
                respondLsp(sessionID: sessionID, id: requestID, result: NSNull())
                return
            }
            respondLsp(sessionID: sessionID, id: requestID, result: location)
        case "textDocument/typeDefinition":
            guard lspCapabilityEnabled("typeDefinitionProvider") else {
                respondLspMethodNotFound(sessionID: sessionID, id: requestID, method: method ?? "")
                return
            }
            guard let location = lspDeclaration(for: params, sessionID: sessionID),
                  let uri = location["uri"],
                  let range = location["range"] else {
                respondLsp(sessionID: sessionID, id: requestID, result: NSNull())
                return
            }
            respondLsp(sessionID: sessionID, id: requestID, result: [[
                "targetUri": uri,
                "targetRange": range,
                "targetSelectionRange": range,
            ]])
        case "textDocument/references":
            guard lspCapabilityEnabled("referencesProvider") else {
                respondLspMethodNotFound(sessionID: sessionID, id: requestID, method: method ?? "")
                return
            }
            let (uri, line, character) = lspTextPosition(params)
            let text = lspText(sessionID: sessionID, uri: uri)
            guard let word = lspWordAt(text: text, line: line, character: character) else {
                respondLsp(sessionID: sessionID, id: requestID, result: [])
                return
            }
            var locations: [[String: Any]] = []
            let docs = lspWorkspaceDocs(sessionID: sessionID)
            for path in docs.keys.sorted() {
                guard let contents = docs[path] else { continue }
                for occurrence in lspOccurrences(of: word.word, in: contents) {
                    locations.append(lspLocation(path: path, line: occurrence.line,
                                                 start: occurrence.start, end: occurrence.end))
                }
            }
            respondLsp(sessionID: sessionID, id: requestID, result: locations)
        case "textDocument/prepareRename":
            guard lspPrepareRenameEnabled() else {
                respondLspMethodNotFound(sessionID: sessionID, id: requestID, method: method ?? "")
                return
            }
            let (uri, line, character) = lspTextPosition(params)
            let text = lspText(sessionID: sessionID, uri: uri)
            guard let word = lspWordAt(text: text, line: line, character: character) else {
                respondLsp(sessionID: sessionID, id: requestID, result: NSNull())
                return
            }
            respondLsp(sessionID: sessionID, id: requestID, result: [
                "range": lspRangeDict(line: line, start: word.start, end: word.end),
                "placeholder": word.word,
            ])
        case "textDocument/rename":
            guard lspCapabilityEnabled("renameProvider") else {
                respondLspMethodNotFound(sessionID: sessionID, id: requestID, method: method ?? "")
                return
            }
            let newName = params["newName"] as? String ?? ""
            let (uri, line, character) = lspTextPosition(params)
            let text = lspText(sessionID: sessionID, uri: uri)
            guard let word = lspWordAt(text: text, line: line, character: character) else {
                respondLsp(sessionID: sessionID, id: requestID, result: NSNull())
                return
            }
            var changes: [String: Any] = [:]
            let docs = lspWorkspaceDocs(sessionID: sessionID)
            for path in docs.keys.sorted() {
                guard let contents = docs[path] else { continue }
                let occurrences = lspOccurrences(of: word.word, in: contents)
                guard !occurrences.isEmpty else { continue }
                changes[RemoteURI.uri(forRemotePath: path)] = occurrences.map { occurrence in
                    [
                        "range": lspRangeDict(line: occurrence.line,
                                              start: occurrence.start, end: occurrence.end),
                        "newText": newName,
                    ]
                }
            }
            respondLsp(sessionID: sessionID, id: requestID, result: ["changes": changes])
        default:
            if let requestID = requestID {
                respondLsp(sessionID: sessionID, id: requestID, result: NSNull())
            }
        }
    }

    // MARK: Fake LSP navigation helpers

    private func lspCapabilityEnabled(_ key: String) -> Bool {
        guard let value = lspCapabilities[key] else { return false }
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return value is [String: Any]
    }

    private func lspPrepareRenameEnabled() -> Bool {
        guard let options = lspCapabilities["renameProvider"] as? [String: Any] else {
            return false
        }
        if let flag = options["prepareProvider"] as? Bool { return flag }
        if let number = options["prepareProvider"] as? NSNumber { return number.boolValue }
        return false
    }

    private func lspTextPosition(_ params: [String: Any]) -> (uri: String, line: Int, character: Int) {
        let uri = ((params["textDocument"] as? [String: Any])?["uri"] as? String) ?? ""
        let position = (params["position"] as? [String: Any]) ?? [:]
        let line = (position["line"] as? NSNumber)?.intValue ?? 0
        let character = (position["character"] as? NSNumber)?.intValue ?? 0
        return (uri, line, character)
    }

    private func lspText(sessionID: UInt64, uri: String) -> String {
        if let open = lspOpenDocs[sessionID]?[uri] { return open }
        if let path = RemoteURI.remotePath(forURI: uri), let contents = files[path] {
            return contents
        }
        return ""
    }

    private func lspWorkspaceDocs(sessionID: UInt64) -> [String: String] {
        var docs = files
        for (uri, text) in lspOpenDocs[sessionID] ?? [:] {
            if let path = RemoteURI.remotePath(forURI: uri) { docs[path] = text }
        }
        return docs
    }

    private func lspIsWordUnit(_ unit: UInt16) -> Bool {
        (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90)
            || (unit >= 97 && unit <= 122) || unit == 95 || unit == 36
    }

    private func lspWordAt(
        text: String, line: Int, character: Int
    ) -> (word: String, start: Int, end: Int)? {
        let lines = text.components(separatedBy: "\n")
        guard line >= 0, line < lines.count else { return nil }
        let units = Array(lines[line].utf16)
        guard !units.isEmpty, character >= 0 else { return nil }
        var index = min(character, units.count - 1)
        if !lspIsWordUnit(units[index]), index > 0, lspIsWordUnit(units[index - 1]) {
            index -= 1
        }
        guard lspIsWordUnit(units[index]) else { return nil }
        var start = index
        var end = index
        while start > 0, lspIsWordUnit(units[start - 1]) { start -= 1 }
        while end + 1 < units.count, lspIsWordUnit(units[end + 1]) { end += 1 }
        let word = String(decoding: units[start..<(end + 1)], as: UTF16.self)
        return (word, start, end + 1)
    }

    private func lspOccurrences(
        of word: String, in text: String
    ) -> [(line: Int, start: Int, end: Int)] {
        let target = Array(word.utf16)
        guard !target.isEmpty else { return [] }
        var result: [(line: Int, start: Int, end: Int)] = []
        for (lineNumber, line) in text.components(separatedBy: "\n").enumerated() {
            let units = Array(line.utf16)
            var index = 0
            while index + target.count <= units.count {
                if Array(units[index..<(index + target.count)]) == target {
                    let beforeOK = index == 0 || !lspIsWordUnit(units[index - 1])
                    let afterIndex = index + target.count
                    let afterOK = afterIndex == units.count || !lspIsWordUnit(units[afterIndex])
                    if beforeOK && afterOK {
                        result.append((lineNumber, index, afterIndex))
                        index = afterIndex
                        continue
                    }
                }
                index += 1
            }
        }
        return result
    }

    private func lspRangeDict(line: Int, start: Int, end: Int) -> [String: Any] {
        [
            "start": ["line": line, "character": start],
            "end": ["line": line, "character": end],
        ]
    }

    private func lspLocation(
        path: String, line: Int, start: Int, end: Int
    ) -> [String: Any] {
        [
            "uri": RemoteURI.uri(forRemotePath: path),
            "range": lspRangeDict(line: line, start: start, end: end),
        ]
    }

    private func lspDeclaration(
        for params: [String: Any], sessionID: UInt64
    ) -> [String: Any]? {
        let (uri, line, character) = lspTextPosition(params)
        let text = lspText(sessionID: sessionID, uri: uri)
        guard let word = lspWordAt(text: text, line: line, character: character) else {
            return nil
        }
        let docs = lspWorkspaceDocs(sessionID: sessionID)
        for path in docs.keys.sorted() {
            guard let contents = docs[path] else { continue }
            let lines = contents.components(separatedBy: "\n")
            for (lineIndex, textLine) in lines.enumerated() {
                let declarations = [
                    "class \(word.word)", "int \(word.word)",
                    "void \(word.word)", "def \(word.word)",
                    "fn \(word.word)", "func \(word.word)",
                ]
                for declaration in declarations {
                    guard let range = textLine.range(of: declaration) else { continue }
                    let prefixLength = declaration.dropLast(word.word.count).utf16.count
                    let start = textLine.utf16.distance(from: textLine.startIndex, to: range.lowerBound)
                        + prefixLength
                    return lspLocation(path: path, line: lineIndex,
                                       start: start, end: start + word.word.utf16.count)
                }
            }
        }
        return nil
    }

    private func respondLspMethodNotFound(sessionID: UInt64, id: Any?, method: String) {
        guard let id else { return }
        sendLsp(sessionID: sessionID, message: [
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": -32601, "message": "method not found: \(method)"],
        ])
    }

    private func publishDiagnostics(sessionID: UInt64, uri: String, text: String) {
        var diagnostics: [[String: Any]] = []
        for (index, line) in text.components(separatedBy: "\n").enumerated() where line.contains("TODO") {
            diagnostics.append([
                "range": [
                    "start": ["line": index, "character": 0],
                    "end": ["line": index, "character": 4],
                ],
                "severity": 2,
                "message": "TODO needs attention",
                "source": "fake",
            ])
        }
        sendLsp(sessionID: sessionID, message: [
            "jsonrpc": "2.0",
            "method": "textDocument/publishDiagnostics",
            "params": ["uri": uri, "diagnostics": diagnostics],
        ])
    }

    private func respondLsp(sessionID: UInt64, id: Any?, result: Any) {
        guard let id else { return }
        sendLsp(sessionID: sessionID, message: ["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func sendLsp(sessionID: UInt64, message: [String: Any]) {
        guard let body = try? JSONSerialization.data(withJSONObject: message) else { return }
        var frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        frame.append(body)
        send(["type": "lsp_data", "id": sessionID,
              "data": String(data: frame, encoding: .utf8) ?? ""])
    }

    // MARK: Helpers

    private func notifyWatchers(path: String, created: Bool) {
        for watcher in watchers {
            let matches = path == watcher.path
                || (watcher.recursive && path.hasPrefix(watcher.path + "/"))
            guard matches else { continue }
            send(["type": "fs_watch_event", "id": watcher.id,
                  "event": ["type": created ? "created" : "modified", "path": path]])
        }
    }

    private func isInside(_ path: String) -> Bool { isInside(path, root: root) }

    private func isInside(_ path: String, root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    private func entry(name: String, path: String, kind: String, size: Int?) -> [String: Any] {
        var entry: [String: Any] = ["name": name, "path": path, "kind": kind,
                                    "modified_unix_secs": 1700000000]
        if let size { entry["size"] = size }
        return entry
    }

    private func parent(of path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    private func base(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    private func globMatches(_ glob: String, path: String) -> Bool {
        // Minimal glob: `*` any run (incl. separators), `?` one char.
        var pattern = "^"
        for character in glob {
            switch character {
            case "*": pattern += ".*"
            case "?": pattern += "."
            default: pattern += NSRegularExpression.escapedPattern(for: String(character))
            }
        }
        pattern += "$"
        return (try? NSRegularExpression(pattern: pattern))?.firstMatch(
            in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }

    private func sendError(id: UInt64, code: String, message: String) {
        send(["type": "error", "id": id, "code": code, "message": message])
    }

    private func send(_ object: [String: Any]) {
        onData?(RemoteProtoFrame.encode(json: object))
    }
}

/// Channel whose peer is gone before the handshake: `onClose`
/// fires as soon as a handler is installed, like a refused TCP
/// connect surfacing to a consumer that attached just in time.
final class ImmediateCloseChannel: RemoteFrameChannel {
    private var pendingReason: String?

    var onData: ((Data) -> Void)?
    var onClose: ((String?) -> Void)? {
        didSet {
            if let reason = pendingReason {
                pendingReason = nil
                onClose?(reason)
            }
        }
    }

    init(reason: String = "connection refused (fake)") {
        pendingReason = reason
    }

    func sendFrame(_ frame: Data) {}
    func close() {}
}

// MARK: - Client tests

final class RemoteDaemonClientTests: XCTestCase {
    private let root = "/remote/ws"

    private func makeConnectedClient() async throws -> (RemoteDaemonClient, ScriptedDaemonChannel) {
        let fake = ScriptedDaemonChannel(
            root: root,
            files: [
                "/remote/ws/Day01.java": "class Day01 {\n  // TODO parse input\n}\n",
                "/remote/ws/lib/Util.java": "final class Util {}\n// TODO helper\n",
                "/remote/ws/.hidden": "secret\n",
            ],
            dirs: ["/remote/ws", "/remote/ws/lib"])
        let client = RemoteDaemonClient()
        try await client.connect(channel: fake)
        return (client, fake)
    }

    func testHandshakeNegotiatesIntersection() async throws {
        let (client, _) = try await makeConnectedClient()
        let daemonVersion = await client.daemonVersion
        let caps = await client.negotiatedCapabilities
        XCTAssertEqual(daemonVersion, "0.9.9-fake")
        // Fake advertises exec/pty; the workspace client asks for
        // pty (issue #192) but still never asks for exec.
        XCTAssertEqual(caps?.exec, false)
        XCTAssertEqual(caps?.pty, true)
        XCTAssertEqual(caps?.fsRead, true)
        XCTAssertEqual(caps?.lsp, true)
        // The workspace client requests protocol-v2 fs_mutate (#57);
        // the fake negotiates the intersection, like the real daemon.
        XCTAssertEqual(caps?.fsMutate, true)
        await client.disconnect()
    }

    func testListReadWriteStatRoundTrip() async throws {
        let (client, fake) = try await makeConnectedClient()
        let entries = try await withTimeout(5) { try await client.listDirectory(path: self.root) }
        XCTAssertEqual(Set(entries.map(\.name)), ["Day01.java", "lib", ".hidden"])
        let read = try await withTimeout(5) { try await client.readFile(path: "/remote/ws/Day01.java") }
        XCTAssertTrue(read.data.contains("class Day01"))
        XCTAssertTrue(read.eof)
        let stat = try await withTimeout(5) { try await client.stat(path: "/remote/ws/Day01.java") }
        XCTAssertEqual(stat.kind, .file)
        XCTAssertGreaterThan(stat.size ?? 0, 0)
        try await withTimeout(5) { try await client.writeFile(path: "/remote/ws/Day02.java", data: "class Day02 {}\n") }
        XCTAssertEqual(fake.fileContents("/remote/ws/Day02.java"), "class Day02 {}\n")
        let reread = try await withTimeout(5) { try await client.readFile(path: "/remote/ws/Day02.java") }
        XCTAssertEqual(reread.data, "class Day02 {}\n")
        await client.disconnect()
    }

    func testOutsideRootAndMissingPathsError() async throws {
        let (client, _) = try await makeConnectedClient()
        do {
            _ = try await withTimeout(5) { try await client.readFile(path: "/etc/passwd") }
            XCTFail("expected forbidden error")
        } catch let error as RemoteClientError {
            XCTAssertEqual(error, .daemon(code: .forbidden, message: "outside root"))
        }
        do {
            _ = try await withTimeout(5) { try await client.readFile(path: "/remote/ws/Missing.java") }
            XCTFail("expected not_found error")
        } catch let error as RemoteClientError {
            guard case .daemon(let code, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(code, .notFound)
        }
        await client.disconnect()
    }

    func testCapabilityGatingBlocksUnnegotiatedFeatures() async throws {
        let fake = ScriptedDaemonChannel(root: root,
                                     files: ["/remote/ws/a.txt": "hi\n"], dirs: [root])
        let client = RemoteDaemonClient()
        try await client.connect(
            channel: fake,
            capabilities: RemoteCapabilities(fsRead: true))
        do {
            try await client.writeFile(path: "/remote/ws/a.txt", data: "x")
            XCTFail("expected capability error")
        } catch let error as RemoteClientError {
            XCTAssertEqual(error, .capabilityNotNegotiated(.fsWrite))
        }
        do {
            _ = try await client.search(root: root, pattern: "hi", regex: false,
                                        caseSensitive: false)
            XCTFail("expected capability error")
        } catch let error as RemoteClientError {
            XCTAssertEqual(error, .capabilityNotNegotiated(.search))
        }
        await client.disconnect()
    }

    /// Issue #192: open → echo → resize → close over the genuine
    /// frame path against the fake daemon. Proves the app client
    /// sends pty frames with the right ids and delivers output/exit.
    func testPtyOpenEchoResizeCloseJourney() async throws {
        let fake = ScriptedDaemonChannel(root: root, files: [:], dirs: [root])
        let client = RemoteDaemonClient()
        try await client.connect(channel: fake)
        let opened = try await withTimeout(5) {
            try await client.openPty(cwd: self.root, cols: 80, rows: 24)
        }
        XCTAssertEqual(
            fake.ptySessionSize(opened.id), RecordedPtyResize(cols: 80, rows: 24))

        let lock = NSLock()
        var events: [RemotePtyEvent] = []
        let finished = expectation(description: "pty stream finished")
        let consumer = Task {
            do {
                for try await event in opened.events {
                    lock.lock()
                    events.append(event)
                    lock.unlock()
                }
            } catch {
                // Errors are asserted through collected events below.
            }
            finished.fulfill()
        }

        try await withTimeout(5) {
            try await client.sendPtyInput(id: opened.id, data: "echo hi\r")
        }
        try await withTimeout(5) {
            try await client.resizePty(id: opened.id, cols: 120, rows: 40)
        }
        let resized = await waitForCondition {
            fake.ptyResizesReceived() == [RecordedPtyResize(cols: 120, rows: 40)]
        }
        XCTAssertTrue(resized, "daemon never received pty_resize 120x40")
        try await withTimeout(5) {
            try await client.closePty(id: opened.id)
        }
        await fulfillment(of: [finished], timeout: 5)
        _ = await consumer.value

        lock.lock()
        let collected = events
        lock.unlock()
        XCTAssertEqual(collected, [
            .output("echo hi\r"),
            .exited(code: 0),
        ])
        XCTAssertEqual(fake.ptyInputsReceived(), ["echo hi\r"])
        XCTAssertEqual(fake.ptyClosesReceived(), 1)
        await client.disconnect()
    }

    /// An older daemon that does not advertise `pty`: the client
    /// refuses locally with the capability error (the pane renders
    /// the "host daemon too old" state) and sends no pty frames.
    func testPtyCapabilityNotNegotiatedOnOldDaemon() async throws {
        let fake = ScriptedDaemonChannel(
            root: root, files: [:], dirs: [root], supportsPty: false)
        let client = RemoteDaemonClient()
        try await client.connect(channel: fake)
        let caps = await client.negotiatedCapabilities
        XCTAssertEqual(caps?.pty, false)
        do {
            _ = try await withTimeout(5) {
                try await client.openPty(cwd: self.root, cols: 80, rows: 24)
            }
            XCTFail("expected capability error")
        } catch let error as RemoteClientError {
            XCTAssertEqual(error, .capabilityNotNegotiated(.pty))
        }
        XCTAssertTrue(fake.ptyInputsReceived().isEmpty)
        await client.disconnect()
    }

    private func waitForCondition(
        timeout: TimeInterval = 5, _ condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    func testSearchStreamsHits() async throws {
        let (client, _) = try await makeConnectedClient()
        let stream = try await client.search(
            root: root, pattern: "TODO", regex: false, caseSensitive: true)
        var hits: [RemoteSearchHit] = []
        for try await hit in stream { hits.append(hit) }
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(Set(hits.map(\.path)),
                       ["/remote/ws/Day01.java", "/remote/ws/lib/Util.java"])
        let day01 = hits.first { $0.path.hasSuffix("Day01.java") }
        XCTAssertEqual(day01?.line, 2)
        await client.disconnect()
    }

    /// Regression (#98): the daemon delivers both search_result frames
    /// and the terminal exit in one synchronous burst on the channel
    /// thread. Frame handling must stay strictly FIFO through a single
    /// serial drain — scheduling fetches in reverse order must not let
    /// `exit` finish the stream before the hits are routed.
    func testSearchBurstDeliversHitsBeforeExitDespiteReorderedScheduling() async throws {
        let scheduler = ManualFrameScheduler()
        let channel = SynchronousSearchChannel()
        let client = RemoteDaemonClient(frameScheduler: scheduler.schedule)
        let connectTask = Task { try await client.connect(channel: channel) }
        await scheduler.waitForPending(atLeast: 1)
        await scheduler.runAllInReverse()
        try await withTimeout { try await connectTask.value }

        let stream = try await withTimeout {
            try await client.search(root: self.root, pattern: "TODO",
                                    regex: false, caseSensitive: true)
        }
        // The whole burst is queued behind one serial drain, not one
        // independently schedulable task per frame.
        XCTAssertEqual(scheduler.pendingCount, 1)
        await scheduler.runAllInReverse()

        var hits: [RemoteSearchHit] = []
        for try await hit in stream { hits.append(hit) }
        XCTAssertEqual(hits.map(\.path),
                       ["/remote/ws/Day01.java", "/remote/ws/lib/Util.java"])
        await client.disconnect()
    }

    /// Regression (#98) at the pump seam: when the consumer suspends
    /// inside the first event, later events wait rather than racing
    /// ahead, and draining resumes in arrival order.
    func testEventPumpSerializesWhileHandlerSuspends() async {
        let firstStarted = expectation(description: "first event started")
        let allDelivered = expectation(description: "all events delivered")
        let box = EventPumpTestBox()
        let pump = RemoteChannelEventPump { event in
            let name: String
            switch event {
            case .data(let data): name = String(decoding: data, as: UTF8.self)
            case .closed: name = "closed"
            }
            box.append(name)
            if name == "first" {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    box.setResume(continuation)
                    firstStarted.fulfill()
                }
            }
            if name == "third" { allDelivered.fulfill() }
        }
        pump.enqueue(.data(Data("first".utf8)))
        pump.enqueue(.data(Data("second".utf8)))
        pump.enqueue(.data(Data("third".utf8)))
        await fulfillment(of: [firstStarted], timeout: 2)
        // The handler is suspended on the first event: nothing else may run.
        XCTAssertEqual(box.snapshot, ["first"])
        box.takeResume()?.resume()
        await fulfillment(of: [allDelivered], timeout: 2)
        XCTAssertEqual(box.snapshot, ["first", "second", "third"])
        pump.finish()
    }

    /// Teardown (#98): `finish` drops queued events and ignores later
    /// ones, so a torn-down session's channel callbacks cannot leak
    /// into a newer session or keep the pump draining.
    func testEventPumpFinishDropsQueuedAndIgnoresLateEvents() async {
        let scheduler = ManualFrameScheduler()
        let box = EventPumpTestBox()
        let pump = RemoteChannelEventPump(scheduler: scheduler.schedule) { event in
            switch event {
            case .data(let data): box.append(String(decoding: data, as: UTF8.self))
            case .closed: box.append("closed")
            }
        }
        pump.enqueue(.data(Data("first".utf8)))
        pump.enqueue(.data(Data("second".utf8)))
        pump.enqueue(.closed("bye"))
        XCTAssertEqual(scheduler.pendingCount, 1)
        pump.finish()
        await scheduler.runAllInReverse()
        XCTAssertEqual(box.snapshot, [])

        pump.enqueue(.data(Data("late".utf8)))
        XCTAssertEqual(scheduler.pendingCount, 0)
        await scheduler.runAllInReverse()
        XCTAssertEqual(box.snapshot, [])
    }

    /// Regression (#98): a channel close emitted in the same burst as
    /// the search results stays ordered behind them — the terminal
    /// close must not finish the stream before both hits are routed.
    func testSearchBurstDeliversHitsBeforeCloseDespiteReorderedScheduling() async throws {
        let scheduler = ManualFrameScheduler()
        let channel = SynchronousSearchChannel()
        channel.terminateWithClose = true
        let client = RemoteDaemonClient(frameScheduler: scheduler.schedule)
        let connectTask = Task { try await client.connect(channel: channel) }
        await scheduler.waitForPending(atLeast: 1)
        await scheduler.runAllInReverse()
        try await withTimeout { try await connectTask.value }

        let stream = try await withTimeout {
            try await client.search(root: self.root, pattern: "TODO",
                                    regex: false, caseSensitive: true)
        }
        XCTAssertEqual(scheduler.pendingCount, 1)
        await scheduler.runAllInReverse()

        var hits: [RemoteSearchHit] = []
        do {
            for try await hit in stream { hits.append(hit) }
            XCTFail("stream should end with the closed error, not cleanly")
        } catch let error as RemoteClientError {
            guard case .closed = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(hits.map(\.path),
                       ["/remote/ws/Day01.java", "/remote/ws/lib/Util.java"])
        await client.disconnect()
    }

    func testWatchDeliversExternalChange() async throws {
        let (client, fake) = try await makeConnectedClient()
        let stream = try await client.watch(path: root, recursive: true)
        let task = Task { () -> RemoteWatchEvent? in
            for try await event in stream { return event }
            return nil
        }
        // Wait until the subscription lands on the fake daemon.
        let subscribed = await waitUntil(timeout: 3) { fake.watcherCount() == 1 }
        XCTAssertTrue(subscribed, "watch subscription never reached the daemon")
        fake.simulateExternalWrite(path: "/remote/ws/Day01.java", text: "changed\n")
        let event = try await withTimeout { try await task.value }
        XCTAssertEqual(event, .modified(path: "/remote/ws/Day01.java"))
        await client.disconnect()
    }

    func testDisconnectFailsPendingCall() async throws {
        let (client, _) = try await makeConnectedClient()
        await client.disconnect()
        do {
            _ = try await client.listDirectory(path: self.root)
            XCTFail("expected notConnected")
        } catch let error as RemoteClientError {
            XCTAssertEqual(error, .notConnected)
        }
    }
}

/// Lock-guarded event/continuation capture for the pump ordering test.
final class EventPumpTestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    private var resume: CheckedContinuation<Void, Never>?

    func append(_ event: String) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    var snapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    func setResume(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        resume = continuation
        lock.unlock()
    }

    func takeResume() -> CheckedContinuation<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return resume
    }
}

/// Scheduler seam for deterministic frame-delivery ordering tests:
/// stores each scheduled drain instead of running it, and can run all
/// pending drains in reverse order (simulating worst-case scheduling).
final class ManualFrameScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [@Sendable () async -> Void] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    func schedule(_ operation: @escaping @Sendable () async -> Void) {
        lock.lock()
        pending.append(operation)
        let toResume = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in toResume { waiter.resume() }
    }

    func waitForPending(atLeast count: Int) async {
        while pendingCount < count {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if pending.count >= count {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }
    }

    func runAllInReverse() async {
        while true {
            lock.lock()
            let operations = pending
            pending.removeAll()
            lock.unlock()
            if operations.isEmpty { return }
            for operation in operations.reversed() {
                await operation()
            }
        }
    }
}

/// Synchronous protocol-v1 responder for the ordering regression test:
/// answers Hello with Pong and a Search request with two search_result
/// frames followed by exit, all inside `sendFrame` (no queue hop), so
/// the ordering comes solely from the client's delivery path.
final class SynchronousSearchChannel: RemoteFrameChannel {
    var onData: ((Data) -> Void)?
    var onClose: ((String?) -> Void)?
    /// When true, the search burst ends with a channel close instead
    /// of an `exit` frame (close-ordered-behind-data regression).
    var terminateWithClose = false

    func sendFrame(_ frame: Data) {
        guard let json = RemoteProtoFrame.decodeJSON(frame),
              let type = json["type"] as? String else { return }
        let id = (json["id"] as? NSNumber)?.uint64Value ?? 0
        func send(_ object: [String: Any]) {
            onData?(RemoteProtoFrame.encode(json: object))
        }
        switch type {
        case "hello":
            let proto = (json["protocol"] as? NSNumber)?.intValue ?? 2
            let caps = json["capabilities"] as? [String: Any] ?? [:]
            func asked(_ key: String) -> Bool {
                (caps[key] as? NSNumber)?.boolValue ?? false
            }
            send(["type": "pong", "id": id, "protocol": proto,
                  "version": "0.9.9-sync",
                  "capabilities": [
                    "exec": asked("exec"), "pty": asked("pty"), "lsp": asked("lsp"),
                    "fs_read": asked("fs_read"), "fs_write": asked("fs_write"),
                    "fs_watch": asked("fs_watch"), "search": asked("search"),
                    "fs_mutate": asked("fs_mutate"),
                    "dap": asked("dap"),
                  ]])
        case "search":
            send(["type": "search_result", "id": id,
                  "hit": ["path": "/remote/ws/Day01.java", "line": 2,
                          "text": "  // TODO parse input", "column": 6]])
            send(["type": "search_result", "id": id,
                  "hit": ["path": "/remote/ws/lib/Util.java", "line": 2,
                          "text": "// TODO helper", "column": 4]])
            if terminateWithClose {
                onClose?(nil)
            } else {
                send(["type": "exit", "id": id, "code": 0])
            }
        default:
            break
        }
    }

    func close() {}
}

// MARK: - Session + LSP tests

@MainActor
final class RemoteWorkspaceSessionTests: XCTestCase {
    private let root = "/remote/ws"
    private var host: RemoteHost!

    override func setUp() {
        super.setUp()
        host = RemoteHost(name: "AoC Mac", host: "macbook.local", username: "will",
                          roots: ["/remote/ws"])
    }

    private func makeSession(
        files: [String: String],
        lspCapabilities: [String: Any]? = nil
    ) -> (RemoteWorkspaceSession, ScriptedDaemonChannel) {
        let fake = ScriptedDaemonChannel(root: root, files: files,
                                     dirs: [root, "/remote/ws/lib"],
                                     lspCapabilities: lspCapabilities)
        let session = RemoteWorkspaceSession()
        return (session, fake)
    }

    private func connectSession(_ session: RemoteWorkspaceSession,
                                fake: ScriptedDaemonChannel) async {
        // The factory ignores host/port and hands back the test's
        // fake daemon channel.
        await session.connect(host: host) { _, _ in fake }
    }

    func testIsPathInsideRootsTable() {
        XCTAssertTrue(RemoteWorkspaceSession.isPath("/remote/ws", insideRoots: ["/remote/ws"]))
        XCTAssertTrue(RemoteWorkspaceSession.isPath("/remote/ws/Day01.java", insideRoots: ["/remote/ws"]))
        XCTAssertFalse(RemoteWorkspaceSession.isPath("/remote/ws2/Day.java", insideRoots: ["/remote/ws"]))
        XCTAssertFalse(RemoteWorkspaceSession.isPath("/etc/passwd", insideRoots: ["/remote/ws"]))
        XCTAssertTrue(RemoteWorkspaceSession.isPath("/Users/willy/code/Day.java", insideRoots: ["~/code"]))
        XCTAssertFalse(RemoteWorkspaceSession.isPath("/Users/willy/other/Day.java", insideRoots: ["~/code"]))
        XCTAssertTrue(RemoteWorkspaceSession.isPath("/anything/at/all", insideRoots: []))
    }

    func testSessionOpenBrowseEditSaveSearch() async throws {
        let (session, fake) = makeSession(files: [
            "/remote/ws/Day01.java": "class Day01 {\n  // TODO parse input\n}\n",
            "/remote/ws/lib/Util.java": "final class Util {}\n",
        ])
        await connectSession(session, fake: fake)
        XCTAssertEqual(session.connectionState, .connected(hostName: "AoC Mac"))

        await session.openFolder(at: root)
        XCTAssertEqual(session.openWorkspace?.rootPath, root)
        let top = session.entries(for: root)
        XCTAssertEqual(top.first?.name, "lib") // folders first
        XCTAssertEqual(top.map(\.name), ["lib", "Day01.java"])

        await session.loadDirectory("/remote/ws/lib")
        XCTAssertEqual(session.entries(for: "/remote/ws/lib").map(\.name), ["Util.java"])

        let text = try await session.readText(at: "/remote/ws/Day01.java")
        XCTAssertTrue(text.contains("TODO"))
        try await session.writeText(text + "// done\n", at: "/remote/ws/Day01.java")
        XCTAssertTrue(fake.fileContents("/remote/ws/Day01.java")?.hasSuffix("// done\n") == true)

        let hits = await session.search(pattern: "TODO", regex: false, caseSensitive: true)
        XCTAssertEqual(hits.map(\.path), ["/remote/ws/Day01.java"])

        session.disconnect()
        XCTAssertEqual(session.connectionState, .disconnected)
        XCTAssertNil(session.openWorkspace)
    }

    func testOpenFolderOutsideRootsIsRejectedLocally() async {
        let (session, fake) = makeSession(files: [:])
        await connectSession(session, fake: fake)
        await session.openFolder(at: "/elsewhere")
        XCTAssertNil(session.openWorkspace)
        XCTAssertTrue(session.errorMessage?.contains("outside") == true, "\(session.errorMessage ?? "")")
        session.disconnect()
    }

    func testWatchRefreshesListingsAndNotifies() async throws {
        let (session, fake) = makeSession(files: [
            "/remote/ws/Day01.java": "class Day01 {}\n",
        ])
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        var changed: [String] = []
        session.onRemoteFileChanged = { changed.append($0) }

        // Wait for the watch subscription to land, then mutate externally.
        let subscribed = await waitUntil(timeout: 3) { fake.watcherCount() >= 1 }
        XCTAssertTrue(subscribed, "watch subscription never reached the daemon")
        // External creation: listing refreshes and the hook fires.
        fake.simulateExternalWrite(path: "/remote/ws/Day02.java", text: "class Day02 {}\n")
        let refreshed = await waitUntil {
            session.entries(for: self.root).contains { $0.name == "Day02.java" }
        }
        XCTAssertTrue(refreshed)
        XCTAssertTrue(changed.contains("/remote/ws/Day02.java"))
        session.disconnect()
    }

    func testRemoteTaskDiscoveryReadsHostTasksFile() async throws {
        let tasksJSON = #"""
        {"version":1,"tasks":[
          {"label":"Host task","command":"echo","args":["hi"],"group":"run"}
        ]}
        """#
        let fake = ScriptedDaemonChannel(
            root: root,
            files: ["/remote/ws/.kestrel/tasks.json": tasksJSON],
            dirs: [root, "/remote/ws/.kestrel"])
        let session = RemoteWorkspaceSession()
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let discovered = await session.discoverTasks()
        XCTAssertNil(discovered.error)
        XCTAssertEqual(discovered.tasks.map(\.label), ["Host task"])
        XCTAssertEqual(discovered.tasks.first?.command, "echo")
        XCTAssertEqual(discovered.tasks.first?.group, .run)
        session.disconnect()
    }

    func testRemoteTaskDiscoveryFallsBackToHostProjectMarkers() async {
        let fake = ScriptedDaemonChannel(
            root: root,
            files: [
                "/remote/ws/gradlew": "#!/bin/sh\n",
                "/remote/ws/build.gradle.kts": "",
                "/remote/ws/src/main/java/Day01.java": "class Day01 {}\n",
            ],
            dirs: [root, "/remote/ws/src", "/remote/ws/src/main/java"])
        let session = RemoteWorkspaceSession()
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let discovered = await session.discoverTasks()
        XCTAssertNil(discovered.error)
        XCTAssertEqual(discovered.tasks.map(\.label),
                       defaultTasks(for: .gradle).map(\.label))
        session.disconnect()
    }

    func testRemoteTaskDiscoveryReportsInvalidTasksFile() async {
        let fake = ScriptedDaemonChannel(
            root: root,
            files: ["/remote/ws/.kestrel/tasks.json": "{ not valid json"],
            dirs: [root, "/remote/ws/.kestrel"])
        let session = RemoteWorkspaceSession()
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let discovered = await session.discoverTasks()
        XCTAssertNotNil(discovered.error)
        XCTAssertTrue(discovered.tasks.isEmpty)
        session.disconnect()
    }

    func testRemoteRunPlanForGradleDayProbesHostMarkers() async throws {
        let fake = ScriptedDaemonChannel(
            root: root,
            files: [
                "/remote/ws/gradlew": "#!/bin/sh\n",
                "/remote/ws/build.gradle.kts": "",
                "/remote/ws/src/main/java/Day07.java": "class Day07 {}\n",
                "/remote/ws/inputs/day07.txt": "puzzle input\n",
            ],
            dirs: [root, "/remote/ws/src", "/remote/ws/src/main/java",
                   "/remote/ws/inputs"])
        let session = RemoteWorkspaceSession()
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let result = await session.resolveRunPlan(
            forFile: "/remote/ws/src/main/java/Day07.java", line: 2)
        let planned = try XCTUnwrap(result)
        XCTAssertEqual(planned.root, root)
        XCTAssertEqual(planned.file, "/remote/ws/src/main/java/Day07.java")
        XCTAssertNil(planned.plan.compile)
        XCTAssertEqual(planned.plan.run.label, "Gradle: Run day7")
        XCTAssertEqual(planned.plan.run.program, "./gradlew")
        XCTAssertEqual(planned.plan.run.args, ["run", "-Pday=7"])
        XCTAssertEqual(planned.plan.run.cwd, root)
        XCTAssertNil(planned.plan.run.stdinFile)

        let steps = expandedTasks(
            for: planned.plan, root: planned.root, file: planned.file,
            readStdinFile: { _ in nil })
        XCTAssertEqual(steps.map(\.command), ["./gradlew"])
        XCTAssertEqual(steps.first?.args, ["run", "-Pday=7"])
        XCTAssertNil(steps.first?.cwd)
        session.disconnect()
    }

    func testRemoteRunPlanSingleFileReadsPuzzleInputFromHost() async throws {
        let fake = ScriptedDaemonChannel(
            root: root,
            files: [
                "/remote/ws/Day03.py": "print(input())\n",
                "/remote/ws/inputs/day03.txt": "7 8\n",
            ],
            dirs: [root, "/remote/ws/inputs"])
        let session = RemoteWorkspaceSession()
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let result = await session.resolveRunPlan(
            forFile: "/remote/ws/Day03.py", line: 1)
        let planned = try XCTUnwrap(result)
        XCTAssertEqual(planned.plan.run.program, "python3")
        XCTAssertEqual(planned.plan.run.stdinFile, "/remote/ws/inputs/day03.txt")
        let input = await session.readTextForRunPlan("/remote/ws/inputs/day03.txt")
        XCTAssertEqual(input, "7 8\n")

        let steps = expandedTasks(
            for: planned.plan, root: planned.root, file: planned.file,
            readStdinFile: { path in
                path == planned.plan.run.stdinFile ? input : nil
            })
        XCTAssertEqual(steps.first?.command, "python3")
        XCTAssertEqual(steps.first?.args, ["-u", "Day03.py"])
        XCTAssertEqual(steps.first?.stdin, "7 8\n")
        XCTAssertNil(steps.first?.cwd)
        session.disconnect()
    }

    func testRemoteResolveProblemPathUsesHostTree() async {
        let fake = ScriptedDaemonChannel(
            root: root,
            files: [
                "/remote/ws/src/main/java/Day01.java": "class Day01 {}\n",
                "/remote/ws/scratch/Day01.java": "class Copy {}\n",
                "/remote/ws/notes.txt": "notes\n",
            ],
            dirs: [root, "/remote/ws/src", "/remote/ws/src/main",
                   "/remote/ws/src/main/java", "/remote/ws/scratch"])
        let session = RemoteWorkspaceSession()
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let byBase = await session.resolveProblemPath("Day01.java")
        XCTAssertEqual(byBase, "/remote/ws/src/main/java/Day01.java")
        let relative = await session.resolveProblemPath("scratch/Day01.java")
        XCTAssertEqual(relative, "/remote/ws/scratch/Day01.java")
        let absolute = await session.resolveProblemPath("/remote/ws/notes.txt")
        XCTAssertEqual(absolute, "/remote/ws/notes.txt")
        let missing = await session.resolveProblemPath("Missing.java")
        XCTAssertNil(missing)
        // Resolution stays on the host, never creating local files.
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/remote/ws/notes.txt"))
        session.disconnect()
    }

    func testLspSessionDiagnosticsAndCompletions() async throws {
        let (session, fake) = makeSession(files: [
            "/remote/ws/Day01.java": "class Day01 {\n  // TODO parse input\n}\n",
        ])
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let spawned = await session.ensureLsp(forFileAt: "/remote/ws/Day01.java")
        let lsp = try XCTUnwrap(spawned)
        let ready = await waitUntil { lsp.isReady }
        XCTAssertTrue(ready, "LSP never became ready: \(lsp.failureMessage ?? "")")
        XCTAssertEqual(lsp.serverName, "FakeLS")

        let text = try await session.readText(at: "/remote/ws/Day01.java")
        try await lsp.didOpen(path: "/remote/ws/Day01.java", text: text)
        let diagnosed = await waitUntil {
            !lsp.diagnostics(forPath: "/remote/ws/Day01.java").isEmpty
        }
        XCTAssertTrue(diagnosed)
        let diagnostic = try XCTUnwrap(lsp.diagnostics(forPath: "/remote/ws/Day01.java").first)
        XCTAssertEqual(diagnostic.severity, 2)
        XCTAssertEqual(diagnostic.line, 2)
        XCTAssertEqual(diagnostic.column, 1)
        XCTAssertEqual(diagnostic.message, "TODO needs attention")

        let items = try await withTimeout {
            try await lsp.completion(path: "/remote/ws/Day01.java", line: 1, character: 2)
        }
        XCTAssertEqual(items.map(\.label), ["print", "TODO"])
        XCTAssertEqual(items.first?.insertionText, "print(value)")

        await lsp.stop()
        session.disconnect()
    }

    func testEnsureLspSkipsUnknownFileTypes() async {
        let (session, fake) = makeSession(files: ["/remote/ws/input.txt": "1\n2\n"])
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)
        let lsp = await session.ensureLsp(forFileAt: "/remote/ws/input.txt")
        XCTAssertNil(lsp)
        session.disconnect()
    }

    // MARK: - Remote LSP navigation (issue #193)

    private func navigationFiles() -> [String: String] {
        [
            "/remote/ws/lib/Day01.java":
                "class Day01 {\n  Util u;\n  void run() { Util.helper(); }\n}\n",
            "/remote/ws/lib/Util.java":
                "final class Util {\n  static int helper() { return 1; }\n}\n",
        ]
    }

    func testRemoteLspNavigationHoverDefinitionTypeAndReferences() async throws {
        let (session, fake) = makeSession(files: navigationFiles())
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let model = EditorWindowModel(memoryWatchdog: MemoryWatchdog())
        let opened = await session.openRemoteFile(
            at: "/remote/ws/lib/Day01.java", into: model)
        XCTAssertTrue(opened)
        XCTAssertEqual(model.selectedDocument?.path, "/remote/ws/lib/Day01.java")
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/remote/ws/lib/Day01.java"))
        let lsp = try XCTUnwrap(session.lspSession)
        let ready = await waitUntil { lsp.isReady }
        XCTAssertTrue(ready, "LSP never became ready: \(lsp.failureMessage ?? "")")

        XCTAssertTrue(lsp.supports(.hover))
        XCTAssertTrue(lsp.supports(.definition))
        XCTAssertTrue(lsp.supports(.typeDefinition))
        XCTAssertTrue(lsp.supports(.references))
        XCTAssertTrue(lsp.supports(.rename))
        XCTAssertTrue(lsp.supportsPrepareRename)

        // Cursor on `Util` in line 2 ("  Util u;"), 1-based column 3.
        let hover = try await withTimeout {
            try await session.hover(
                atPath: "/remote/ws/lib/Day01.java", line: 2, column: 3)
        }
        let hoverInfo = try XCTUnwrap(hover)
        XCTAssertTrue(hoverInfo.markdown.contains("**Util**"))
        XCTAssertTrue(hoverInfo.markdown.contains("Docs for Util."))
        XCTAssertEqual(hoverInfo.range?.startLine, 2)

        let definitions = try await withTimeout {
            try await session.definition(
                atPath: "/remote/ws/lib/Day01.java", line: 2, column: 3)
        }
        let definition = try XCTUnwrap(definitions.first)
        XCTAssertEqual(definitions.count, 1)
        XCTAssertEqual(definition.path, "/remote/ws/lib/Util.java")
        XCTAssertEqual(definition.line, 1)
        XCTAssertEqual(definition.column, 13)

        // Landing opens the host file through RemoteWorkspaceSession —
        // no local file is created at the host path.
        let landed = await session.openRemoteFile(at: definition.path, into: model)
        XCTAssertTrue(landed)
        XCTAssertEqual(model.selectedDocument?.path, "/remote/ws/lib/Util.java")
        XCTAssertEqual(model.selectedDocument?.text, navigationFiles()[definition.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/remote/ws/lib/Util.java"))

        let typeDefinitions = try await withTimeout {
            try await session.typeDefinition(
                atPath: "/remote/ws/lib/Day01.java", line: 2, column: 3)
        }
        let typeDefinition = try XCTUnwrap(typeDefinitions.first)
        XCTAssertEqual(typeDefinition.path, "/remote/ws/lib/Util.java")
        XCTAssertEqual(typeDefinition.line, 1)
        XCTAssertEqual(typeDefinition.column, 13)

        let references = try await withTimeout {
            try await session.references(
                atPath: "/remote/ws/lib/Day01.java", line: 2, column: 3)
        }
        XCTAssertEqual(references.count, 3)
        XCTAssertEqual(Set(references.map(\.path)),
                       ["/remote/ws/lib/Day01.java", "/remote/ws/lib/Util.java"])
        XCTAssertTrue(references.allSatisfy {
            $0.preview?.contains("Util") == true
        })
        session.disconnect()
    }

    func testRemoteLspRenameAppliesWorkspaceEditAcrossHostFiles() async throws {
        let (session, fake) = makeSession(files: navigationFiles())
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let model = EditorWindowModel(memoryWatchdog: MemoryWatchdog())
        let openedDay = await session.openRemoteFile(
            at: "/remote/ws/lib/Day01.java", into: model)
        let openedUtil = await session.openRemoteFile(
            at: "/remote/ws/lib/Util.java", into: model)
        XCTAssertTrue(openedDay)
        XCTAssertTrue(openedUtil)
        let lsp = try XCTUnwrap(session.lspSession)
        let ready = await waitUntil { lsp.isReady }
        XCTAssertTrue(ready, "LSP never became ready: \(lsp.failureMessage ?? "")")

        let prepared = try await withTimeout {
            try await session.prepareRename(
                atPath: "/remote/ws/lib/Day01.java", line: 2, column: 3)
        }
        XCTAssertEqual(prepared?.placeholder, "Util")

        let maybeEdit = try await withTimeout {
            try await session.renameSymbol(
                atPath: "/remote/ws/lib/Day01.java", line: 2, column: 3,
                newName: "Helper")
        }
        let edit = try XCTUnwrap(maybeEdit)
        XCTAssertEqual(edit.fileCount, 2)
        XCTAssertEqual(edit.editCount, 3)

        let outcome = try await withTimeout {
            try await session.applyWorkspaceEdit(edit, updating: model)
        }
        XCTAssertEqual(outcome.changedPaths,
                       ["/remote/ws/lib/Day01.java", "/remote/ws/lib/Util.java"])
        XCTAssertEqual(outcome.editCount, 3)

        let expectedDay = "class Day01 {\n  Helper u;\n  void run() { Helper.helper(); }\n}\n"
        let expectedUtil = "final class Helper {\n  static int helper() { return 1; }\n}\n"
        XCTAssertEqual(fake.fileContents("/remote/ws/lib/Day01.java"), expectedDay)
        XCTAssertEqual(fake.fileContents("/remote/ws/lib/Util.java"), expectedUtil)
        XCTAssertEqual(model.document(forPath: "/remote/ws/lib/Day01.java")?.text, expectedDay)
        XCTAssertEqual(model.document(forPath: "/remote/ws/lib/Util.java")?.text, expectedUtil)
        XCTAssertEqual(model.document(forPath: "/remote/ws/lib/Day01.java")?.isDirty, false)
        XCTAssertEqual(model.document(forPath: "/remote/ws/lib/Util.java")?.isDirty, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/remote/ws/lib/Day01.java"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/remote/ws/lib/Util.java"))
        session.disconnect()
    }

    func testRemoteLspNavigationCapabilityAbsentIsGracefulNoOp() async throws {
        let (session, fake) = makeSession(
            files: navigationFiles(),
            lspCapabilities: [
                "textDocumentSync": 1,
                "completionProvider": [String: Any](),
            ])
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let model = EditorWindowModel(memoryWatchdog: MemoryWatchdog())
        let opened = await session.openRemoteFile(
            at: "/remote/ws/lib/Day01.java", into: model)
        XCTAssertTrue(opened)
        let lsp = try XCTUnwrap(session.lspSession)
        let ready = await waitUntil { lsp.isReady }
        XCTAssertTrue(ready, "LSP never became ready: \(lsp.failureMessage ?? "")")

        XCTAssertFalse(lsp.supports(.hover))
        XCTAssertFalse(lsp.supports(.definition))
        XCTAssertFalse(lsp.supports(.typeDefinition))
        XCTAssertFalse(lsp.supports(.references))
        XCTAssertFalse(lsp.supports(.rename))
        XCTAssertFalse(lsp.supportsPrepareRename)
        XCTAssertTrue(lsp.supports(.documentSymbol) == false)

        let path = "/remote/ws/lib/Day01.java"
        let hover = try await withTimeout {
            try await session.hover(atPath: path, line: 2, column: 3)
        }
        XCTAssertNil(hover)
        let definitions = try await withTimeout {
            try await session.definition(atPath: path, line: 2, column: 3)
        }
        XCTAssertTrue(definitions.isEmpty)
        let typeDefinitions = try await withTimeout {
            try await session.typeDefinition(atPath: path, line: 2, column: 3)
        }
        XCTAssertTrue(typeDefinitions.isEmpty)
        let references = try await withTimeout {
            try await session.references(atPath: path, line: 2, column: 3)
        }
        XCTAssertTrue(references.isEmpty)
        let prepared = try await withTimeout {
            try await session.prepareRename(atPath: path, line: 2, column: 3)
        }
        XCTAssertNil(prepared)
        let rename = try await withTimeout {
            try await session.renameSymbol(
                atPath: path, line: 2, column: 3, newName: "Helper")
        }
        XCTAssertNil(rename)

        // Capability guards mean no navigation request was sent at all.
        let methods = fake.lspMethods()
        for forbidden in [
            "textDocument/hover", "textDocument/definition",
            "textDocument/typeDefinition", "textDocument/references",
            "textDocument/prepareRename", "textDocument/rename",
        ] {
            XCTAssertFalse(methods.contains(forbidden),
                           "unexpected LSP request: \(forbidden)")
        }
        session.disconnect()
    }

    func testRemoteTextEditApplierUsesUTF16Positions() throws {
        let text = "class Day01 {\n  Util u;\n}\n"
        let updated = try RemoteTextEditApplier.apply([
            RemoteTextEdit(startLine: 0, startCharacter: 6, endLine: 0, endCharacter: 11,
                           newText: "Helper"),
            RemoteTextEdit(startLine: 1, startCharacter: 2, endLine: 1, endCharacter: 6,
                           newText: "Helper"),
        ], to: text)
        XCTAssertEqual(updated, "class Helper {\n  Helper u;\n}\n")

        // Non-ASCII text: LSP columns are UTF-16 units.
        let emoji = "let x = \"😀\"; Util\n"
        let edited = try RemoteTextEditApplier.apply([
            RemoteTextEdit(startLine: 0, startCharacter: 14, endLine: 0, endCharacter: 18,
                           newText: "Helper"),
        ], to: emoji)
        XCTAssertEqual(edited, "let x = \"😀\"; Helper\n")

        XCTAssertThrowsError(try RemoteTextEditApplier.apply([
            RemoteTextEdit(startLine: 9, startCharacter: 0, endLine: 9, endCharacter: 1,
                           newText: "x"),
        ], to: text))
        XCTAssertThrowsError(try RemoteTextEditApplier.apply([
            RemoteTextEdit(startLine: 0, startCharacter: 0, endLine: 1, endCharacter: 0,
                           newText: "x"),
            RemoteTextEdit(startLine: 0, startCharacter: 2, endLine: 0, endCharacter: 4,
                           newText: "y"),
        ], to: text))
    }

    // MARK: - Remote gf / :e (wave 2d)

    /// Wires a model's remote saver to `session` exactly as
    /// `EditorWindowView.wireRemoteSession` does, so a save in
    /// these tests really round-trips through the fake daemon.
    private func wireSaver(_ model: EditorWindowModel,
                           _ session: RemoteWorkspaceSession) {
        model.remoteTextSaver = { path, text in
            do {
                try await session.writeText(text, at: path)
                return true
            } catch {
                return false
            }
        }
    }

    func testRemoteGotoFileOpensTargetThroughSessionAndSavesBack() async throws {
        let (session, fake) = makeSession(files: [
            "/remote/ws/lib/Day01.java": "class Day01 { Util u; }\n",
            "/remote/ws/lib/Util.java": "final class Util {}\n",
        ])
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let model = EditorWindowModel(memoryWatchdog: MemoryWatchdog())
        wireSaver(model, session)
        model.openRemoteTextFile(
            atRemotePath: "/remote/ws/lib/Day01.java",
            text: "class Day01 { Util u; }\n",
            hostID: host.id, hostName: host.displayName)

        // `gf` on `Util` in Day01.java: resolved relative to the
        // remote document's directory (/remote/ws/lib), read
        // through the session, opened as a remote document.
        let candidates = RemoteVimOpenFilePlanner.gotoFileCandidates(
            path: "Util.java", raw: "Util.java",
            remoteWorkspaceRoot: session.openWorkspace?.rootPath,
            currentFilePath: model.selectedDocument?.path)
        XCTAssertEqual(candidates.first, "/remote/ws/lib/Util.java")

        let opened = await session.openFirstReadableRemoteFile(
            candidates: candidates, into: model)
        XCTAssertEqual(opened, "/remote/ws/lib/Util.java")
        let document = try XCTUnwrap(model.selectedDocument)
        XCTAssertEqual(document.path, "/remote/ws/lib/Util.java")
        XCTAssertEqual(document.text, "final class Util {}\n")
        XCTAssertEqual(document.origin,
                       .remote(hostID: host.id, hostName: host.displayName))
        XCTAssertFalse(document.isDirty)

        // Edits save back to the host through the session — the
        // fake daemon's copy changes, and no local file appears
        // at the host path.
        model.updateText("final class Util { /* edited */ }\n",
                         forPath: "/remote/ws/lib/Util.java")
        let saved = await model.saveDocumentAsync(forPath: "/remote/ws/lib/Util.java")
        XCTAssertTrue(saved)
        XCTAssertEqual(fake.fileContents("/remote/ws/lib/Util.java"),
                       "final class Util { /* edited */ }\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/remote/ws/lib/Util.java"))
        XCTAssertEqual(model.document(forPath: "/remote/ws/lib/Util.java")?.isDirty, false)
        session.disconnect()
    }

    func testRemoteGotoFileMissingTargetReturnsNilAndKeepsSelection() async throws {
        let (session, fake) = makeSession(files: [
            "/remote/ws/Day01.java": "class Day01 { Missing m; }\n",
        ])
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let model = EditorWindowModel(memoryWatchdog: MemoryWatchdog())
        model.openRemoteTextFile(
            atRemotePath: "/remote/ws/Day01.java",
            text: "class Day01 { Missing m; }\n",
            hostID: host.id, hostName: host.displayName)
        let documentCount = model.documents.count

        // No candidate reads back, so the opener reports nil
        // (the view surface shows the same "Cannot open …"
        // message as the local path) and nothing opens locally.
        let candidates = RemoteVimOpenFilePlanner.gotoFileCandidates(
            path: "Missing.java", raw: "Missing.java",
            remoteWorkspaceRoot: session.openWorkspace?.rootPath,
            currentFilePath: model.selectedDocument?.path)
        let opened = await session.openFirstReadableRemoteFile(
            candidates: candidates, into: model)
        XCTAssertNil(opened)
        XCTAssertEqual(model.documents.count, documentCount)
        XCTAssertEqual(model.selectedDocument?.path, "/remote/ws/Day01.java")
        XCTAssertNil(model.document(forPath: "/remote/ws/Missing.java"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/remote/ws/Missing.java"))
        session.disconnect()
    }

    func testRemoteEditRelativePathOpensThroughSession() async throws {
        let (session, fake) = makeSession(files: [
            "/remote/ws/Day01.java": "class Day01 {}\n",
            "/remote/ws/lib/Util.java": "final class Util {}\n",
        ])
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let model = EditorWindowModel(memoryWatchdog: MemoryWatchdog())
        model.openRemoteTextFile(
            atRemotePath: "/remote/ws/Day01.java",
            text: "class Day01 {}\n",
            hostID: host.id, hostName: host.displayName)

        // `:e lib/Util.java` from the workspace-root document.
        let candidates = RemoteVimOpenFilePlanner.editCandidates(
            path: "lib/Util.java",
            remoteWorkspaceRoot: session.openWorkspace?.rootPath,
            currentFilePath: model.selectedDocument?.path)
        let opened = await session.openFirstReadableRemoteFile(
            candidates: candidates, into: model)
        XCTAssertEqual(opened, "/remote/ws/lib/Util.java")
        XCTAssertEqual(model.selectedDocument?.text, "final class Util {}\n")
        XCTAssertEqual(model.selectedDocument?.origin,
                       .remote(hostID: host.id, hostName: host.displayName))
        session.disconnect()
    }

    func testRemoteWriteToExplicitPathWritesThroughSession() async throws {
        let (session, fake) = makeSession(files: [
            "/remote/ws/lib/Day01.java": "class Day01 {}\n",
        ])
        await connectSession(session, fake: fake)
        await session.openFolder(at: root)

        let model = EditorWindowModel(memoryWatchdog: MemoryWatchdog())
        wireSaver(model, session)
        model.openRemoteTextFile(
            atRemotePath: "/remote/ws/lib/Day01.java",
            text: "class Day01 {}\n",
            hostID: host.id, hostName: host.displayName)
        model.updateText("class Day01 { /* edited */ }\n",
                         forPath: "/remote/ws/lib/Day01.java")

        // `:w copy.java` on the remote document: the target
        // resolves against the document's host directory and
        // the write round-trips through the daemon (issue
        // #102) — the host copy lands, the source file is
        // untouched, and no local file appears at the host path.
        let target = try XCTUnwrap(RemoteVimOpenFilePlanner.writeTarget(
            path: "copy.java",
            remoteWorkspaceRoot: session.openWorkspace?.rootPath,
            currentFilePath: model.selectedDocument?.path))
        XCTAssertEqual(target, "/remote/ws/lib/copy.java")
        let saved = await model.saveDocumentAsync(
            forPath: "/remote/ws/lib/Day01.java", toRemotePath: target)
        XCTAssertTrue(saved)
        XCTAssertEqual(fake.fileContents("/remote/ws/lib/copy.java"),
                       "class Day01 { /* edited */ }\n")
        XCTAssertEqual(fake.fileContents("/remote/ws/lib/Day01.java"),
                       "class Day01 {}\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/remote/ws/lib/copy.java"))
        XCTAssertEqual(model.selectedDocument?.path, "/remote/ws/lib/Day01.java")
        session.disconnect()
    }

    func testLiveTesterReportsConnectedAndUnreachable() async {
        let deadHost = RemoteHost(name: "Dead", host: "macbook.local", username: "will",
                                  roots: [root])
        // Unreachable: peer closes immediately, handshake fails.
        let unreachableTester = LiveRemoteConnectionTester { _ in ImmediateCloseChannel() }
        let unreachable = await unreachableTester.test(host: deadHost, key: nil)
        guard case .unreachable = unreachable else {
            return XCTFail("expected unreachable, got \(unreachable)")
        }

        // Connected: fake daemon answers the real handshake.
        let fake = ScriptedDaemonChannel(root: root, files: [:], dirs: [root])
        let liveTester = LiveRemoteConnectionTester { _ in fake }
        let connected = await liveTester.test(host: deadHost, key: nil)
        guard case .connected(let detail) = connected else {
            return XCTFail("expected connected, got \(connected)")
        }
        XCTAssertTrue(detail.contains("0.9.9-fake"), detail)
        XCTAssertTrue(connected.isValid)
    }

    func testLiveTesterReportsAuthenticationFailureDistinctly() async {
        // A --require-token daemon refusing the token: reachable,
        // authenticated handshake attempted, refused — reported as
        // its own failure kind, not "unreachable".
        let host = RemoteHost(name: "Guarded", host: "macbook.local", username: "will",
                              roots: [root])
        let fake = FakeDaemonChannel()
        fake.helloReply = .error(
            code: "forbidden",
            message: "authentication required: missing or incorrect daemon token")
        let tester = LiveRemoteConnectionTester(
            authTokenProvider: { _ in "wrong-token-0123456789" },
            channelFactory: { _ in fake })
        let refused = await tester.test(host: host, key: nil)
        guard case .authFailed(let detail) = refused else {
            return XCTFail("expected authFailed, got \(refused)")
        }
        XCTAssertFalse(refused.isValid)
        XCTAssertEqual(refused.headline, "Authentication failed — check the daemon token")
        XCTAssertTrue(detail.contains("KESTREL_REMOTE_TOKEN"), detail)
        XCTAssertTrue(detail.contains("macbook.local"), detail)
        // The attempted token really went out in the Hello.
        let hello = fake.sentJSON.first { $0["type"] as? String == "hello" }
        XCTAssertEqual(hello?["auth_token"] as? String, "wrong-token-0123456789")
    }

    func testDaemonClientMapsHandshakeAuthRefusalToAuthenticationFailed() async {
        let fake = FakeDaemonChannel()
        fake.helloReply = .error(
            code: "forbidden",
            message: "authentication required: missing or incorrect daemon token")
        let client = RemoteDaemonClient()
        do {
            try await client.connect(channel: fake, authToken: "wrong-token-0123456789")
            XCTFail("connect must throw on an authentication refusal")
        } catch let error as RemoteClientError {
            guard case .authenticationFailed(let message) = error else {
                return XCTFail("expected authenticationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("authentication required"), message)
            XCTAssertTrue(
                (error.localizedDescription).contains("Authentication failed"),
                error.localizedDescription)
        } catch {
            XCTFail("expected RemoteClientError, got \(error)")
        }
    }
}

// MARK: - Editor model routing tests

@MainActor
final class RemoteDocumentModelTests: XCTestCase {
    private let hostID = UUID()
    private let path = "/remote/ws/Day01.java"

    private func makeModel() -> EditorWindowModel {
        EditorWindowModel(memoryWatchdog: MemoryWatchdog())
    }

    func testRemoteOpenFocusesExistingPreservingEdits() {
        let model = makeModel()
        XCTAssertTrue(model.openRemoteTextFile(atRemotePath: path, text: "v1",
                                               hostID: hostID, hostName: "AoC Mac"))
        model.updateText("edited", forPath: path)
        XCTAssertTrue(model.openRemoteTextFile(atRemotePath: path, text: "v1-again",
                                               hostID: hostID, hostName: "AoC Mac"))
        XCTAssertEqual(model.document(forPath: path)?.text, "edited")
        XCTAssertEqual(model.selectedFileID, path)
        XCTAssertEqual(model.document(forPath: path)?.origin,
                       .remote(hostID: hostID, hostName: "AoC Mac"))
    }

    func testRemoteSaveRoutesToSaverAndClearsDirty() async {
        let model = makeModel()
        nonisolated(unsafe) var saved: [(String, String)] = []
        model.remoteTextSaver = { path, text in
            saved.append((path, text))
            return true
        }
        model.openRemoteTextFile(atRemotePath: path, text: "v1",
                                 hostID: hostID, hostName: "AoC Mac")
        model.updateText("v2", forPath: path)
        let ok = await model.saveDocumentAsync(forPath: path)
        XCTAssertTrue(ok)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.0, path)
        XCTAssertEqual(saved.first?.1, "v2")
        XCTAssertEqual(model.document(forPath: path)?.isDirty, false)
    }

    func testRemoteSyncSaveRefusedAndNeverTouchesLocalDisk() {
        let model = makeModel()
        model.openRemoteTextFile(atRemotePath: path, text: "v1",
                                 hostID: hostID, hostName: "AoC Mac")
        model.updateText("v2", forPath: path)
        XCTAssertFalse(model.saveDocument(forPath: path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(model.document(forPath: path)?.isDirty, true)
    }

    func testRemoteSaveFailsCleanlyWithoutSaver() async {
        let model = makeModel()
        model.openRemoteTextFile(atRemotePath: path, text: "v1",
                                 hostID: hostID, hostName: "AoC Mac")
        model.updateText("v2", forPath: path)
        let ok = await model.saveDocumentAsync(forPath: path)
        XCTAssertFalse(ok)
        XCTAssertEqual(model.document(forPath: path)?.isDirty, true)
    }

    func testRemoteReloadOnlyWhenClean() {
        let model = makeModel()
        model.openRemoteTextFile(atRemotePath: path, text: "v1",
                                 hostID: hostID, hostName: "AoC Mac")
        XCTAssertTrue(model.reloadRemoteText("v2", forPath: path))
        XCTAssertEqual(model.document(forPath: path)?.text, "v2")
        model.updateText("mine", forPath: path)
        XCTAssertFalse(model.reloadRemoteText("v3", forPath: path))
        XCTAssertEqual(model.document(forPath: path)?.text, "mine")
    }

    func testRemoteDocumentsExcludedFromRestoration() {
        let model = makeModel()
        model.openRemoteTextFile(atRemotePath: path, text: "v1",
                                 hostID: hostID, hostName: "AoC Mac")
        model.updateText("dirty-remote", forPath: path)
        let state = model.restorationState()
        XCTAssertFalse(state.openFilePaths.contains(path))
        XCTAssertNil(state.documentTexts[path])
    }

    func testRemoteWriteToOtherPathRoutesTextToSaverOnly() async {
        let model = makeModel()
        nonisolated(unsafe) var saved: [(String, String)] = []
        model.remoteTextSaver = { path, text in
            saved.append((path, text))
            return true
        }
        model.openRemoteTextFile(atRemotePath: path, text: "v1",
                                 hostID: hostID, hostName: "AoC Mac")
        model.updateText("v2", forPath: path)
        // `:w <other>` (issue #102): the saver receives the
        // target host path and the buffer text; the document
        // itself keeps its own path and dirty baseline,
        // mirroring the local explicit-path write.
        let ok = await model.saveDocumentAsync(
            forPath: path, toRemotePath: "/remote/ws/Day02.java")
        XCTAssertTrue(ok)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.0, "/remote/ws/Day02.java")
        XCTAssertEqual(saved.first?.1, "v2")
        XCTAssertEqual(model.document(forPath: path)?.path, path)
        XCTAssertEqual(model.document(forPath: path)?.isDirty, true)
        XCTAssertNil(model.document(forPath: "/remote/ws/Day02.java"))
    }

    func testRemoteWriteToOwnPathSavesAndClearsDirty() async {
        let model = makeModel()
        model.remoteTextSaver = { _, _ in true }
        model.openRemoteTextFile(atRemotePath: path, text: "v1",
                                 hostID: hostID, hostName: "AoC Mac")
        model.updateText("v2", forPath: path)
        let ok = await model.saveDocumentAsync(
            forPath: path, toRemotePath: path)
        XCTAssertTrue(ok)
        XCTAssertEqual(model.document(forPath: path)?.isDirty, false)
    }

    func testRemoteWriteToOtherPathRefusesPreviewAndMissingSaver() async {
        let model = makeModel()
        model.openRemoteTextFile(
            atRemotePath: path, text: "preview",
            hostID: hostID, hostName: "AoC Mac",
            degradation: .previewOnly, holdsFullText: false)
        model.remoteTextSaver = { _, _ in true }
        // A preview excerpt must never land on the host under
        // a copied name either.
        let previewWrite = await model.saveDocumentAsync(
            forPath: path, toRemotePath: "/remote/ws/copy.java")
        XCTAssertFalse(previewWrite)

        let bare = makeModel()
        bare.openRemoteTextFile(atRemotePath: path, text: "v1",
                                hostID: hostID, hostName: "AoC Mac")
        let noSaver = await bare.saveDocumentAsync(
            forPath: path, toRemotePath: "/remote/ws/copy.java")
        XCTAssertFalse(noSaver)
    }
}
