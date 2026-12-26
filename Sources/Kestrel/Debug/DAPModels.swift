import Foundation

// Typed DAP payloads used by the debug session model and UI (issue #194).
// Each parser is tolerant of missing optional fields (older/newer adapters)
// and ignores unknown fields, matching DAP's additive body contract.

/// Where execution stopped, resolved to a host path.
struct DebugLocation: Equatable, Sendable {
    /// Host path (never a local device path for remote workspaces).
    var path: String
    /// 1-based line (DAP `linesStartAt1: true`).
    var line: Int
    /// 1-based column when reported.
    var column: Int?
}

/// Resolves a DAP source path against the host workspace root. Absolute
/// paths pass through unchanged; `file://` URIs are decoded to their path;
/// relative paths join the root. Never touches the local filesystem.
enum DebugHostPathResolver {
    static func resolve(path rawPath: String, workspaceRoot: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("file://") {
            guard let decoded = RemoteURI.remotePath(forURI: trimmed), !decoded.isEmpty else {
                return nil
            }
            return normalize(decoded)
        }
        let expanded: String
        if trimmed.hasPrefix("~/") {
            // The daemon host's home differs from the device; resolve
            // relative to the workspace root only for plain relative
            // paths. `~/` is left as-is for the host adapter to interpret.
            return normalize(trimmed)
        } else if trimmed.hasPrefix("/") {
            expanded = trimmed
        } else {
            expanded = join(workspaceRoot, trimmed)
        }
        return normalize(expanded)
    }

    private static func join(_ base: String, _ relative: String) -> String {
        if base.isEmpty { return relative }
        if base.hasSuffix("/") { return base + relative }
        return base + "/" + relative
    }

    /// Collapses `.`/`..` segments and duplicate slashes without touching
    /// the filesystem (host paths only; never resolves symlinks locally).
    static func normalize(_ path: String) -> String {
        let absolute = path.hasPrefix("/")
        if absolute == false, path.hasPrefix("~/") { return path }
        var parts: [String] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if let last = parts.last, last != ".." {
                    parts.removeLast()
                } else if !absolute {
                    parts.append("..")
                }
                continue
            }
            parts.append(String(component))
        }
        let joined = parts.joined(separator: "/")
        return absolute ? "/" + joined : joined
    }
}

/// Adapter capabilities advertised in the `initialize` response.
struct DAPCapabilities: Equatable, Sendable {
    var supportsConfigurationDoneRequest = false
    var supportsTerminateRequest = false
    var supportsConditionalBreakpoints = false
    var supportsHitConditionalBreakpoints = false
    var supportsLogPoints = false
    var supportsEvaluateForHooks = false
    var supportsExceptionInfoRequest = false
    var supportsRestartRequest = false
    var supportsRestartFrame = false
    var supportsSetVariable = false
    var supportsStepBack = false

    init(body: DAPValue?) {
        supportsConfigurationDoneRequest = body?["supportsConfigurationDoneRequest"]?.boolValue ?? false
        supportsTerminateRequest = body?["supportsTerminateRequest"]?.boolValue ?? false
        supportsConditionalBreakpoints = body?["supportsConditionalBreakpoints"]?.boolValue ?? false
        supportsHitConditionalBreakpoints = body?["supportsHitConditionalBreakpoints"]?.boolValue ?? false
        supportsLogPoints = body?["supportsLogPoints"]?.boolValue ?? false
        supportsEvaluateForHooks = body?["supportsEvaluateForHooks"]?.boolValue ?? false
        supportsExceptionInfoRequest = body?["supportsExceptionInfoRequest"]?.boolValue ?? false
        supportsRestartRequest = body?["supportsRestartRequest"]?.boolValue ?? false
        supportsRestartFrame = body?["supportsRestartFrame"]?.boolValue ?? false
        supportsSetVariable = body?["supportsSetVariable"]?.boolValue ?? false
        supportsStepBack = body?["supportsStepBack"]?.boolValue ?? false
    }
}

struct DAPThread: Equatable, Identifiable, Sendable {
    var id: Int
    var name: String

    static func list(from body: DAPValue?) -> [DAPThread] {
        guard let items = body?["threads"]?.arrayValue else { return [] }
        return items.compactMap { item in
            guard let id = item["id"]?.intValue else { return nil }
            return DAPThread(id: id, name: item["name"]?.stringValue ?? "Thread \(id)")
        }
    }
}

struct DAPSource: Equatable, Sendable {
    var name: String?
    var path: String?
}

struct DAPStackFrame: Equatable, Identifiable, Sendable {
    var id: Int
    var name: String
    var source: DAPSource?
    var line: Int
    var column: Int?

    static func list(from body: DAPValue?) -> [DAPStackFrame] {
        guard let items = body?["stackFrames"]?.arrayValue else { return [] }
        return items.compactMap { item in
            guard let id = item["id"]?.intValue else { return nil }
            let sourceValue = item["source"]
            let source = sourceValue.flatMap { value -> DAPSource? in
                let path = value["path"]?.stringValue
                let name = value["name"]?.stringValue
                guard path != nil || name != nil else { return nil }
                return DAPSource(name: name, path: path)
            }
            return DAPStackFrame(
                id: id,
                name: item["name"]?.stringValue ?? "Frame \(id)",
                source: source,
                line: item["line"]?.intValue ?? 1,
                column: item["column"]?.intValue)
        }
    }
}

