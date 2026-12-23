// Ported from core/crates/lsp/src/registry.rs
// Language-server registry: launch plans, root detection, probing, settings
// overrides and crash-restart health tracking.
import Foundation
import KestrelRemoteProto
import KestrelSettings

/// Launch languages, mirroring `kestrel-syntax`'s `Language` enum.
public enum Language: String, CaseIterable, Equatable, Hashable, Sendable {
    case swift = "Swift"
    case blood = "Blood"
    case rust = "Rust"
    case cpp = "C++"
    case c = "C"
    case python = "Python"
    case typeScript = "TypeScript"
    case tsx = "TSX"
    case java = "Java"

    public static let all: [Language] = [
        .swift, .blood, .rust, .cpp, .c, .python, .typeScript, .tsx, .java,
    ]

    public func name() -> String { rawValue }

    public static func fromExtension(_ ext: String) -> Language? {
        switch ext.lowercased() {
        case "swift": return .swift
        case "blood": return .blood
        case "rs": return .rust
        case "cc", "cpp", "cxx", "c++", "hpp", "hh", "hxx": return .cpp
        case "c", "h": return .c
        case "py", "pyi": return .python
        case "ts", "mts", "cts": return .typeScript
        case "tsx": return .tsx
        case "java": return .java
        default: return nil
        }
    }

    public static func fromPath(_ path: String) -> Language? {
        guard let ext = pathExtension(path) else { return nil }
        return fromExtension(ext)
    }
}

private func pathExtension(_ path: String) -> String? {
    let name: Substring
    if let slash = path.lastIndex(of: "/") {
        name = path[path.index(after: slash)...]
    } else {
        name = path[...]
    }
    guard let dot = name.lastIndex(of: ".") else { return nil }
    if dot == name.startIndex { return nil }
    let ext = name[name.index(after: dot)...]
    return String(ext)
}

func lspPathParent(_ path: String) -> String? {
    if path.isEmpty || path == "/" { return nil }
    guard let slash = path.lastIndex(of: "/") else { return "" }
    if slash == path.startIndex { return "/" }
    return String(path[..<slash])
}

func lspPathJoin(_ base: String, _ component: String) -> String {
    if base.isEmpty { return component }
    if base == "/" { return "/" + component }
    if base.hasSuffix("/") { return base + component }
    return base + "/" + component
}

func lspPathAncestors(_ path: String) -> [String] {
    var result: [String] = []
    var current = path
    while true {
        result.append(current)
        if current.isEmpty || current == "/" { break }
        guard let parent = lspPathParent(current) else { break }
        if parent == current { break }
        current = parent
        if current.isEmpty {
            result.append("")
            break
        }
    }
    return result
}

/// Marker checked when no language marker matches.
private let VCS_MARKER = ".git"

/// Line prefix the host probe script prints for each candidate executable.
public let PROBE_OUTPUT_PREFIX = "available:"

/// Shell script the host probe runs under `sh -c`.
private let PROBE_SCRIPT =
    "for c in \"$@\"; do if command -v \"$c\" >/dev/null 2>&1; then printf 'available:%s\\n' \"$c\"; fi; done"

private let CLANGD_ROOT_MARKERS: [String] = [
    "compile_commands.json", "CMakeLists.txt", "Makefile", "meson.build",
]

public enum ServerAvailability: Equatable, Sendable {
    case ready
    case awaitingUpstream
}

public struct ServerDefinition: Equatable {
    public let id: String
    public let language: Language
    public let languageIds: [String]
    public let commandCandidates: [String]
    public let defaultArgs: [String]
    public let rootMarkers: [String]
    public let strongRootMarkers: [String]
    public let workspaceDataSuffix: String
    public let initializationOptionsJSON: String
    public let configurationSection: String
    public let defaultConfigurationJSON: String
    public let availability: ServerAvailability

    public init(
        id: String,
        language: Language,
        languageIds: [String],
        commandCandidates: [String],
        defaultArgs: [String],
        rootMarkers: [String],
        strongRootMarkers: [String],
        workspaceDataSuffix: String,
        initializationOptionsJSON: String,
        configurationSection: String,
        defaultConfigurationJSON: String,
        availability: ServerAvailability
    ) {
        self.id = id
        self.language = language
        self.languageIds = languageIds
        self.commandCandidates = commandCandidates
        self.defaultArgs = defaultArgs
        self.rootMarkers = rootMarkers
        self.strongRootMarkers = strongRootMarkers
        self.workspaceDataSuffix = workspaceDataSuffix
        self.initializationOptionsJSON = initializationOptionsJSON
        self.configurationSection = configurationSection
        self.defaultConfigurationJSON = defaultConfigurationJSON
        self.availability = availability
    }

