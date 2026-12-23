// Ported from core/crates/tasks/src/spec.rs
// Task specification: `.kestrel/tasks.json` file format, variable substitution,
// and expansion of a task against the current editor context.
import Foundation

/// The tasks-file format version written by this build.
public let TASKS_FILE_VERSION: UInt32 = 1

/// Maximum accepted tasks-file size in bytes.
public let MAX_TASKS_FILE_BYTES: Int = 1024 * 1024

/// Location of the project tasks file, relative to the workspace root.
public let TASKS_FILE_REL_PATH: String = ".kestrel/tasks.json"

/// Which kind of lifecycle step a task performs.
public enum TaskGroup: String, CaseIterable, Equatable, Hashable, Sendable {
    case build
    case run
    case test
}

/// A single task definition, as written in `.kestrel/tasks.json` or produced
/// by the built-in defaults.
public struct TaskSpec: Equatable, Sendable {
    /// Display name shown in task menus. Kept verbatim on expansion.
    public var label: String
    /// Program to run. May contain `$FILE`/`$ROOT`/`$LINE` variables.
    public var command: String
    /// Arguments passed to `command`. Each is variable-expanded.
    public var args: [String]
    /// Working directory for the task. `nil` means the workspace root.
    public var cwd: String?
    /// Extra environment variables for the task process.
    public var env: [String: String]
    /// Lifecycle group, or `nil` for an ungrouped utility task.
    public var group: TaskGroup?

    public init(
        label: String,
        command: String,
        args: [String] = [],
        cwd: String? = nil,
        env: [String: String] = [:],
        group: TaskGroup? = nil
    ) {
        self.label = label
        self.command = command
        self.args = args
        self.cwd = cwd
        self.env = env
        self.group = group
    }

    /// Expands `$FILE`, `$ROOT`, and `$LINE` in `command`, `args`, `cwd`, and
    /// `env` values against `ctx`. Labels and env keys are copied unchanged.
    public func expand(_ ctx: TaskContext) -> ExpandedTask {
        let sub: (String) -> String = { s in
            substituteWith(s) { name in ctx.lookup(name) }
        }
        var expandedEnv: [String: String] = [:]
        for (key, value) in env {
            expandedEnv[key] = sub(value)
        }
        return ExpandedTask(
            label: label,
            command: sub(command),
            args: args.map(sub),
            cwd: cwd.map(sub),
            env: expandedEnv,
            group: group
        )
    }
}

/// A `TaskSpec` after variable substitution, ready to execute.
public struct ExpandedTask: Equatable, Sendable {
    public var label: String
    public var command: String
    public var args: [String]
    public var cwd: String?
    public var env: [String: String]
    public var group: TaskGroup?

    public init(
        label: String,
        command: String,
        args: [String] = [],
        cwd: String? = nil,
        env: [String: String] = [:],
        group: TaskGroup? = nil
    ) {
        self.label = label
        self.command = command
        self.args = args
        self.cwd = cwd
        self.env = env
        self.group = group
    }
}

/// Values available for `$VAR` substitution when a task runs.
public struct TaskContext: Equatable, Sendable {
    /// Active file path (`$FILE`), if any editor is focused.
    public var file: String?
    /// Workspace root path (`$ROOT`).
    public var root: String
    /// 1-based caret line (`$LINE`), if known.
    public var line: UInt32?

    public init(file: String? = nil, root: String = "", line: UInt32? = nil) {
        self.file = file
        self.root = root
        self.line = line
    }

    /// A context anchored at `root`, with no active file or line.
    public init(root: String) {
        self.file = nil
        self.root = root
        self.line = nil
    }

    /// Sets the active file (`$FILE`).
    public func withFile(_ file: String) -> TaskContext {
        var copy = self
        copy.file = file
        return copy
    }

    /// Sets the 1-based caret line (`$LINE`).
    public func withLine(_ line: UInt32) -> TaskContext {
        var copy = self
        copy.line = line
        return copy
    }

    /// Resolves a variable name. Known names always resolve (to the empty
    /// string when unset); unknown names return `nil`.
    func lookup(_ name: String) -> String? {
        switch name {
        case "FILE":
            return file ?? ""
        case "ROOT":
            return root
        case "LINE":
            return line.map(String.init) ?? ""
        default:
            return nil
        }
    }
}

/// The project tasks file (`.kestrel/tasks.json`).
public struct TasksFile: Equatable, Sendable {
    /// Format version. Files without one are read as version 1.
    public var version: UInt32
    /// The task definitions, in menu order.
    public var tasks: [TaskSpec]

    public init(version: UInt32 = TASKS_FILE_VERSION, tasks: [TaskSpec]) {
        self.version = version
        self.tasks = tasks
    }

