import Foundation

/// Task specification: the `.kestrel/tasks.json` file format, variable
/// substitution, and expansion of a task against the current editor
/// context (issue #25).
///
/// This is the Swift mirror of `kestrel_tasks::spec` in kestrel-core
/// (core #50, PR #187). The C ABI does not export the tasks surface
/// yet, so — like `EditorKeyCommands` and `LargeFilePolicy` before
/// it — the shell mirrors the pure logic here and swaps to the core
/// call when the ABI grows it, without touching the UI. Engine-side
/// execution stays in kestrel-core behind the exec protocol (see
/// `TaskRunner.swift`).
///
/// A tasks file looks like:
///
/// ```json
/// {
///   "version": 1,
///   "tasks": [
///     {
///       "label": "Python: Run",
///       "command": "python3",
///       "args": ["$FILE"],
///       "group": "run",
///       "env": { "PYTHONUNBUFFERED": "1" }
///     }
///   ]
/// }
/// ```
///
/// Only `label` and `command` are required; `args`, `cwd`, `env`, and
/// `group` all default sensibly when omitted. A bare top-level JSON
/// array of tasks is also accepted (see `parseTasksFile`).

/// The tasks-file format version written by this build. Mirrors
/// `TASKS_FILE_VERSION` in kestrel-core.
public let tasksFileVersion: UInt32 = 1

/// Maximum accepted tasks-file size in bytes. Tasks files are read
/// from disk — potentially from a freshly cloned, untrusted
/// repository — so parsing is hardened like every other
/// untrusted-input parser in Kestrel. One megabyte is orders of
/// magnitude beyond any real tasks file. Mirrors
/// `MAX_TASKS_FILE_BYTES`.
public let maxTasksFileBytes = 1024 * 1024

/// Location of the project tasks file, relative to the workspace
/// root. Mirrors `TASKS_FILE_REL_PATH`.
public let tasksFileRelativePath = ".kestrel/tasks.json"

/// Which kind of lifecycle step a task performs, for grouping in
/// menus (for example "Build" vs "Run" vs "Test" task pickers).
/// Mirrors `TaskGroup` (wire values are lowercase).
public enum TaskGroup: String, Codable, CaseIterable, Hashable {
    case build
    case run
    case test

    /// Menu section title for this group.
    public var sectionTitle: String {
        switch self {
        case .build: return "Build"
        case .run: return "Run"
        case .test: return "Test"
        }
    }
}

/// A single task definition, as written in `.kestrel/tasks.json` or
/// produced by `TaskDefaults`.
///
/// `command` and `args` are expanded against a `TaskContext` at run
/// time; the spec itself is stored verbatim.
public struct TaskSpec: Codable, Equatable, Hashable {
    /// Display name shown in task menus. Kept verbatim on expansion.
    public var label: String
    /// Program to run. May contain `$FILE`/`$ROOT`/`$LINE` variables.
    public var command: String
    /// Arguments passed to `command`. Each is variable-expanded.
    public var args: [String]
    /// Working directory for the task. `nil` means the workspace
    /// root. May contain variables; relative paths are interpreted
    /// by the executor relative to the workspace root.
    public var cwd: String?
    /// Extra environment variables for the task process; these
    /// override the inherited environment. Values are
    /// variable-expanded; keys are not.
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

    private enum CodingKeys: String, CodingKey {
        case label, command, args, cwd, env, group
    }

