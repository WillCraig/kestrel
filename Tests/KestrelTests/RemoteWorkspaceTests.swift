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

// MARK: - Codec tests

final class RemoteProtoCodecTests: XCTestCase {
    private func payloadJSON(of frame: Data) throws -> [String: Any] {
        let payload = frame.dropFirst(4)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
    }

    func testHelloFrameShapeAndRoundTrip() throws {
        let request = RemoteRequest.hello(
            id: 1, protocolVersion: 1, version: "0.1.0",
            capabilities: .workspace)
        let frame = try RemoteFrameCodec.encode(request)
        // Big-endian length prefix matches the payload byte count.
        let declared = frame.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        XCTAssertEqual(Int(declared), frame.count - 4)

        let json = try payloadJSON(of: frame)
        XCTAssertEqual(json["type"] as? String, "hello")
        XCTAssertEqual((json["id"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((json["protocol"] as? NSNumber)?.intValue, 1)
        let caps = try XCTUnwrap(json["capabilities"] as? [String: Any])
        XCTAssertEqual((caps["fs_read"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((caps["lsp"] as? NSNumber)?.boolValue, true)

        let decoded = try JSONDecoder().decode(RemoteRequest.self, from: frame.dropFirst(4))
        XCTAssertEqual(decoded, request)
    }

    func testFsWriteFrameShape() throws {
        let frame = try RemoteFrameCodec.encode(
            RemoteRequest.fsWrite(id: 7, path: "/w/a.txt", data: "héllo", atomic: true))
        let json = try payloadJSON(of: frame)
        XCTAssertEqual(json["type"] as? String, "fs_write")
        XCTAssertEqual(json["data"] as? String, "héllo")
        XCTAssertEqual((json["atomic"] as? NSNumber)?.boolValue, true)
    }

    func testDecoderHandlesFragmentationAndBatching() throws {
        var decoder = RemoteFrameDecoder()
        let first = try RemoteFrameCodec.encode(RemoteRequest.fsStat(id: 3, path: "/w/a"))
        let second = try RemoteFrameCodec.encode(RemoteRequest.lspClose(id: 4))
        // Split inside the length prefix, then inside the payload.
        decoder.append(first.prefix(2))
        XCTAssertNil(try decoder.nextPayload())
        decoder.append(first.dropFirst(2).prefix(5))
        XCTAssertNil(try decoder.nextPayload())
        decoder.append(first.dropFirst(7))
        decoder.append(second)
        let payload1 = try XCTUnwrap(try decoder.nextPayload())
        let payload2 = try XCTUnwrap(try decoder.nextPayload())
        XCTAssertNil(try decoder.nextPayload())
        XCTAssertEqual(try JSONDecoder().decode(RemoteRequest.self, from: payload1),
                       .fsStat(id: 3, path: "/w/a"))
        XCTAssertEqual(try JSONDecoder().decode(RemoteRequest.self, from: payload2),
                       .lspClose(id: 4))
    }

    func testDecoderRejectsOversizeFrame() {
        var decoder = RemoteFrameDecoder()
        var header = Data()
        let length = UInt32(RemoteProto.maxFrameBytes + 1)
        withUnsafeBytes(of: length.bigEndian) { header.append(contentsOf: $0) }
        decoder.append(header)
        XCTAssertThrowsError(try decoder.nextPayload()) { error in
            XCTAssertEqual(error as? RemoteFrameError,
                           .tooLarge(declared: RemoteProto.maxFrameBytes + 1))
        }
    }

    func testDecodeFsListResultFrame() throws {
        let json = """
        {"type":"fs_list_result","id":5,"path":"/remote/ws","entries":[
          {"name":"Day01.java","path":"/remote/ws/Day01.java","kind":"file","size":42,"modified_unix_secs":1700000000},
          {"name":"lib","path":"/remote/ws/lib","kind":"directory"}
        ]}
        """
        let response = try RemoteResponse.decode(payload: Data(json.utf8))
        guard case .fsListResult(let id, let path, let entries) = response else {
            return XCTFail("expected fsListResult, got \(response)")
        }
        XCTAssertEqual(id, 5)
        XCTAssertEqual(path, "/remote/ws")
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].kind, .file)
        XCTAssertEqual(entries[0].size, 42)
        XCTAssertEqual(entries[1].kind, .directory)
        XCTAssertNil(entries[1].size)
    }

    func testDecodeSearchResultAndRenamedWatchEvent() throws {
        let search = """
        {"type":"search_result","id":9,"hit":{"path":"/remote/ws/Day01.java","line":3,"column":5,"text":"// TODO fix"}}
        """
        let searchResponse = try RemoteResponse.decode(payload: Data(search.utf8))
        guard case .searchResult(let id, let hit) = searchResponse else {
            return XCTFail("expected searchResult, got \(searchResponse)")
        }
        XCTAssertEqual(id, 9)
        XCTAssertEqual(hit.line, 3)
        XCTAssertEqual(hit.column, 5)
        XCTAssertEqual(hit.text, "// TODO fix")

        let watch = """
        {"type":"fs_watch_event","id":2,"event":{"type":"renamed","from":"/w/a","to":"/w/b"}}
        """
        let watchResponse = try RemoteResponse.decode(payload: Data(watch.utf8))
        guard case .fsWatchEvent(_, let event) = watchResponse else {
            return XCTFail("expected fsWatchEvent, got \(watchResponse)")
        }
        XCTAssertEqual(event, .renamed(from: "/w/a", to: "/w/b"))
        XCTAssertEqual(event.affectedPaths, ["/w/a", "/w/b"])
    }

    func testUnknownResponseTypeAndErrorCodeDegradeGracefully() throws {
        let unknown = try RemoteResponse.decode(
            payload: Data(#"{"type":"from_the_future","id":9}"#.utf8))
        XCTAssertEqual(unknown, .unknown(typeName: "from_the_future", id: 9))

        let error = try RemoteResponse.decode(
            payload: Data(#"{"type":"error","id":1,"code":"brand_new_code","message":"boom"}"#.utf8))
        XCTAssertEqual(error, .error(id: 1, code: .internalError, message: "boom"))
    }

    func testMalformedFrameThrows() {
        XCTAssertThrowsError(try RemoteResponse.decode(payload: Data("not json".utf8)))
        XCTAssertThrowsError(try RemoteResponse.decode(
            payload: Data(#"{"type":"fs_read_result","id":1}"#.utf8)))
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
        XCTAssertNil(RemoteLspConfiguration.server(forRemotePath: "/w/input.txt"))
        XCTAssertEqual(RemoteLspConfiguration.languageID(forRemotePath: "/w/input.txt"), "plaintext")
    }
}

// MARK: - Fake daemon (test double speaking real protocol v1 frames)

/// In-process `kestrel-remote` stand-in: framed protocol v1 over a pipe
/// transport, roots-confined in-memory filesystem, notify-style watch
/// events, host search, and a scripted fake LSP server (TODO-line
/// diagnostics + fixed completions). Lives only in tests; the app
/// target contains no fake.
final class FakeDaemon {
    let root: String
    private let transport: PipeRemoteTransport
    private let queue = DispatchQueue(label: "com.willcraig.kestrel.fakeDaemon")
    private var decoder = RemoteFrameDecoder()
    private var files: [String: String]
    private var dirs: Set<String>
    private var watchers: [(id: UInt64, path: String, recursive: Bool)] = []
    private var lspBuffers: [UInt64: Data] = [:]
    private(set) var receivedCancels: [UInt64] = []

    init(transport: PipeRemoteTransport, root: String,
         files: [String: String], dirs: Set<String>) {
        self.transport = transport
        self.root = root
        self.files = files
        self.dirs = dirs
    }

    func start() {
        transport.onData = { [weak self] data in
            guard let self else { return }
            queue.async { self.handle(data) }
        }
    }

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

    private func handle(_ data: Data) {
        decoder.append(data)
        while let payload = try? decoder.nextPayload() {
            guard let request = try? JSONDecoder().decode(RemoteRequest.self, from: payload) else { continue }
            handle(request)
        }
    }

    private func handle(_ request: RemoteRequest) {
        switch request {
        case .hello(let id, let proto, _, let caps):
            guard proto == 1 else {
                send(["type": "error", "id": id, "code": "unsupported_protocol",
                      "message": "unsupported protocol \(proto)"])
                return
            }
            // Advertise everything; negotiation is the intersection
            // with what the client asked for (mirrors the real daemon).
            let negotiated: [String: Any] = [
                "exec": caps.exec, "pty": caps.pty, "lsp": caps.lsp && true,
                "fs_read": caps.fsRead && true, "fs_write": caps.fsWrite && true,
                "fs_watch": caps.fsWatch && true, "search": caps.search && true,
            ]
            send(["type": "pong", "id": id, "protocol": 1, "version": "0.9.9-fake",
                  "capabilities": negotiated])
        case .cancel(let id, let target):
            receivedCancels.append(target)
            watchers.removeAll { $0.id == target }
            send(["type": "ack", "id": id])
        case .fsRead(let id, let path, let offset, let maxBytes):
            guard isInside(path) else { return sendError(id: id, code: "forbidden", message: "outside root") }
            guard let contents = files[path] else {
                return sendError(id: id, code: "not_found", message: "no such file")
            }
            let bytes = Array(contents.utf8)
            let start = min(Int(offset ?? 0), bytes.count)
            let end = maxBytes.map { min(bytes.count, start + $0) } ?? bytes.count
            let slice = String(decoding: bytes[start..<end], as: UTF8.self)
            send(["type": "fs_read_result", "id": id, "path": path, "data": slice,
                  "eof": end >= bytes.count])
        case .fsWrite(let id, let path, let data, _):
            guard isInside(path) else { return sendError(id: id, code: "forbidden", message: "outside root") }
            let existed = files[path] != nil
            files[path] = data
            send(["type": "ack", "id": id])
            notifyWatchers(path: path, created: !existed)
        case .fsList(let id, let path, let includeHidden):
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
            if !includeHidden {
                entries.removeAll { (($0["name"] as? String) ?? "").hasPrefix(".") }
            }
            send(["type": "fs_list_result", "id": id, "path": path, "entries": entries])
        case .fsStat(let id, let path):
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
        case .fsWatch(let id, let path, let recursive):
            guard isInside(path) else { return sendError(id: id, code: "forbidden", message: "outside root") }
            watchers.append((id: id, path: path, recursive: recursive))
        case .search(let id, let searchRoot, let pattern, let regex, let caseSensitive, let glob, let maxResults):
            guard isInside(searchRoot) else { return sendError(id: id, code: "forbidden", message: "outside root") }
            handleSearch(id: id, root: searchRoot, pattern: pattern, regex: regex,
                         caseSensitive: caseSensitive, glob: glob, maxResults: maxResults)
        case .lspSpawn(let id, _, _, _):
            lspBuffers[id] = Data()
            send(["type": "lsp_spawned", "id": id])
        case .lspData(let id, let data):
            guard lspBuffers[id] != nil else { return }
            lspBuffers[id]?.append(Data(data.utf8))
            drainLsp(id: id)
        case .lspClose(let id):
            lspBuffers.removeValue(forKey: id)
            send(["type": "exit", "id": id, "code": 0])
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
        guard let body = try? JSONSerialization.data(withJSONObject: object) else { return }
        var frame = Data(capacity: body.count + 4)
        let length = UInt32(body.count)
        withUnsafeBytes(of: length.bigEndian) { frame.append(contentsOf: $0) }
        frame.append(body)
        try? transport.sendSynchronously(frame)
    }
}

// MARK: - Client tests

final class RemoteDaemonClientTests: XCTestCase {
    private let root = "/remote/ws"

    private func makeConnectedClient() async throws -> (RemoteDaemonClient, FakeDaemon) {
        let (clientEnd, daemonEnd) = PipeRemoteTransport.pair()
        let fake = FakeDaemon(
            transport: daemonEnd, root: root,
            files: [
                "/remote/ws/Day01.java": "class Day01 {\n  // TODO parse input\n}\n",
                "/remote/ws/lib/Util.java": "final class Util {}\n// TODO helper\n",
                "/remote/ws/.hidden": "secret\n",
            ],
            dirs: ["/remote/ws", "/remote/ws/lib"])
        fake.start()
        let client = RemoteDaemonClient()
        try await client.connect(transport: clientEnd)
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
        let (clientEnd, daemonEnd) = PipeRemoteTransport.pair()
        let fake = FakeDaemon(transport: daemonEnd, root: root,
                              files: ["/remote/ws/a.txt": "hi\n"], dirs: [root])
        fake.start()
        let client = RemoteDaemonClient()
        try await client.connect(
            transport: clientEnd,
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

    private func makeSession(files: [String: String]) -> (RemoteWorkspaceSession, FakeDaemon, PipeRemoteTransport) {
        let (clientEnd, daemonEnd) = PipeRemoteTransport.pair()
        let fake = FakeDaemon(transport: daemonEnd, root: root, files: files,
                              dirs: [root, "/remote/ws/lib"])
        fake.start()
        let session = RemoteWorkspaceSession()
        // The factory ignores host/port and hands back the pipe end the
        // test controls; the fake daemon is already listening on it.
        return (session, fake, clientEnd)
    }

    private func connectSession(_ session: RemoteWorkspaceSession,
                                clientEnd: PipeRemoteTransport) async {
        await session.connect(host: host) { _, _ in clientEnd }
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
        let (session, fake, end) = makeSession(files: [
            "/remote/ws/Day01.java": "class Day01 {\n  // TODO parse input\n}\n",
            "/remote/ws/lib/Util.java": "final class Util {}\n",
        ])
        await connectSession(session, clientEnd: end)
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
        let (session, _, end) = makeSession(files: [:])
        await connectSession(session, clientEnd: end)
        await session.openFolder(at: "/elsewhere")
        XCTAssertNil(session.openWorkspace)
        XCTAssertTrue(session.errorMessage?.contains("outside") == true, "\(session.errorMessage ?? "")")
        session.disconnect()
    }

    func testWatchRefreshesListingsAndNotifies() async throws {
        let (session, fake, end) = makeSession(files: [
            "/remote/ws/Day01.java": "class Day01 {}\n",
        ])
        await connectSession(session, clientEnd: end)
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

    func testLspSessionDiagnosticsAndCompletions() async throws {
        let (session, _, end) = makeSession(files: [
            "/remote/ws/Day01.java": "class Day01 {\n  // TODO parse input\n}\n",
        ])
        await connectSession(session, clientEnd: end)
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
        let (session, _, end) = makeSession(files: ["/remote/ws/input.txt": "1\n2\n"])
        await connectSession(session, clientEnd: end)
        await session.openFolder(at: root)
        let lsp = await session.ensureLsp(forFileAt: "/remote/ws/input.txt")
        XCTAssertNil(lsp)
        session.disconnect()
    }

    func testLiveTesterReportsConnectedAndUnreachable() async {
        let deadHost = RemoteHost(name: "Dead", host: "macbook.local", username: "will",
                                  roots: [root])
        // Unreachable: peer closes immediately, handshake fails.
        let (clientEnd, daemonEnd) = PipeRemoteTransport.pair()
        daemonEnd.close()
        let unreachableTester = LiveRemoteConnectionTester { _ in clientEnd }
        let unreachable = await unreachableTester.test(host: deadHost, key: nil)
        guard case .unreachable = unreachable else {
            return XCTFail("expected unreachable, got \(unreachable)")
        }

        // Connected: fake daemon answers the real handshake.
        let (liveEnd, fakeEnd) = PipeRemoteTransport.pair()
        let fake = FakeDaemon(transport: fakeEnd, root: root, files: [:], dirs: [root])
        fake.start()
        let liveTester = LiveRemoteConnectionTester { _ in liveEnd }
        let connected = await liveTester.test(host: deadHost, key: nil)
        guard case .connected(let detail) = connected else {
            return XCTFail("expected connected, got \(connected)")
        }
        XCTAssertTrue(detail.contains("0.9.9-fake"), detail)
        XCTAssertTrue(connected.isValid)
    }
}

// MARK: - Editor model routing tests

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
}