    /// Serializes as pretty JSON suitable for writing to `.kestrel/tasks.json`.
    public func toJSON() -> String {
        var out = "{\n"
        out += "  \"version\": \(version),\n"
        out += "  \"tasks\": ["
        if tasks.isEmpty {
            out += "]\n"
        } else {
            out += "\n"
            for (idx, task) in tasks.enumerated() {
                out += formatTaskSpec(task, indent: 4)
                if idx + 1 < tasks.count {
                    out += ","
                }
                out += "\n"
            }
            out += "  ]\n"
        }
        out += "}"
        return out
    }
}

private func jsonEscape(_ s: String) -> String {
    var out = "\""
    for scalar in s.unicodeScalars {
        switch scalar.value {
        case 0x22: out += "\\\""
        case 0x5C: out += "\\\\"
        case 0x08: out += "\\b"
        case 0x0C: out += "\\f"
        case 0x0A: out += "\\n"
        case 0x0D: out += "\\r"
        case 0x09: out += "\\t"
        case 0x00...0x1F:
            let hex = String(scalar.value, radix: 16, uppercase: false)
            out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
        default:
            out.unicodeScalars.append(scalar)
        }
    }
    out += "\""
    return out
}

private func formatTaskSpec(_ task: TaskSpec, indent: Int) -> String {
    let pad = String(repeating: " ", count: indent)
    let innerPad = String(repeating: " ", count: indent + 2)
    var out = pad + "{\n"
    out += innerPad + "\"label\": " + jsonEscape(task.label) + ",\n"
    out += innerPad + "\"command\": " + jsonEscape(task.command)
    if !task.args.isEmpty {
        out += ",\n" + innerPad + "\"args\": [\n"
        for (i, arg) in task.args.enumerated() {
            out += innerPad + "  " + jsonEscape(arg)
            if i + 1 < task.args.count { out += "," }
            out += "\n"
        }
        out += innerPad + "]"
    }
    if let cwd = task.cwd {
        out += ",\n" + innerPad + "\"cwd\": " + jsonEscape(cwd)
    }
    if !task.env.isEmpty {
        out += ",\n" + innerPad + "\"env\": {\n"
        let keys = task.env.keys.sorted {
            $0.utf8.lexicographicallyPrecedes($1.utf8)
        }
        for (i, key) in keys.enumerated() {
            out += innerPad + "  " + jsonEscape(key) + ": " + jsonEscape(task.env[key] ?? "")
            if i + 1 < keys.count { out += "," }
            out += "\n"
        }
        out += innerPad + "}"
    }
    if let group = task.group {
        out += ",\n" + innerPad + "\"group\": " + jsonEscape(group.rawValue)
    }
    out += "\n" + pad + "}"
    return out
}

/// Errors from `parseTasksFile`.
public enum ParseError: Error, CustomStringConvertible {
    /// The input exceeded `MAX_TASKS_FILE_BYTES`.
    case tooLarge(Int)
    /// The input was not valid tasks-file JSON.
    case json(String)

    public var description: String {
        switch self {
        case .tooLarge(let n):
            return "tasks file of \(n) bytes exceeds limit"
        case .json(let message):
            return "invalid tasks file: \(message)"
        }
    }
}

private func jsonError(_ message: String) -> ParseError {
    .json(message)
}

private func jsonUInt32(_ value: Any) -> UInt32? {
    guard let number = value as? NSNumber else { return nil }
    // Reject booleans, which JSONSerialization represents as NSNumber too.
    if type(of: number) == type(of: NSNumber(value: true)) { return nil }
    let d = number.doubleValue
    guard d >= 0, d <= Double(UInt32.max), d == d.rounded() else { return nil }
    return UInt32(d)
}

private func parseTaskSpec(_ value: Any) throws -> TaskSpec {
    guard let obj = value as? [String: Any] else {
        throw jsonError("task entry must be an object")
    }
    guard let label = obj["label"] as? String else {
        throw jsonError("task label must be a string")
    }
    guard let command = obj["command"] as? String else {
        throw jsonError("task command must be a string")
    }
    var args: [String] = []
    if let rawArgs = obj["args"] {
        guard let arr = rawArgs as? [Any] else {
            throw jsonError("task args must be an array")
        }
        for item in arr {
            guard let s = item as? String else {
                throw jsonError("task args must contain strings")
            }
            args.append(s)
        }
    }
    var cwd: String? = nil
    if let rawCwd = obj["cwd"] {
        if rawCwd is NSNull {
            cwd = nil
        } else if let s = rawCwd as? String {
            cwd = s
        } else {
            throw jsonError("task cwd must be a string")
        }
    }
    var env: [String: String] = [:]
    if let rawEnv = obj["env"] {
        guard let dict = rawEnv as? [String: Any] else {
            throw jsonError("task env must be an object")
        }
        for (key, val) in dict {
            guard let s = val as? String else {
                throw jsonError("task env values must be strings")
            }
            env[key] = s
        }
    }
    var group: TaskGroup? = nil
    if let rawGroup = obj["group"] {
        if rawGroup is NSNull {
            group = nil
        } else if let s = rawGroup as? String {
            guard let parsed = TaskGroup(rawValue: s) else {
                throw jsonError("unknown task group `\(s)`")
            }
            group = parsed
        } else {
            throw jsonError("task group must be a string")
        }
    }
    return TaskSpec(label: label, command: command, args: args, cwd: cwd, env: env, group: group)
}

