import Foundation

/// Why a `.kestrel/launch.json` file or launch configuration could not be
/// used (issue #194). Messages are user-facing.
enum LaunchConfigError: Error, Equatable, LocalizedError {
    case invalidJSON(String)
    case missingName
    case missingType
    case unsupportedRequest(String)
    case unsupportedType(String)
    case missingAdapter(String)
    case missingProgram
    case missingActiveFile

    var errorDescription: String? {
        switch self {
        case .invalidJSON(let detail):
            return "Invalid `.kestrel/launch.json`: \(detail)"
        case .missingName:
            return "A launch configuration needs a non-empty \"name\"."
        case .missingType:
            return "A launch configuration needs a non-empty \"type\"."
        case .unsupportedRequest(let request):
            return "Unsupported launch request “\(request)”: use \"launch\" or \"attach\"."
        case .unsupportedType(let type):
            return "No debug adapter is known for type “\(type)”. Set \"adapter\" (the adapter program) in `.kestrel/launch.json`."
        case .missingAdapter(let type):
            return "Launch type “\(type)” needs an \"adapter\" program in `.kestrel/launch.json`."
        case .missingProgram:
            return "The launch configuration has no \"program\" to debug."
        case .missingActiveFile:
            return "Open a file to debug: this configuration uses ${file}."
        }
    }
}

/// One entry of `.kestrel/launch.json` (`configurations[]`), compatible
/// with the subset VS Code launch files use:
/// `name`, `type`, `request` (`launch`/`attach`), `program`, `args`, `cwd`,
/// `env`, plus Kestrel extensions `adapter`/`adapterArgs` selecting the
/// debug adapter executable on the host. `${workspaceRoot}`, `${file}`,
/// `${fileBasename}`, and `${fileDirname}` expand against the open remote
/// workspace and active document at start time.
struct LaunchConfiguration: Codable, Equatable, Sendable, Identifiable {
    var name: String
    var type: String
    var request: String
    var program: String
    var args: [String]
    var cwd: String?
    var env: [String: String]
    /// Adapter executable on the host (overrides the type default).
    var adapter: String?
    /// Arguments for `adapter` when `adapter` is set.
    var adapterArgs: [String]?

    var id: String { "\(name)|\(type)|\(request)|\(program)" }

    init(
        name: String,
        type: String = "lldb",
        request: String = "launch",
        program: String = "${file}",
        args: [String] = [],
        cwd: String? = "${workspaceRoot}",
        env: [String: String] = [:],
        adapter: String? = nil,
        adapterArgs: [String]? = nil
    ) {
        self.name = name
        self.type = type
        self.request = request
        self.program = program
        self.args = args
        self.cwd = cwd
        self.env = env
        self.adapter = adapter
        self.adapterArgs = adapterArgs
    }

    enum CodingKeys: String, CodingKey {
        case name, type, request, program, args, cwd, env, adapter, adapterArgs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        type = try container.decodeIfPresent(String.self, forKey: .type) ?? ""
        request = try container.decodeIfPresent(String.self, forKey: .request) ?? "launch"
        program = try container.decodeIfPresent(String.self, forKey: .program) ?? "${file}"
        args = try container.decodeIfPresent([String].self, forKey: .args) ?? []
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        env = try container.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        adapter = try container.decodeIfPresent(String.self, forKey: .adapter)
        adapterArgs = try container.decodeIfPresent([String].self, forKey: .adapterArgs)
    }

    // MARK: - File parsing

    private struct LaunchFile: Decodable {
        var configurations: [LaunchConfiguration]
    }