    /// Decoding mirrors the core's serde defaults: `label` and
    /// `command` are required (missing either fails the whole file,
    /// matching `parse_tasks_file`), every other field defaults when
    /// absent, and unknown fields are ignored.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        label = try container.decode(String.self, forKey: .label)
        command = try container.decode(String.self, forKey: .command)
        args = try container.decodeIfPresent([String].self, forKey: .args) ?? []
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        env = try container.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        group = try container.decodeIfPresent(TaskGroup.self, forKey: .group)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(command, forKey: .command)
        if !args.isEmpty {
            try container.encode(args, forKey: .args)
        }
        try container.encodeIfPresent(cwd, forKey: .cwd)
        if !env.isEmpty {
            try container.encode(env, forKey: .env)
        }
        try container.encodeIfPresent(group, forKey: .group)
    }

    /// Expands `$FILE`, `$ROOT`, and `$LINE` (and their `${...}`
    /// braced forms) in `command`, `args`, `cwd`, and `env` values
    /// against `context`. `label` and `env` keys are copied
    /// unchanged. Unknown variables are left verbatim; known
    /// variables with no value expand to the empty string.
    public func expand(_ context: TaskContext) -> ExpandedTask {
        func sub(_ value: String) -> String {
            substitute(value) { name in context.lookup(name) }
        }
        return ExpandedTask(
            label: label,
            command: sub(command),
            args: args.map(sub),
            cwd: cwd.map(sub),
            env: env.mapValues(sub),
            group: group
        )
    }

    /// One-line preview of the expanded command line, for menus and
    /// the run panel header ("./gradlew test").
    public var commandLinePreview: String {
        ([command] + args).joined(separator: " ")
    }
}

/// A `TaskSpec` after variable substitution, ready to execute. The
/// executor merges `env` over the inherited environment and resolves
/// a `nil` `cwd` to the workspace root.
public struct ExpandedTask: Equatable, Hashable {
    public var label: String
    public var command: String
    public var args: [String]
    public var cwd: String?
    public var env: [String: String]
    public var group: TaskGroup?
    /// Text fed to the child's stdin before EOF (the day's puzzle
    /// input, inlined by the run-config conversion — issue #31).
    /// `nil` for tasks from `.kestrel/tasks.json`, which carry no
    /// stdin in the v1 file format.
    public var stdin: String?
    /// Local file the `stdin` contents were read from (the run
    /// step's `stdin_file`). The live transport declares it in
    /// the core run plan so the core accepts the inlined
    /// contents as that file's stdin; the path itself never
    /// reaches the daemon. `nil` when the contents came from
    /// elsewhere (or there are none).
    public var stdinFile: String?
    /// Per-step deadline in milliseconds; `nil` means no daemon
    /// deadline (the client can still cancel).
    public var timeoutMs: UInt64?

    public init(
        label: String,
        command: String,
        args: [String] = [],
        cwd: String? = nil,
        env: [String: String] = [:],
        group: TaskGroup? = nil,
        stdin: String? = nil,
        stdinFile: String? = nil,
        timeoutMs: UInt64? = nil
    ) {
        self.label = label
        self.command = command
        self.args = args
        self.cwd = cwd
        self.env = env
        self.group = group
        self.stdin = stdin
        self.stdinFile = stdinFile
        self.timeoutMs = timeoutMs
    }

    public var commandLinePreview: String {
        ([command] + args).joined(separator: " ")
    }
}

/// Values available for `$VAR` substitution when a task runs.
///
/// | Variable | Meaning |
/// |---|---|
/// | `$FILE` | Path of the active editor file (relative to the root when known). Empty when no file is active. |
/// | `$ROOT` | Workspace root path. Empty when unknown. |
/// | `$LINE` | 1-based line number of the caret in the active file. Empty when unknown. |
///
/// Any other `$NAME` is left verbatim, so task definitions can pass
/// literal dollar amounts or environment-style tokens through
/// untouched. Mirrors `TaskContext`.
public struct TaskContext: Equatable {
    /// Active file path (`$FILE`), if any editor is focused.
    public var file: String?
    /// Workspace root path (`$ROOT`).
    public var root: String
    /// 1-based caret line (`$LINE`), if known.
    public var line: Int?

    public init(file: String? = nil, root: String, line: Int? = nil) {
        self.file = file
        self.root = root
        self.line = line
    }

    /// Resolves a variable name. Known names always resolve (to the
    /// empty string when unset); unknown names return `nil` so the
    /// caller can leave the token verbatim.
    func lookup(_ name: String) -> String? {
        switch name {
        case "FILE": return file ?? ""
        case "ROOT": return root
        case "LINE": return line.map(String.init) ?? ""
        default: return nil
        }
    }
}

/// The project tasks file (`.kestrel/tasks.json`).
public struct TasksFile: Codable, Equatable {
    /// Format version. Files without one are read as version 1;
    /// unknown fields are ignored so newer files degrade gracefully.
    public var version: UInt32
    /// The task definitions, in menu order.
    public var tasks: [TaskSpec]

