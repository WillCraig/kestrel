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
        XCTAssertEqual((caps["pty"] as? NSNumber)?.boolValue, false)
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
final class ScriptedDaemonChannel: RemoteFrameChannel {
    var onData: ((Data) -> Void)?
    var onClose: ((String?) -> Void)?

    let root: String
    private let queue = DispatchQueue(label: "com.willcraig.kestrel.fakeDaemonChannel")
    private var files: [String: String]
    private var dirs: Set<String>
    private var watchers: [(id: UInt64, path: String, recursive: Bool)] = []
    private var activeSearches: Set<UInt64> = []
    private var lspBuffers: [UInt64: Data] = [:]
    private(set) var receivedCancels: [UInt64] = []

    init(root: String, files: [String: String], dirs: Set<String>) {
        self.root = root
        self.files = files
        self.dirs = dirs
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
                    "exec": asked("exec"), "pty": asked("pty"), "lsp": asked("lsp"),
                    "fs_read": asked("fs_read"), "fs_write": asked("fs_write"),
                    "fs_watch": asked("fs_watch"), "search": asked("search"),
                    "fs_mutate": asked("fs_mutate"),
                  ]])
        case "cancel":
            let target = (json["target"] as? NSNumber)?.uint64Value ?? 0
            receivedCancels.append(target)
            let wasWatching = watchers.contains { $0.id == target }
            watchers.removeAll { $0.id == target }
            let wasSearching = activeSearches.remove(target) != nil
            let wasLsp = lspBuffers[target] != nil
            lspBuffers.removeValue(forKey: target)
            send(["type": "ack", "id": id])
            if wasWatching || wasSearching || wasLsp {
                sendError(id: target, code: "cancelled", message: "cancelled by client")
            }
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
        default:
            break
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
        let requestID = message["id"]
        switch method {
        case "initialize":
            respondLsp(sessionID: sessionID, id: requestID, result: [
                "capabilities": ["textDocumentSync": 1, "completionProvider": [String: Any]()],
                "serverInfo": ["name": "FakeLS", "version": "1.0"],
            ])
        case "shutdown":
            respondLsp(sessionID: sessionID, id: requestID, result: NSNull())
        case "exit":
            send(["type": "exit", "id": sessionID, "code": 0])
            lspBuffers.removeValue(forKey: sessionID)
        case "textDocument/didOpen":
            let doc = ((message["params"] as? [String: Any])?["textDocument"] as? [String: Any]) ?? [:]
            publishDiagnostics(sessionID: sessionID, uri: doc["uri"] as? String ?? "",
                               text: doc["text"] as? String ?? "")
        case "textDocument/didChange":
            let params = (message["params"] as? [String: Any]) ?? [:]
            let uri = ((params["textDocument"] as? [String: Any])?["uri"] as? String) ?? ""
            let changes = params["contentChanges"] as? [[String: Any]]
            let text = (changes?.first?["text"] as? String) ?? ""
            publishDiagnostics(sessionID: sessionID, uri: uri, text: text)
        case "textDocument/completion":
            respondLsp(sessionID: sessionID, id: requestID, result: [
                ["label": "print", "insertText": "print(${1:value})", "detail": "Built-in function"],
                ["label": "TODO", "detail": "Marker comment"],
            ])
        default:
            if let requestID = requestID {
                respondLsp(sessionID: sessionID, id: requestID, result: NSNull())
            }
        }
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
        // Fake advertises exec/pty; the workspace client never asks.
        XCTAssertEqual(caps?.exec, false)
        XCTAssertEqual(caps?.pty, false)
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

    private func makeSession(files: [String: String]) -> (RemoteWorkspaceSession, ScriptedDaemonChannel) {
        let fake = ScriptedDaemonChannel(root: root, files: files,
                                     dirs: [root, "/remote/ws/lib"])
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