    /// Parses `.kestrel/launch.json` bytes into validated configurations.
    static func parse(_ data: String) throws -> [LaunchConfiguration] {
        let decoded: LaunchFile
        do {
            decoded = try JSONDecoder().decode(LaunchFile.self, from: Data(data.utf8))
        } catch let error as DecodingError {
            throw LaunchConfigError.invalidJSON(Self.describe(error))
        } catch {
            throw LaunchConfigError.invalidJSON(error.localizedDescription)
        }
        for configuration in decoded.configurations {
            if configuration.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw LaunchConfigError.missingName
            }
            if configuration.type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw LaunchConfigError.missingType
            }
        }
        return decoded.configurations
    }

    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, _):
            return "missing field “\(key.stringValue)”"
        case .typeMismatch(_, let context):
            return "wrong type for \(context.codingPath.map(\.stringValue).joined(separator: "."))"
        case .valueNotFound(_, let context):
            return "missing value for \(context.codingPath.map(\.stringValue).joined(separator: "."))"
        case .dataCorrupted(let context):
            return context.debugDescription
        @unknown default:
            return error.localizedDescription
        }
    }

    // MARK: - Built-in default

    /// One built-in configuration so debugging works without a launch
    /// file: `xcrun lldb-dap` on a macOS host, launching the active file.
    /// The picker explains the remote-host requirement; a non-macOS host
    /// or missing lldb-dap fails visibly in the debug panel (spawn error)
    /// instead of silently doing nothing, and `.kestrel/launch.json` can
    /// supply any adapter executable.
    static let builtInConfigurations: [LaunchConfiguration] = [
        LaunchConfiguration(
            name: "Debug Active File (lldb-dap)",
            type: "lldb",
            request: "launch",
            program: "${file}",
            args: [],
            cwd: "${workspaceRoot}",
            env: [:]),
    ]

    static let builtInExplanation =
        "Built-in: runs `xcrun lldb-dap` on the remote host for Swift/C/C++ files. "
        + "The host needs Xcode or lldb-dap installed; add a `.kestrel/launch.json` "
        + "to choose another adapter or program."

    // MARK: - Resolution

    /// Expands a path/argv template against the workspace and active file.
    static func substitute(
        _ template: String,
        workspaceRoot: String,
        activeFile: String?
    ) -> String {
        var result = template
        result = result.replacingOccurrences(of: "${workspaceRoot}", with: workspaceRoot)
        if let activeFile {
            result = result.replacingOccurrences(of: "${file}", with: activeFile)
            let base = (activeFile as NSString).lastPathComponent
            result = result.replacingOccurrences(of: "${fileBasename}", with: base)
            let dir = (activeFile as NSString).deletingLastPathComponent
            result = result.replacingOccurrences(of: "${fileDirname}", with: dir)
        }
        return result
    }

    /// Resolves this configuration into an adapter spawn + DAP
    /// `launch`/`attach` arguments. `workspaceRoot` and `activeFile` are
    /// host paths (never local device paths). No filesystem access.
    func resolve(
        workspaceRoot: String,
        activeFile: String?
    ) -> Result<ResolvedDebugLaunch, LaunchConfigError> {
        let trimmedType = type.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRequest = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedRequest == "launch" || trimmedRequest == "attach" else {
            return .failure(.unsupportedRequest(trimmedRequest))
        }
        func expand(_ template: String) -> String {
            Self.substitute(
                template, workspaceRoot: workspaceRoot, activeFile: activeFile)
        }
        if usesActiveFile(program) || args.contains(where: usesActiveFile)
            || (cwd.map(usesActiveFile) ?? false)
            || env.values.contains(where: usesActiveFile),
            activeFile == nil
        {
            return .failure(.missingActiveFile)
        }
        let resolvedProgram = expand(program)
        guard !resolvedProgram.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.missingProgram)
        }
        let resolvedArgs = args.map(expand)
        let resolvedCwd = cwd.map(expand)
        let resolvedEnv = env.mapValues(expand)
        let adapterProgram: String
        let resolvedAdapterArgs: [String]
        if let adapter, !adapter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            adapterProgram = expand(adapter)
            resolvedAdapterArgs = (adapterArgs ?? []).map(expand)
        } else {
            switch trimmedType.lowercased() {
            case "lldb", "swift", "cpp", "c", "objc", "objective-c":
                adapterProgram = "xcrun"
                resolvedAdapterArgs = ["lldb-dap"]
            case "fake":
                return .failure(.missingAdapter(trimmedType))
            default:
                return .failure(.unsupportedType(trimmedType))
            }
        }
        let adapterID: String
        if trimmedType.lowercased() == "fake" {
            adapterID = "fake"
        } else if trimmedType.lowercased() == "lldb" || trimmedType.lowercased() == "swift"
            || trimmedType.lowercased() == "cpp" || trimmedType.lowercased() == "c"
        {
            adapterID = "lldb"
        } else {
            adapterID = trimmedType
        }
        return .success(
            ResolvedDebugLaunch(
                name: name,
                request: trimmedRequest,
                adapterID: adapterID,
                adapterProgram: adapterProgram,
                adapterArgs: resolvedAdapterArgs,
                workspaceRoot: workspaceRoot,
                program: resolvedProgram,
                args: resolvedArgs,
                cwd: resolvedCwd ?? workspaceRoot,
                env: resolvedEnv))
    }

    private func usesActiveFile(_ template: String) -> Bool {
        template.contains("${file}") || template.contains("${fileBasename}")
            || template.contains("${fileDirname}")
    }
}

/// A launch configuration resolved to concrete host values, ready to
/// spawn an adapter and send the DAP `launch`/`attach` request.
struct ResolvedDebugLaunch: Equatable, Sendable {
    var name: String
    var request: String
    var adapterID: String
    var adapterProgram: String
    var adapterArgs: [String]
    var workspaceRoot: String
    var program: String
    var args: [String]
    var cwd: String
    var env: [String: String]

    /// DAP `launch`/`attach` request arguments.
    var launchArguments: DAPValue {
        var object: [String: DAPValue] = [
            "program": .string(program),
            "args": .strings(args),
            "cwd": .string(cwd),
        ]
        if !env.isEmpty {
            object["env"] = .stringMap(env)
        }
        return .object(object)
    }
}