    public init(version: UInt32 = tasksFileVersion, tasks: [TaskSpec]) {
        self.version = version
        self.tasks = tasks
    }

    private enum CodingKeys: String, CodingKey {
        case version, tasks
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(UInt32.self, forKey: .version) ?? tasksFileVersion
        tasks = try container.decode([TaskSpec].self, forKey: .tasks)
    }

    /// Serializes as pretty JSON suitable for writing to
    /// `.kestrel/tasks.json`. Round-trips through `parseTasksFile`.
    public func toJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = (try? encoder.encode(self)) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

/// Errors from `parseTasksFile`. Mirrors `ParseError`.
public enum TasksFileParseError: Error, Equatable {
    /// The input exceeded `maxTasksFileBytes`.
    case tooLarge(usize: Int)
    /// The input was not valid tasks-file JSON.
    case invalidJSON(String)
}

extension TasksFileParseError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .tooLarge(let count):
            return "Tasks file of \(count) bytes exceeds the \(maxTasksFileBytes)-byte limit."
        case .invalidJSON(let detail):
            return "Invalid tasks file: \(detail)"
        }
    }
}

/// Parses a `.kestrel/tasks.json` document.
///
/// Accepts both the canonical object form (`{"version": 1, "tasks":
/// [...]}`) and a bare top-level array of tasks (`[...]`), which is
/// convenient for hand-written files. Missing optional fields fall
/// back to their defaults; unknown fields are ignored. Inputs
/// larger than `maxTasksFileBytes` are rejected without being
/// parsed. Mirrors `parse_tasks_file`.
public func parseTasksFile(_ json: String) throws -> TasksFile {
    let byteCount = json.utf8.count
    guard byteCount <= maxTasksFileBytes else {
        throw TasksFileParseError.tooLarge(usize: byteCount)
    }
    guard let data = json.data(using: .utf8) else {
        throw TasksFileParseError.invalidJSON("not valid UTF-8")
    }
    let decoder = JSONDecoder()
    do {
        if json.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") {
            let tasks = try decoder.decode([TaskSpec].self, from: data)
            return TasksFile(tasks: tasks)
        }
        return try decoder.decode(TasksFile.self, from: data)
    } catch let error as TasksFileParseError {
        throw error
    } catch {
        throw TasksFileParseError.invalidJSON(error.localizedDescription)
    }
}

/// Replaces `$NAME` and `${NAME}` tokens (uppercase ASCII and `_`)
/// with values from `lookup`. Unknown tokens are left as-is.
///
/// Token rules (mirroring core `substitute_with`): `$NAME` where
/// `NAME` is a non-empty run of `[A-Z_]` (digits terminate the name),
/// or `${NAME}` up to the matching `}`. `lookup` returning a value
/// replaces the token; `nil` (or an empty unbraced name, or an
/// unterminated `${`) leaves the source text untouched.
public func substitute(_ template: String, lookup: (String) -> String?) -> String {
    let chars = Array(template)
    var out = String()
    out.reserveCapacity(chars.count)
    var i = 0
    func isNameChar(_ c: Character) -> Bool {
        (c >= "A" && c <= "Z") || c == "_"
    }
    while i < chars.count {
        if chars[i] != "$" {
            out.append(chars[i])
            i += 1
            continue
        }
        // chars[i] == "$"
        if i + 1 < chars.count && chars[i + 1] == "{" {
            if let close = chars[(i + 2)...].firstIndex(of: "}") {
                let name = String(chars[(i + 2)..<close])
                if let value = lookup(name) {
                    out += value
                } else {
                    out.append("$")
                    out.append("{")
                    out += name
                    out.append("}")
                }
                i = close + 1
            } else {
                out.append("$")
                i += 1
            }
        } else {
            let nameStart = i + 1
            var end = nameStart
            while end < chars.count && isNameChar(chars[end]) {
                end += 1
            }
            let name = String(chars[nameStart..<end])
            if !name.isEmpty, let value = lookup(name) {
                out += value
            } else {
                out.append("$")
                out += name
            }
            i = end > nameStart ? end : i + 1
        }
    }
    return out
}