    public var isAvailable: Bool {
        availability == .ready && !commandCandidates.isEmpty
    }

    public func initializationOptions() -> LspJSON {
        if initializationOptionsJSON.isEmpty { return .null }
        return parseLSPJSON(initializationOptionsJSON) ?? .null
    }

    public func languageIdForPath(_ path: String) -> String? {
        guard let language = Language.fromPath(path), language == self.language else {
            return nil
        }
        if let ext = pathExtension(path), ext.lowercased() == "tsx",
            languageIds.contains("typescriptreact")
        {
            return "typescriptreact"
        }
        return languageIds.first
    }

    public func detectRoot(startDir: String, exists: (String) -> Bool) -> String {
        if let root = nearestWithMarker(
            startDir: startDir, markers: strongRootMarkers, exists: exists)
        {
            return root
        }
        return findRoot(startDir: startDir, markers: rootMarkers, exists: exists)
    }

    public func detectStrongRoot(startDir: String, exists: (String) -> Bool) -> String? {
        nearestWithMarker(startDir: startDir, markers: strongRootMarkers, exists: exists)
    }

    public func configuration(extra: LspJSON) -> LspJSON {
        let sectionExtra: LspJSON
        if case .object = extra, let picked = extra.value(forKey: configurationSection) {
            sectionExtra = picked
        } else {
            sectionExtra = extra
        }
        let defaults: LspJSON
        if defaultConfigurationJSON.isEmpty {
            defaults = .object([])
        } else {
            defaults = parseLSPJSON(defaultConfigurationJSON) ?? .object([])
        }
        let overlay: LspJSON = sectionExtra.isNull ? .object([]) : sectionExtra
        let merged = mergeJSON(base: defaults, overlay: overlay)
        return lspObject([(configurationSection, merged)])
    }

    public func buildLaunch(
        _ effective: EffectiveLanguageSettings?,
        root: String?
    ) -> LaunchPlan? {
        buildLaunchInner(
            effective: effective,
            root: root,
            configurationExtra: .null,
            probe: nil,
            available: nil
        )
    }

    public func buildLaunchWithProbe(
        _ effective: EffectiveLanguageSettings?,
        root: String?,
        probe: @escaping (String) -> Bool
    ) -> LaunchPlan? {
        buildLaunchInner(
            effective: effective,
            root: root,
            configurationExtra: .null,
            probe: probe,
            available: nil
        )
    }

    public func buildLaunchWithAvailability(
        _ effective: EffectiveLanguageSettings?,
        root: String?,
        available: [String]
    ) -> LaunchPlan? {
        buildLaunchInner(
            effective: effective,
            root: root,
            configurationExtra: .null,
            probe: nil,
            available: available
        )
    }

    public func probeExec() -> (program: String, args: [String])? {
        if !isAvailable { return nil }
        var args = ["-c", PROBE_SCRIPT, "sh"]
        args.append(contentsOf: commandCandidates)
        return ("sh", args)
    }

