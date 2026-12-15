import Foundation

/// Failures from a remote language-server session.
enum RemoteLspError: Error, Equatable, LocalizedError {
    case notStarted
    case server(String)
    case closed
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case .notStarted: return "No language server is running for this workspace."
        case .server(let message): return message
        case .closed: return "The language server session closed."
        case .malformed(let detail): return "Malformed LSP message: \(detail)"
        }
    }
}

/// One diagnostic published by a remote language server, in the
/// editor's 1-based line/character coordinates. Severity follows LSP:
/// 1 error, 2 warning, 3 information, 4 hint.
struct RemoteDiagnostic: Equatable, Identifiable {
    var path: String
    var line: Int
    var column: Int
    var endLine: Int
    var endColumn: Int
    var severity: Int
    var message: String
    var source: String?

    var id: String { "\(path):\(line):\(column):\(severity):\(message)" }

    var severityName: String {
        switch severity {
        case 1: return "Error"
        case 2: return "Warning"
        case 3: return "Information"
        case 4: return "Hint"
        default: return "Diagnostic"
        }
    }

    var symbolName: String {
        switch severity {
        case 1: return "xmark.octagon.fill"
        case 2: return "exclamationmark.triangle.fill"
        case 3: return "info.circle.fill"
        default: return "lightbulb.fill"
        }
    }
}

/// One completion candidate from a remote language server.
struct RemoteCompletionItem: Equatable, Identifiable {
    var label: String
    var insertText: String?
    var detail: String?

    var id: String { label }

    /// Text to insert when chosen: explicit insert text (snippet
    /// expanded) or the label itself.
    var insertionText: String {
        SnippetExpander.expandedText(insertText ?? label)
    }
}

/// Converts between the editor's remote paths and LSP `file://` URIs.
/// Documents carry host paths unchanged, so the mapping is the plain
/// URI codec the core `UriMapping` falls back to with no translation.
enum RemoteURI {
    static func uri(forRemotePath path: String) -> String {
        let absolute = path.hasPrefix("/") ? path : "/" + path
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        let encoded = absolute
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
            .joined(separator: "/")
        return "file://" + encoded
    }

    static func remotePath(forURI uri: String) -> String? {
        guard uri.hasPrefix("file://") else { return nil }
        var rest = String(uri.dropFirst("file://".count))
        if !rest.hasPrefix("/") {
            // file://host/path — drop the authority segment.
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            rest = String(rest[slash...])
        }
        return rest.removingPercentEncoding ?? rest
    }
}

/// Expands the tabstops/variables of an LSP snippet to plain text.
/// Tabstops vanish (their defaults stay), variables resolve empty —
/// this shell inserts text at the caret, it does not run SNIPPET
/// placeholder navigation yet.
enum SnippetExpander {
    static func expandedText(_ snippet: String) -> String {
        var result = ""
        var index = snippet.startIndex
        while index < snippet.endIndex {
            let character = snippet[index]
            guard character == "$" else {
                result.append(character)
                index = snippet.index(after: index)
                continue
            }
            let next = snippet.index(after: index)
            guard next < snippet.endIndex else {
                result.append("$")
                break
            }
            let nextCharacter = snippet[next]
            if nextCharacter == "{" {
                // ${1:default}, ${1}, ${VAR:default}, ${VAR}
                guard let close = snippet[next...].firstIndex(of: "}") else {
                    result.append("$")
                    index = next
                    continue
                }
                let inner = snippet[snippet.index(after: next)..<close]
                if let colon = inner.firstIndex(of: ":") {
                    let name = inner[..<colon]
                    let isTabstopNumber = !name.isEmpty && name.allSatisfy { $0.isNumber }
                    if isTabstopNumber {
                        result += inner[snippet.index(after: colon)...]
                    }
                    // ${VAR:default} resolves variables we don't model
                    // (TM_SELECTED_TEXT etc.) to empty.
                }
                index = snippet.index(after: close)
            } else if nextCharacter.isNumber || nextCharacter.isLetter || nextCharacter == "_" {
                // $1, $VAR — tabstop/variable without braces: empty.
                var end = next
                while end < snippet.endIndex {
                    let c = snippet[end]
                    guard c.isNumber || c.isLetter || c == "_" else { break }
                    end = snippet.index(after: end)
                }
                if nextCharacter == "$" {
                    result.append("$")
                }
                index = end
            } else {
                result.append("$")
                index = next
            }
        }
        return result
    }
}