struct DAPScope: Equatable, Identifiable, Sendable {
    var name: String
    var variablesReference: Int
    var expensive: Bool

    var id: String { "\(name):\(variablesReference)" }

    static func list(from body: DAPValue?) -> [DAPScope] {
        guard let items = body?["scopes"]?.arrayValue else { return [] }
        return items.compactMap { item in
            guard let name = item["name"]?.stringValue else { return nil }
            return DAPScope(
                name: name,
                variablesReference: item["variablesReference"]?.intValue ?? 0,
                expensive: item["expensive"]?.boolValue ?? false)
        }
    }
}

struct DAPVariable: Equatable, Sendable {
    var name: String
    var value: String
    var type: String?
    var variablesReference: Int

    var hasChildren: Bool { variablesReference > 0 }

    static func list(from body: DAPValue?) -> [DAPVariable] {
        guard let items = body?["variables"]?.arrayValue else { return [] }
        return items.compactMap { item in
            guard let name = item["name"]?.stringValue else { return nil }
            return DAPVariable(
                name: name,
                value: item["value"]?.stringValue ?? "",
                type: item["type"]?.stringValue,
                variablesReference: item["variablesReference"]?.intValue ?? 0)
        }
    }
}

struct DAPBreakpoint: Equatable, Sendable {
    var id: Int?
    var verified: Bool
    var line: Int?
    var message: String?

    static func list(from body: DAPValue?) -> [DAPBreakpoint] {
        guard let items = body?["breakpoints"]?.arrayValue else { return [] }
        return items.map { item in
            DAPBreakpoint(
                id: item["id"]?.intValue,
                verified: item["verified"]?.boolValue ?? false,
                line: item["line"]?.intValue,
                message: item["message"]?.stringValue)
        }
    }
}

struct DAPStoppedEvent: Equatable, Sendable {
    var reason: String
    var threadID: Int?
    var allThreadsStopped: Bool
    var description: String?

    init(body: DAPValue?) {
        reason = body?["reason"]?.stringValue ?? "pause"
        threadID = body?["threadId"]?.intValue
        allThreadsStopped = body?["allThreadsStopped"]?.boolValue ?? false
        description = body?["description"]?.stringValue
    }
}

struct DAPExitedEvent: Equatable, Sendable {
    var exitCode: Int
    init(body: DAPValue?) {
        exitCode = body?["exitCode"]?.intValue ?? 0
    }
}


// MARK: - Console, evaluate, watch, exception info (phase 2)

/// Which stream produced one debug-console line.
enum DAPConsoleStream: String, Equatable, Sendable {
    /// DAP `output` event with category `stdout` (debuggee standard output).
    case stdout
    /// DAP `output` event with category `stderr` (debuggee standard error).
    case stderr
    /// DAP `output` events with category `console` (adapter messages) or
    /// Kestrel's own console echoes/results.
    case console
    /// The debug adapter process's own stderr, forwarded by the daemon as
    /// `dap_stderr` frames (not part of the DAP protocol stream).
    case adapter
}

struct DAPConsoleLine: Identifiable, Equatable, Sendable {
    let id: Int
    var stream: DAPConsoleStream
    var text: String
}

/// Parsed DAP `output` event body.
struct DAPOutputEvent: Equatable, Sendable {
    var stream: DAPConsoleStream
    var output: String

    init(body: DAPValue?) {
        let category = body?["category"]?.stringValue?.lowercased() ?? "stdout"
        switch category {
        case "stdout": stream = .stdout
        case "stderr": stream = .stderr
        default: stream = .console
        }
        output = body?["output"]?.stringValue ?? ""
    }
}

/// Outcome of a DAP `evaluate` request (console `repl` input or a watch
/// expression). Failures are values (shown inline), not thrown.
struct DAPEvaluateOutcome: Equatable, Sendable {
    var expression: String
    var result: String?
    var type: String?
    var variablesReference: Int = 0
    var error: String?

    init(expression: String, body: DAPValue?) {
        self.expression = expression
        result = body?["result"]?.stringValue
        type = body?["type"]?.stringValue
        variablesReference = body?["variablesReference"]?.intValue ?? 0
    }

    init(expression: String, error: String) {
        self.expression = expression
        self.error = error
    }

    var isSuccess: Bool { error == nil }
}

/// One user watch expression and its latest evaluated value (phase 2).
struct DAPWatch: Identifiable, Equatable, Sendable {
    var expression: String
    var result: String?
    var type: String?
    var error: String?
    var isLoading = false

    var id: String { expression }
    var displayValue: String {
        if let error { return error }
        if let result { return result }
        return isLoading ? "…" : "not evaluated"
    }
}

/// Parsed DAP `exceptionInfo` body (fetched only when the adapter
/// advertises `supportsExceptionInfoRequest` and stopped for an exception).
struct DAPExceptionInfo: Equatable, Sendable {
    var exceptionID: String
    var description: String?
    var breakMode: String?
    var detailMessage: String?

    init(body: DAPValue?) {
        exceptionID = body?["exceptionId"]?.stringValue ?? ""
        description = body?["description"]?.stringValue
        breakMode = body?["breakMode"]?.stringValue
        detailMessage = body?["details"]?["message"]?.stringValue
    }
}
