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
    var supportsEvaluateForHooks = false

    init(body: DAPValue?) {
        supportsConfigurationDoneRequest = body?["supportsConfigurationDoneRequest"]?.boolValue ?? false
        supportsTerminateRequest = body?["supportsTerminateRequest"]?.boolValue ?? false
        supportsConditionalBreakpoints = body?["supportsConditionalBreakpoints"]?.boolValue ?? false
        supportsHitConditionalBreakpoints = body?["supportsHitConditionalBreakpoints"]?.boolValue ?? false
        supportsEvaluateForHooks = body?["supportsEvaluateForHooks"]?.boolValue ?? false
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