/// Which language server to spawn on the host for a given remote path,
/// plus its `languageId`. Returning nil means "no server suggested";
/// the workspace session leaves LSP off rather than guessing.
enum RemoteLspConfiguration {
    struct Server: Equatable {
        var program: String
        var args: [String]
        var languageID: String
    }

    static func server(forRemotePath path: String) -> Server? {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "java": return Server(program: "jdtls", args: [], languageID: "java")
        case "py": return Server(program: "pyright-langserver", args: ["--stdio"], languageID: "python")
        case "ts": return Server(program: "typescript-language-server", args: ["--stdio"], languageID: "typescript")
        case "tsx": return Server(program: "typescript-language-server", args: ["--stdio"], languageID: "typescriptreact")
        case "js": return Server(program: "typescript-language-server", args: ["--stdio"], languageID: "javascript")
        case "jsx": return Server(program: "typescript-language-server", args: ["--stdio"], languageID: "javascriptreact")
        case "swift": return Server(program: "sourcekit-lsp", args: [], languageID: "swift")
        case "rs": return Server(program: "rust-analyzer", args: [], languageID: "rust")
        case "c", "h": return Server(program: "clangd", args: [], languageID: "c")
        case "cpp", "cc", "cxx", "hpp", "hh": return Server(program: "clangd", args: [], languageID: "cpp")
        case "go": return Server(program: "gopls", args: [], languageID: "go")
        default: return nil
        }
    }

    static func languageID(forRemotePath path: String) -> String {
        server(forRemotePath: path)?.languageID ?? "plaintext"
    }
}

/// Character-offset insertion used to apply a completion at the caret.
/// Line/column are the window model's 1-based character coordinates
/// (line 1, column 1 = caret before the first character).
enum RemoteCompletionInserter {
    static func characterOffset(line: Int, column: Int, in text: String) -> Int {
        let targetLine = max(0, line - 1)
        let targetColumn = max(0, column - 1)
        var currentLine = 0
        var currentColumn = 0
        var offset = 0
        for character in text {
            if currentLine == targetLine && currentColumn >= targetColumn { break }
            offset += 1
            if character == "\n" {
                currentLine += 1
                currentColumn = 0
            } else {
                currentColumn += 1
            }
        }
        return offset
    }

    static func inserting(_ insertion: String, into text: String, atLine line: Int, column: Int) -> String {
        let offset = characterOffset(line: line, column: column, in: text)
        let index = text.index(text.startIndex, offsetBy: offset,
                               limitedBy: text.endIndex) ?? text.endIndex
        return text[..<index] + insertion + text[index...]
    }
}

/// One remote language-server session: frames JSON-RPC over the daemon's
/// LSP pipe (`LspSpawn`/`LspData`), tracks `publishDiagnostics` per
/// document, and answers completion requests.
///
/// Servers here are the *tooling*, not the transport: `jdtls` for Java,
/// `pyright-langserver` for Python, TypeScript's server for TS/JS —
/// each resolved by the host's PATH, exactly as core's `#42` design
/// intends. This client is deliberately tolerant: unknown server
/// notifications are ignored and server→client requests are answered
/// with `null` so capability negotiation never stalls on this shell.
@MainActor
final class RemoteLspSession: ObservableObject {
    @Published private(set) var diagnosticsByPath: [String: [RemoteDiagnostic]] = [:]
    @Published private(set) var isReady = false
    @Published private(set) var serverName: String?
    @Published private(set) var failureMessage: String?

    private let client: RemoteDaemonClient
    private var sessionID: UInt64?
    private var eventsTask: Task<Void, Never>?
    private var inbound = Data()
    private var nextRequestID = 1
    private var pending: [Int: CheckedContinuation<Any?, Error>] = [:]
    private var documentVersions: [String: Int] = [:]

    init(client: RemoteDaemonClient) {
        self.client = client
    }

    var isRunning: Bool { sessionID != nil }

    // MARK: - Lifecycle