    public func availableFromProbeOutput(_ output: String) -> [String] {
        var reported: [String] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix(PROBE_OUTPUT_PREFIX) {
                reported.append(String(trimmed.dropFirst(PROBE_OUTPUT_PREFIX.count)))
            }
        }
        return commandCandidates.filter { reported.contains($0) }
    }

    public func probeRequest(_ effective: EffectiveLanguageSettings?) -> ProbeRequest? {
        if !isAvailable { return nil }
        if let effective, !effective.lspEnabled { return nil }
        let configuredCommand: String? = {
            guard let raw = effective?.lspCommand else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()
        let program: String?
        let args: [String]
        if configuredCommand != nil {
            program = nil
            args = []
        } else if let exec = probeExec() {
            program = exec.program
            args = exec.args
        } else {
            program = nil
            args = []
        }
        return ProbeRequest(
            serverId: id,
            language: language,
            candidates: commandCandidates,
            configuredCommand: configuredCommand,
            program: program,
            args: args
        )
    }

    public func buildLaunchWithConfiguration(
        _ effective: EffectiveLanguageSettings?,
        root: String?,
        configurationExtra: LspJSON
    ) -> LaunchPlan? {
        buildLaunchInner(
            effective: effective,
            root: root,
            configurationExtra: configurationExtra,
            probe: nil,
            available: nil
        )
    }

    private func buildLaunchInner(
        effective: EffectiveLanguageSettings?,
        root: String?,
        configurationExtra: LspJSON,
        probe: ((String) -> Bool)?,
        available: [String]?
    ) -> LaunchPlan? {
        if !isAvailable { return nil }
        if let effective, !effective.lspEnabled { return nil }
        let configuredCommand: String? = {
            guard let raw = effective?.lspCommand else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()
        let command: String
        let args: [String]
        if let configuredCommand {
            command = configuredCommand
            args = effective?.lspArgs ?? []
        } else {
            if let available {
                guard let candidate = commandCandidates.first(where: { available.contains($0) })
                else {
                    return nil
                }
                command = candidate
            } else if let probe {
                command = commandCandidates.first(where: { probe($0) }) ?? commandCandidates[0]
            } else {
                command = commandCandidates[0]
            }
            var builtArgs = defaultArgs
            if let effective {
                builtArgs.append(contentsOf: effective.lspArgs)
            }
            if !workspaceDataSuffix.isEmpty && !builtArgs.contains("-data") {
                if let root {
                    builtArgs.append("-data")
                    builtArgs.append(lspPathJoin(root, workspaceDataSuffix))
                }
            }
            args = builtArgs
        }
        return LaunchPlan(
            serverId: id,
            language: language,
            command: command,
            args: args,
            rootPath: root,
            initializationOptions: initializationOptions(),
            configuration: configuration(extra: configurationExtra),
            languageIds: languageIds
        )
    }
}

public struct ProbeRequest: Equatable, Sendable {
    public var serverId: String
    public var language: Language
    public var candidates: [String]
    public var configuredCommand: String?
    public var program: String?
    public var args: [String]

    public init(
        serverId: String,
        language: Language,
        candidates: [String],
        configuredCommand: String?,
        program: String?,
        args: [String]
    ) {
        self.serverId = serverId
        self.language = language
        self.candidates = candidates
        self.configuredCommand = configuredCommand
        self.program = program
        self.args = args
    }
}

public struct LaunchPlan: Equatable {
    public var serverId: String
    public var language: Language
    public var command: String
    public var args: [String]
    public var rootPath: String?
    public var initializationOptions: LspJSON
    public var configuration: LspJSON
    public var languageIds: [String]

    public init(
        serverId: String,
        language: Language,
        command: String,
        args: [String],
        rootPath: String?,
        initializationOptions: LspJSON,
        configuration: LspJSON,
        languageIds: [String]
    ) {
        self.serverId = serverId
        self.language = language
        self.command = command
        self.args = args
        self.rootPath = rootPath
        self.initializationOptions = initializationOptions
        self.configuration = configuration
        self.languageIds = languageIds
    }

    public func initializeParams(capabilities: ClientCapabilities) -> InitializeParams {
        var rootUri: String?
        var workspaceFolders: [WorkspaceFolder]?
        if let root = rootPath {
            let uriString = pathToFileUri(root)
            if isValidLspUri(uriString) {
                rootUri = uriString
                let trimmed =
                    root == "/"
                    ? root : root.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                var name = "workspace"
                if root != "/", let last = trimmed.split(separator: "/").last {
                    name = String(last)
                }
                if root == "/" { name = "workspace" }
                workspaceFolders = [WorkspaceFolder(uri: uriString, name: name)]
            }
        }
        return InitializeParams(
            processId: nil,
            rootUri: rootUri,
            rootPath: nil,
            initializationOptions: initializationOptions.isNull ? nil : initializationOptions,
            capabilities: capabilities,
            trace: nil,
            workspaceFolders: workspaceFolders,
            clientInfo: ClientInfo(name: "kestrel", version: "0.1.0"),
            locale: nil
        )
    }
}

private func mergeJSON(base: LspJSON, overlay: LspJSON) -> LspJSON {
    guard case .object(let baseMembers) = base, case .object(let overlayMembers) = overlay else {
        return overlay
    }
    var members = baseMembers
    for member in overlayMembers {
        if member.value.isNull {
            members.removeAll { $0.key == member.key }
        } else if let index = members.firstIndex(where: { $0.key == member.key }) {
            let existing = members[index].value
            members[index] = JSONMember(
                key: member.key,
                value: mergeJSON(base: existing, overlay: member.value)
            )
        } else {
            members.append(member)
        }
    }
    return .object(members)
}

public func findRoot(startDir: String, markers: [String], exists: (String) -> Bool) -> String {
    if let root = nearestWithMarker(startDir: startDir, markers: markers, exists: exists) {
        return root
    }
    if let root = nearestWithMarker(startDir: startDir, markers: [VCS_MARKER], exists: exists) {
        return root
    }
    return startDir
}

private func nearestWithMarker(
    startDir: String,
    markers: [String],
    exists: (String) -> Bool
) -> String? {
    if markers.isEmpty { return nil }
    for ancestor in lspPathAncestors(startDir) {
        for marker in markers {
            if exists(lspPathJoin(ancestor, marker)) {
                return ancestor
            }
        }
    }
    return nil
}

public struct ServerRegistry: Equatable {
    public let definitions: [ServerDefinition]

    public init(definitions: [ServerDefinition]) {
        self.definitions = definitions
    }

    public static func builtin() -> ServerRegistry {
        ServerRegistry(definitions: [
            ServerDefinition(
                id: "sourcekit-lsp",
                language: .swift,
                languageIds: ["swift"],
                commandCandidates: ["sourcekit-lsp"],
                defaultArgs: [],
                rootMarkers: ["Package.swift"],
                strongRootMarkers: [],
                workspaceDataSuffix: "",
                initializationOptionsJSON: "",
                configurationSection: "sourcekit-lsp",
                defaultConfigurationJSON: "",
                availability: .ready
            ),
            ServerDefinition(
                id: "blood",
                language: .blood,
                languageIds: [],
                commandCandidates: [],
                defaultArgs: [],
                rootMarkers: [],
                strongRootMarkers: [],
                workspaceDataSuffix: "",
                initializationOptionsJSON: "",
                configurationSection: "blood",
                defaultConfigurationJSON: "",
                availability: .awaitingUpstream
            ),
            ServerDefinition(
                id: "rust-analyzer",
                language: .rust,
                languageIds: ["rust"],
                commandCandidates: ["rust-analyzer"],
                defaultArgs: [],
                rootMarkers: ["Cargo.toml", "rust-toolchain.toml", "rust-toolchain"],
                strongRootMarkers: [],
                workspaceDataSuffix: "",
                initializationOptionsJSON: "",
                configurationSection: "rust-analyzer",
                defaultConfigurationJSON: "",
                availability: .ready
            ),
            ServerDefinition(
                id: "clangd",
                language: .cpp,
                languageIds: ["cpp"],
                commandCandidates: ["clangd"],
                defaultArgs: [],
                rootMarkers: CLANGD_ROOT_MARKERS,
                strongRootMarkers: [],
                workspaceDataSuffix: "",
                initializationOptionsJSON: "{\"clangdFileStatus\":true}",
                configurationSection: "clangd",
                defaultConfigurationJSON: "",
                availability: .ready
            ),
            ServerDefinition(
                id: "clangd",
                language: .c,
                languageIds: ["c"],
                commandCandidates: ["clangd"],
                defaultArgs: [],
                rootMarkers: CLANGD_ROOT_MARKERS,
                strongRootMarkers: [],
                workspaceDataSuffix: "",
                initializationOptionsJSON: "{\"clangdFileStatus\":true}",
                configurationSection: "clangd",
                defaultConfigurationJSON: "",
                availability: .ready
            ),
            ServerDefinition(
                id: "basedpyright",
                language: .python,
                languageIds: ["python"],
                commandCandidates: ["basedpyright-langserver", "pyright-langserver"],
                defaultArgs: ["--stdio"],
                rootMarkers: ["pyproject.toml", "pyrightconfig.json", "setup.py", "Pipfile"],
                strongRootMarkers: [],
                workspaceDataSuffix: "",
                initializationOptionsJSON: "",
                configurationSection: "pyright",
                defaultConfigurationJSON: "",
                availability: .ready
            ),
            ServerDefinition(
                id: "typescript-language-server",
                language: .typeScript,
                languageIds: ["typescript", "typescriptreact"],
                commandCandidates: ["typescript-language-server"],
                defaultArgs: ["--stdio"],
                rootMarkers: ["tsconfig.json", "jsconfig.json", "package.json"],
                strongRootMarkers: [],
                workspaceDataSuffix: "",
                initializationOptionsJSON: "",
                configurationSection: "typescript",
                defaultConfigurationJSON: "",
                availability: .ready
            ),
            ServerDefinition(
                id: "typescript-language-server",
                language: .tsx,
                languageIds: ["typescriptreact"],
                commandCandidates: ["typescript-language-server"],
                defaultArgs: ["--stdio"],
                rootMarkers: ["tsconfig.json", "jsconfig.json", "package.json"],
                strongRootMarkers: [],
                workspaceDataSuffix: "",
                initializationOptionsJSON: "",
                configurationSection: "typescript",
                defaultConfigurationJSON: "",
                availability: .ready
            ),
            ServerDefinition(
                id: "jdtls",
                language: .java,
                languageIds: ["java"],
                commandCandidates: ["jdtls"],
                defaultArgs: [],
                rootMarkers: ["build.gradle", "build.gradle.kts", "pom.xml", "gradlew"],
                strongRootMarkers: ["settings.gradle", "settings.gradle.kts"],
                workspaceDataSuffix: ".gradle/jdtls-workspace",
                initializationOptionsJSON: "",
                configurationSection: "java",
                defaultConfigurationJSON:
                    "{\"format\":{\"enabled\":true},\"completion\":{\"enabled\":true},\"signatureHelp\":{\"enabled\":true},\"configuration\":{\"updateBuildConfiguration\":\"automatic\"},\"saveActions\":{\"organizeImports\":false}}",
                availability: .ready
            ),
        ])
    }

    public func forLanguage(_ language: Language) -> ServerDefinition? {
        definitions.first { $0.language == language }
    }

    public func forLanguageId(_ languageId: String) -> ServerDefinition? {
        definitions.first { $0.languageIds.contains(languageId) }
    }

    public func forPath(_ path: String) -> ServerDefinition? {
        guard let language = Language.fromPath(path) else { return nil }
        return forLanguage(language)
    }

    public func rootForFile(_ file: String) -> String {
        let start = lspPathParent(file) ?? ""
        guard let definition = forPath(file) else { return start }
        return definition.detectRoot(
            startDir: start, exists: { FileManager.default.fileExists(atPath: $0) })
    }

    public func launchForPath(
        _ path: String,
        settings: Settings,
        exists: (String) -> Bool
    ) -> LaunchPlan? {
        guard let definition = forPath(path) else { return nil }
        let start = lspPathParent(path) ?? ""
        let root = definition.detectRoot(startDir: start, exists: exists)
        let effective = settings.forLanguage(definition.language.name())
        return definition.buildLaunch(effective, root: root)
    }

    public func launchForPathWithProbe(
        _ path: String,
        settings: Settings,
        exists: (String) -> Bool,
        probe: @escaping (String) -> Bool
    ) -> LaunchPlan? {
        guard let definition = forPath(path) else { return nil }
        let start = lspPathParent(path) ?? ""
        let root = definition.detectRoot(startDir: start, exists: exists)
        let effective = settings.forLanguage(definition.language.name())
        return definition.buildLaunchWithProbe(effective, root: root, probe: probe)
    }

    public func launchForPathWithAvailability(
        _ path: String,
        settings: Settings,
        exists: (String) -> Bool,
        available: [String]
    ) -> LaunchPlan? {
        guard let definition = forPath(path) else { return nil }
        let start = lspPathParent(path) ?? ""
        let root = definition.detectRoot(startDir: start, exists: exists)
        let effective = settings.forLanguage(definition.language.name())
        return definition.buildLaunchWithAvailability(effective, root: root, available: available)
    }
}

public struct RestartPolicy: Equatable, Sendable {
    public var maxRestarts: UInt32
    public var window: Duration
    public var backoffBase: Duration
    public var backoffMax: Duration
    public var stableAfter: Duration

    public init(
        maxRestarts: UInt32 = 3,
        window: Duration = .seconds(60),
        backoffBase: Duration = .seconds(1),
        backoffMax: Duration = .seconds(30),
        stableAfter: Duration = .seconds(60)
    ) {
        self.maxRestarts = maxRestarts
        self.window = window
        self.backoffBase = backoffBase
        self.backoffMax = backoffMax
        self.stableAfter = stableAfter
    }

    public static let `default` = RestartPolicy()

    private func durationNanoseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        let seconds = components.seconds
        let attoseconds = components.attoseconds
        if seconds < 0 || (seconds == 0 && attoseconds < 0) { return 0 }
        let (scaled, overflow) = UInt64(seconds).multipliedReportingOverflow(by: 1_000_000_000)
        if overflow { return UInt64.max }
        let extra = attoseconds > 0 ? UInt64(attoseconds) / 1_000_000_000 : 0
        let (total, addOverflow) = scaled.addingReportingOverflow(extra)
        return addOverflow ? UInt64.max : total
    }

    private func durationFromNanoseconds(_ nanoseconds: UInt64) -> Duration {
        if nanoseconds <= UInt64(Int64.max) {
            return .nanoseconds(Int64(nanoseconds))
        }
        let seconds = nanoseconds / 1_000_000_000
        let remainder = nanoseconds % 1_000_000_000
        if seconds <= UInt64(Int64.max) {
            return Duration(
                secondsComponent: Int64(seconds),
                attosecondsComponent: Int64(remainder * 1_000_000_000)
            )
        }
        return .seconds(Int64.max)
    }

    public func backoffDelay(attempt: UInt32) -> Duration {
        let factor = UInt64(1) << UInt64(min(attempt, 31))
        let baseNs = durationNanoseconds(backoffBase)
        let capNs = durationNanoseconds(backoffMax)
        if baseNs == 0 { return .zero }
        if baseNs >= capNs { return backoffMax }
        if factor > capNs / baseNs { return backoffMax }
        return durationFromNanoseconds(baseNs * factor)
    }

    public func allowsRestart(restartsInWindow: UInt32) -> Bool {
        restartsInWindow < maxRestarts
    }
}