/// Parses one `TaskSpec` JSON object (a single entry, without the
/// tasks-file wrapper or array). Used by the live task runner bridge.
public func parseTaskSpecJSON(_ json: String) throws -> TaskSpec {
    let byteCount = json.utf8.count
    if byteCount > MAX_TASKS_FILE_BYTES {
        throw ParseError.tooLarge(byteCount)
    }
    let root: Any
    do {
        root = try JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
    } catch {
        throw ParseError.json(error.localizedDescription)
    }
    return try parseTaskSpec(root)
}

/// Parses a `.kestrel/tasks.json` document.
public func parseTasksFile(_ json: String) throws -> TasksFile {
    let byteCount = json.utf8.count
    if byteCount > MAX_TASKS_FILE_BYTES {
        throw ParseError.tooLarge(byteCount)
    }
    let data = Data(json.utf8)
    let root: Any
    do {
        root = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    } catch {
        throw ParseError.json(error.localizedDescription)
    }
    let trimmed = json.drop(while: { $0.isWhitespace })
    if trimmed.first == "[" {
        guard let arr = root as? [Any] else {
            throw ParseError.json("expected an array of tasks")
        }
        let tasks = try arr.map(parseTaskSpec)
        return TasksFile(tasks: tasks)
    }
    guard let obj = root as? [String: Any] else {
        throw ParseError.json("expected a tasks file object")
    }
    var version = TASKS_FILE_VERSION
    if let rawVersion = obj["version"] {
        guard let v = jsonUInt32(rawVersion) else {
            throw ParseError.json("tasks file version must be an unsigned integer")
        }
        version = v
    }
    guard let rawTasks = obj["tasks"] else {
        throw ParseError.json("missing field `tasks`")
    }
    guard let arr = rawTasks as? [Any] else {
        throw ParseError.json("`tasks` must be an array")
    }
    let tasks = try arr.map(parseTaskSpec)
    return TasksFile(version: version, tasks: tasks)
}

/// Replaces `$NAME` and `${NAME}` tokens (uppercase ASCII and `_`) with values
/// from `vars`. Unknown tokens are left as-is.
public func substitute(_ template: String, vars: [String: String]) -> String {
    substituteWith(template) { name in vars[name] }
}

/// The shared substitution scanner behind `substitute` and `TaskSpec.expand`.
func substituteWith(_ template: String, lookup: (String) -> String?) -> String {
    let bytes = Array(template.utf8)
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var i = 0
    while i < bytes.count {
        if bytes[i] != 0x24 {  // '$'
            let start = i
            while i < bytes.count && bytes[i] != 0x24 {
                i += 1
            }
            out.append(contentsOf: bytes[start..<i])
            continue
        }
        // bytes[i] == '$'
        if i + 1 < bytes.count && bytes[i + 1] == 0x7B {  // '{'
            // Find matching '}' in the remaining bytes.
            var close: Int? = nil
            var j = i + 2
            while j < bytes.count {
                if bytes[j] == 0x7D {
                    close = j
                    break
                }
                j += 1
            }
            if let close {
                let nameBytes = bytes[(i + 2)..<close]
                let name = String(decoding: nameBytes, as: UTF8.self)
                if let v = lookup(name) {
                    out.append(contentsOf: v.utf8)
                } else {
                    out.append(0x24)
                    out.append(0x7B)
                    out.append(contentsOf: nameBytes)
                    out.append(0x7D)
                }
                i = close + 1
            } else {
                out.append(0x24)
                i += 1
            }
        } else {
            let nameStart = i + 1
            var end = nameStart
            while end < bytes.count
                && ((bytes[end] >= 0x41 && bytes[end] <= 0x5A) || bytes[end] == 0x5F)
            {
                end += 1
            }
            let nameBytes = bytes[nameStart..<end]
            let name = String(decoding: nameBytes, as: UTF8.self)
            if !name.isEmpty, let v = lookup(name) {
                out.append(contentsOf: v.utf8)
            } else {
                out.append(0x24)
                out.append(contentsOf: nameBytes)
            }
            i = end == nameStart ? i + 1 : end
        }
    }
    return String(decoding: out, as: UTF8.self)
}