    /// Spawns the server in `cwd` and performs the `initialize`
    /// handshake. `rootPath` is the remote workspace root; documents
    /// opened under it keep their remote URIs throughout.
    func start(program: String, args: [String], cwd: String) async throws {
        guard sessionID == nil else { return }
        let (id, events) = try await client.spawnLsp(program: program, args: args, cwd: cwd)
        sessionID = id
        failureMessage = nil
        eventsTask = Task { [weak self] in
            do {
                for try await event in events {
                    guard let self else { return }
                    switch event {
                    case .spawned:
                        break
                    case .data(let chunk):
                        self.handleServerChunk(chunk)
                    case .exited:
                        self.handleServerEnd()
                        return
                    }
                }
            } catch {
                // Stream error (daemon closed the pipe): fall through
                // to the same terminal handling as a clean exit.
            }
            self?.handleServerEnd()
        }
        let rootURI = RemoteURI.uri(forRemotePath: cwd)
        let rootName = (cwd as NSString).lastPathComponent
        let params: [String: Any] = [
            "processId": NSNull(),
            "rootUri": rootURI,
            "capabilities": [String: Any](),
            "workspaceFolders": [[
                "uri": rootURI,
                "name": rootName.isEmpty ? rootURI : rootName,
            ]],
        ]
        let result = try await request(method: "initialize", params: params)
        if let result = result as? [String: Any],
           let info = result["serverInfo"] as? [String: Any] {
            serverName = info["name"] as? String
        }
        try await notify(method: "initialized", params: [String: Any]())
        isReady = true
    }

    /// Graceful `shutdown` + `exit`, then asks the daemon to end the
    /// process. Safe to call when never started.
    func stop() async {
        guard let id = sessionID else { return }
        _ = try? await request(method: "shutdown", params: NSNull())
        try? await notify(method: "exit", params: NSNull())
        try? await client.closeLsp(id: id)
        sessionID = nil
        isReady = false
        eventsTask?.cancel()
        eventsTask = nil
        failPending(with: RemoteLspError.closed)
    }

    // MARK: - Document sync

    func didOpen(path: String, text: String) async throws {
        guard isReady else { throw RemoteLspError.notStarted }
        documentVersions[path] = 1
        try await notify(method: "textDocument/didOpen", params: [
            "textDocument": [
                "uri": RemoteURI.uri(forRemotePath: path),
                "languageId": RemoteLspConfiguration.languageID(forRemotePath: path),
                "version": 1,
                "text": text,
            ] as [String: Any],
        ])
    }

    func didChange(path: String, text: String) async throws {
        guard isReady else { throw RemoteLspError.notStarted }
        let version = (documentVersions[path] ?? 1) + 1
        documentVersions[path] = version
        try await notify(method: "textDocument/didChange", params: [
            "textDocument": [
                "uri": RemoteURI.uri(forRemotePath: path),
                "version": version,
            ] as [String: Any],
            "contentChanges": [["text": text]],
        ])
    }

    func didClose(path: String) async throws {
        guard isReady else { throw RemoteLspError.notStarted }
        documentVersions.removeValue(forKey: path)
        diagnosticsByPath.removeValue(forKey: path)
        try await notify(method: "textDocument/didClose", params: [
            "textDocument": ["uri": RemoteURI.uri(forRemotePath: path)],
        ])
    }

    // MARK: - Requests

    /// Completion at an LSP position (0-based line/character, matching
    /// the protocol; callers convert from editor coordinates).
    func completion(path: String, line: Int, character: Int) async throws -> [RemoteCompletionItem] {
        guard isReady else { throw RemoteLspError.notStarted }
        let result = try await request(method: "textDocument/completion", params: [
            "textDocument": ["uri": RemoteURI.uri(forRemotePath: path)],
            "position": ["line": line, "character": character],
        ])
        guard let result, !(result is NSNull) else { return [] }
        let rawItems: [[String: Any]]
        if let array = result as? [[String: Any]] {
            rawItems = array
        } else if let object = result as? [String: Any],
                  let items = object["items"] as? [[String: Any]] {
            rawItems = items
        } else {
            return []
        }
        return rawItems.compactMap { item in
            guard let label = item["label"] as? String else { return nil }
            let detail = (item["detail"] as? String)
                ?? ((item["documentation"] as? [String: Any])?["value"] as? String)
            return RemoteCompletionItem(label: label,
                                        insertText: item["insertText"] as? String,
                                        detail: detail)
        }
    }

    /// Diagnostics currently published for one remote document.
    func diagnostics(forPath path: String) -> [RemoteDiagnostic] {
        diagnosticsByPath[path] ?? []
    }

    // MARK: - JSON-RPC plumbing