public enum ServerHealth: Equatable, Sendable {
    case stopped
    case starting
    case ready
    case restarting(attempt: UInt32, delay: Duration)
    case failed(restartsInWindow: UInt32)
}

public enum RestartDecision: Equatable, Sendable {
    case stop
    case restart(attempt: UInt32, delay: Duration)
    case giveUp
}

public struct ServerHealthTracker {
    public let policy: RestartPolicy
    public private(set) var health: ServerHealth = .stopped
    private var restartTimes: [Duration] = []
    private var startedAt: Duration?
    public private(set) var totalRestarts: UInt32 = 0

    public init(policy: RestartPolicy = .default) {
        self.policy = policy
    }

    public func restartsInWindow(_ now: Duration) -> UInt32 {
        var count: UInt32 = 0
        for timestamp in restartTimes {
            if now - timestamp < policy.window {
                count = count &+ 1
            }
        }
        return count
    }

    public mutating func onStarting(_ now: Duration) {
        startedAt = now
        health = .starting
    }

    public mutating func onReady(_ now: Duration) {
        if startedAt == nil {
            startedAt = now
        }
        health = .ready
    }

    public mutating func onExit(_ now: Duration, intentional: Bool) -> RestartDecision {
        let start = startedAt
        startedAt = nil
        if intentional {
            health = .stopped
            restartTimes.removeAll()
            return .stop
        }
        if let start, now - start >= policy.stableAfter {
            restartTimes.removeAll()
        }
        pruneWindow(now)
        let spent = UInt32(restartTimes.count)
        if !policy.allowsRestart(restartsInWindow: spent) {
            health = .failed(restartsInWindow: spent)
            return .giveUp
        }
        let delay = policy.backoffDelay(attempt: spent)
        let attempt = spent + 1
        restartTimes.append(now)
        let (nextTotal, overflow) = totalRestarts.addingReportingOverflow(1)
        totalRestarts = overflow ? UInt32.max : nextTotal
        health = .restarting(attempt: attempt, delay: delay)
        return .restart(attempt: attempt, delay: delay)
    }

    private mutating func pruneWindow(_ now: Duration) {
        while let first = restartTimes.first {
            if now - first >= policy.window {
                restartTimes.removeFirst()
            } else {
                break
            }
        }
    }
}