    private func request(method: String, params: Any) async throws -> Any? {
        guard let sessionID else { throw RemoteLspError.notStarted }
        let id = nextRequestID
        nextRequestID += 1
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in
            pending[id] = continuation
            Task { [weak self] in
                do {
                    try await self?.send(["jsonrpc": "2.0", "id": id, "method": method, "params": params],
                                         sessionID: sessionID)
                } catch {
                    await self?.resumePending(id: id, throwing: error)
                }
            }
        }
    }

    private func notify(method: String, params: Any) async throws {
        guard let sessionID else { throw RemoteLspError.notStarted }
        try await send(["jsonrpc": "2.0", "method": method, "params": params], sessionID: sessionID)
    }

    private func send(_ message: [String: Any], sessionID: UInt64) async throws {
        let body = try JSONSerialization.data(withJSONObject: message)
        var frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        frame.append(body)
        guard let text = String(data: frame, encoding: .utf8) else {
            throw RemoteLspError.malformed("LSP frame is not UTF-8")
        }
        try await client.sendLspData(id: sessionID, data: text)
    }

    private func handleServerChunk(_ chunk: String) {
        inbound.append(Data(chunk.utf8))
        while let message = nextMessage() {
            handleMessage(message)
        }
    }

    /// Pulls one complete `Content-Length` framed message off the
    /// inbound buffer, or nil when more bytes are needed.
    private func nextMessage() -> [String: Any]? {
        let headerEnd = Data([13, 10, 13, 10])
        guard let headerRange = inbound.range(of: headerEnd) else { return nil }
        let headerString = String(data: inbound.subdata(in: 0..<headerRange.lowerBound), encoding: .ascii) ?? ""
        var contentLength: Int?
        for line in headerString.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "content-length" {
                contentLength = Int(parts[1].trimmingCharacters(in: .whitespaces))
            }
        }
        guard let length = contentLength else {
            // Unparseable header: drop through it rather than wedge.
            inbound.removeSubrange(0..<headerRange.upperBound)
            return nextMessage()
        }
        let bodyStart = headerRange.upperBound
        guard inbound.count >= bodyStart + length else { return nil }
        let body = inbound.subdata(in: bodyStart..<(bodyStart + length))
        inbound.removeSubrange(0..<(bodyStart + length))
        guard let parsed = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            failureMessage = "The language server sent a malformed message."
            return nil
        }
        return parsed
    }

    private func handleMessage(_ message: [String: Any]) {
        if let method = message["method"] as? String {
            if let id = message["id"] {
                // Server→client request: answer null so registration /
                // progress calls never stall the session.
                respond(id: id, result: NSNull())
                return
            }
            if method == "textDocument/publishDiagnostics" {
                handleDiagnostics(message["params"] as? [String: Any] ?? [:])
            }
            return
        }
        guard let id = (message["id"] as? NSNumber)?.intValue else { return }
        if let error = message["error"] as? [String: Any] {
            let text = (error["message"] as? String) ?? "Language server request failed."
            resumePending(id: id, throwing: RemoteLspError.server(text))
        } else {
            resumePending(id: id, returning: message["result"])
        }
    }

    private func respond(id: Any, result: Any) {
        guard let sessionID else { return }
        Task { [weak self] in
            try? await self?.send(["jsonrpc": "2.0", "id": id, "result": result], sessionID: sessionID)
        }
    }

    private func resumePending(id: Int, returning value: Any?) {
        pending.removeValue(forKey: id)?.resume(returning: value)
    }

    private func resumePending(id: Int, throwing error: Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func failPending(with error: Error) {
        let all = pending
        pending.removeAll()
        for continuation in all.values { continuation.resume(throwing: error) }
    }

    private func handleServerEnd() {
        if isReady {
            failureMessage = "The language server stopped. Reopen the workspace to restart it."
        }
        isReady = false
        sessionID = nil
        failPending(with: RemoteLspError.closed)
    }

    private func handleDiagnostics(_ params: [String: Any]) {
        guard let uri = params["uri"] as? String,
              let path = RemoteURI.remotePath(forURI: uri) else { return }
        let raw = (params["diagnostics"] as? [[String: Any]]) ?? []
        diagnosticsByPath[path] = raw.map { item in
            let range = (item["range"] as? [String: Any]) ?? [:]
            let start = (range["start"] as? [String: Any]) ?? [:]
            let end = (range["end"] as? [String: Any]) ?? [:]
            return RemoteDiagnostic(
                path: path,
                line: ((start["line"] as? NSNumber)?.intValue ?? 0) + 1,
                column: ((start["character"] as? NSNumber)?.intValue ?? 0) + 1,
                endLine: ((end["line"] as? NSNumber)?.intValue ?? 0) + 1,
                endColumn: ((end["character"] as? NSNumber)?.intValue ?? 0) + 1,
                severity: (item["severity"] as? NSNumber)?.intValue ?? 1,
                message: (item["message"] as? String) ?? "",
                source: item["source"] as? String)
        }
    }
}
