import Foundation
import KestrelTestSupport
// Ported from core/crates/lsp/src/registry.rs
import XCTest

@testable import KestrelLsp

final class RegistryTests: XCTestCase {
    private func existsFrom(_ paths: [String]) -> (String) -> Bool {
        let set = Set(paths)
        return { set.contains($0) }
    }

    // core/crates/lsp/src/registry.rs::builtin_covers_all_languages_once
    func testBuiltinCoversAllLanguagesOnce() {
        let registry = ServerRegistry.builtin()
        XCTAssertEqual(registry.definitions.count, Language.all.count)
        for language in Language.all {
            let definition = registry.forLanguage(language)
            XCTAssertNotNil(definition, "no definition for \(language.name())")
            XCTAssertEqual(definition?.language, language)
        }
        for (index, definition) in registry.definitions.enumerated() {
            XCTAssertEqual(definition.language, Language.all[index])
        }
    }

    // core/crates/lsp/src/registry.rs::blood_is_an_unavailable_tbd_slot
    func testBloodIsAnUnavailableTBDSlot() {
        let registry = ServerRegistry.builtin()
        let blood = registry.forLanguage(.blood)!
        XCTAssertEqual(blood.availability, .awaitingUpstream)
        XCTAssertFalse(blood.isAvailable)
        XCTAssertNil(blood.buildLaunch(nil, root: "/ws"))
        let settings = EngineSettings()
        XCTAssertNil(
            registry.launchForPath("/ws/main.blood", settings: settings, exists: { _ in true }))
    }

    // core/crates/lsp/src/registry.rs::default_commands_and_args_per_language
    func testDefaultCommandsAndArgsPerLanguage() {
        let registry = ServerRegistry.builtin()
        let cases: [(Language, String, [String])] = [
            (.swift, "sourcekit-lsp", []),
            (.rust, "rust-analyzer", []),
            (.cpp, "clangd", []),
            (.c, "clangd", []),
            (.python, "basedpyright-langserver", ["--stdio"]),
            (.typeScript, "typescript-language-server", ["--stdio"]),
            (.tsx, "typescript-language-server", ["--stdio"]),
            (.java, "jdtls", ["-data", "/ws/.gradle/jdtls-workspace"]),
        ]
        for (language, command, args) in cases {
            let definition = registry.forLanguage(language)!
            let plan = definition.buildLaunch(nil, root: "/ws")
            XCTAssertEqual(plan?.command, command, language.name())
            XCTAssertEqual(plan?.args, args, language.name())
            XCTAssertEqual(plan?.language, language)
        }
        XCTAssertEqual(registry.forLanguage(.c)!.id, registry.forLanguage(.cpp)!.id)
        XCTAssertEqual(
            registry.forLanguage(.python)!.commandCandidates,
            ["basedpyright-langserver", "pyright-langserver"]
        )
    }

    // core/crates/lsp/src/registry.rs::language_lookup_by_id_and_path
    func testLanguageLookupByIDAndPath() {
        let registry = ServerRegistry.builtin()
        XCTAssertEqual(registry.forLanguageId("cpp")?.language, .cpp)
        XCTAssertEqual(registry.forLanguageId("c")?.language, .c)
        XCTAssertEqual(registry.forLanguageId("typescriptreact")?.language, .typeScript)
        XCTAssertNil(registry.forLanguageId("objective-c"))
        XCTAssertEqual(registry.forPath("a/b/main.rs")?.language, .rust)
        XCTAssertNil(registry.forPath("a/b/Makefile"))

        let ts = registry.forLanguage(.typeScript)!
        XCTAssertEqual(ts.languageIdForPath("src/app.ts"), "typescript")
        XCTAssertNil(ts.languageIdForPath("src/main.rs"))
        let tsx = registry.forLanguage(.tsx)!
        XCTAssertEqual(tsx.languageIdForPath("src/app.tsx"), "typescriptreact")
        XCTAssertEqual(tsx.languageIdForPath("src/app.TSX"), "typescriptreact")
        XCTAssertNil(tsx.languageIdForPath("src/app.ts"))
        XCTAssertEqual(registry.forPath("src/app.tsx")?.language, .tsx)
        let java = registry.forLanguage(.java)!
        XCTAssertEqual(java.languageIdForPath("Day01.java"), "java")
        XCTAssertEqual(registry.forLanguageId("java")?.language, .java)
        XCTAssertEqual(registry.forPath("src/main/java/aoc/day01/Day01.java")?.language, .java)
    }

    // core/crates/lsp/src/registry.rs::settings_disable_and_command_override
    func testSettingsDisableAndCommandOverride() {
        let registry = ServerRegistry.builtin()
        let rust = registry.forLanguage(.rust)!

        let disabled = EngineSettings(lsp: EngineLspSettings(enabled: false))
        let effective = disabled.forLanguage("rust")
        XCTAssertNil(rust.buildLaunch(effective, root: nil))

        var langDisabled = EngineSettings()
        langDisabled.languages["rust"] = EngineLanguageOverride(
            lsp: EngineLspOverride(enabled: false))
        XCTAssertNil(rust.buildLaunch(langDisabled.forLanguage("rust"), root: nil))
        let swift = registry.forLanguage(.swift)!
        XCTAssertNotNil(swift.buildLaunch(langDisabled.forLanguage("swift"), root: nil))

        var custom = EngineSettings()
        custom.languages["python"] = EngineLanguageOverride(
            lsp: EngineLspOverride(
                command: "my-pyright",
                args: ["--custom"]
            ))
        let python = registry.forLanguage(.python)!
        let plan = python.buildLaunch(custom.forLanguage("python"), root: nil)
        XCTAssertEqual(plan?.command, "my-pyright")
        XCTAssertEqual(plan?.args, ["--custom"])
    }

    // core/crates/lsp/src/registry.rs::settings_extra_args_append_to_defaults_without_command_override
    func testSettingsExtraArgsAppendToDefaultsWithoutCommandOverride() {
        let registry = ServerRegistry.builtin()
        let ts = registry.forLanguage(.typeScript)!
        var settings = EngineSettings()
        settings.languages["typescript"] = EngineLanguageOverride(
            lsp: EngineLspOverride(
                args: ["--logVerbosity", "verbose"]
            ))
        let plan = ts.buildLaunch(settings.forLanguage("typescript"), root: nil)
        XCTAssertEqual(plan?.command, "typescript-language-server")
        XCTAssertEqual(plan?.args, ["--stdio", "--logVerbosity", "verbose"])
    }

    // core/crates/lsp/src/registry.rs::probe_picks_first_available_candidate
    func testProbePicksFirstAvailableCandidate() {
        let registry = ServerRegistry.builtin()
        let python = registry.forLanguage(.python)!
        var plan = python.buildLaunchWithProbe(nil, root: nil) { $0 == "pyright-langserver" }
        XCTAssertEqual(plan?.command, "pyright-langserver")
        XCTAssertEqual(plan?.args, ["--stdio"])
        plan = python.buildLaunchWithProbe(nil, root: nil) { _ in false }
        XCTAssertEqual(plan?.command, "basedpyright-langserver")

        var settings = EngineSettings()
        settings.languages["python"] = EngineLanguageOverride(
            lsp: EngineLspOverride(command: "configured"))
        let effective = settings.forLanguage("python")
        plan = python.buildLaunchWithProbe(effective, root: nil) { _ in false }
        XCTAssertEqual(plan?.command, "configured")
    }

    // core/crates/lsp/src/registry.rs::availability_constrains_launch_and_missing_server_yields_none
    func testAvailabilityConstrainsLaunchAndMissingServerYieldsNone() {
        let registry = ServerRegistry.builtin()
        let python = registry.forLanguage(.python)!
        var plan = python.buildLaunchWithAvailability(
            nil, root: nil, available: ["pyright-langserver"])
        XCTAssertEqual(plan?.command, "pyright-langserver")
        XCTAssertEqual(plan?.args, ["--stdio"])
        plan = python.buildLaunchWithAvailability(
            nil,
            root: nil,
            available: ["pyright-langserver", "basedpyright-langserver"]
        )
        XCTAssertEqual(plan?.command, "basedpyright-langserver")
        XCTAssertNil(python.buildLaunchWithAvailability(nil, root: nil, available: []))
        XCTAssertNil(
            python.buildLaunchWithAvailability(nil, root: nil, available: ["unrelated-tool"]))

        let java = registry.forLanguage(.java)!
        plan = java.buildLaunchWithAvailability(nil, root: "/ws", available: ["jdtls"])
        XCTAssertEqual(plan?.command, "jdtls")
        XCTAssertTrue(plan?.args.contains("-data") == true)
        XCTAssertNil(java.buildLaunchWithAvailability(nil, root: "/ws", available: []))
        XCTAssertNotNil(java.buildLaunch(nil, root: "/ws"))

        var settings = EngineSettings()
        settings.languages["java"] = EngineLanguageOverride(
            lsp: EngineLspOverride(command: "/opt/jdtls/bin/jdtls"))
        plan = java.buildLaunchWithAvailability(
            settings.forLanguage("java"), root: nil, available: [])
        XCTAssertEqual(plan?.command, "/opt/jdtls/bin/jdtls")

        var disabled = EngineSettings()
        disabled.languages["java"] = EngineLanguageOverride(lsp: EngineLspOverride(enabled: false))
        XCTAssertNil(
            java.buildLaunchWithAvailability(
                disabled.forLanguage("java"),
                root: nil,
                available: ["jdtls"]
            ))

        let blood = registry.forLanguage(.blood)!
        XCTAssertNil(blood.buildLaunchWithAvailability(nil, root: nil, available: ["blood"]))
    }

    // core/crates/lsp/src/registry.rs::probe_exec_shape_and_output_parsing
    func testProbeExecShapeAndOutputParsing() {
        let registry = ServerRegistry.builtin()
        let python = registry.forLanguage(.python)!
        let exec = python.probeExec()!
        XCTAssertEqual(exec.program, "sh")
        XCTAssertEqual(exec.args[0], "-c")
        XCTAssertEqual(exec.args[2], "sh")
        XCTAssertFalse(exec.args[1].contains("basedpyright-langserver"))
        XCTAssertFalse(exec.args[1].contains("pyright-langserver"))
        XCTAssertEqual(Array(exec.args[3...]), ["basedpyright-langserver", "pyright-langserver"])
        XCTAssertTrue(exec.args[1].contains("command -v"))
        XCTAssertTrue(exec.args[1].contains(PROBE_OUTPUT_PREFIX))

        let output =
            "available:pyright-langserver\nnoise line\navailable:basedpyright-langserver\navailable:pyright-langserver\n"
        XCTAssertEqual(
            python.availableFromProbeOutput(output),
            ["basedpyright-langserver", "pyright-langserver"]
        )
        XCTAssertTrue(python.availableFromProbeOutput("").isEmpty)
        XCTAssertTrue(python.availableFromProbeOutput("/usr/bin/basedpyright-langserver\n").isEmpty)
        XCTAssertTrue(python.availableFromProbeOutput("available:clangd\n").isEmpty)
        XCTAssertEqual(
            python.availableFromProbeOutput("  available:pyright-langserver  \n"),
            ["pyright-langserver"]
        )
        let blood = registry.forLanguage(.blood)!
        XCTAssertNil(blood.probeExec())
        XCTAssertTrue(blood.availableFromProbeOutput("available:blood\n").isEmpty)
    }

    // core/crates/lsp/src/registry.rs::probe_request_skips_probe_for_configured_command
    func testProbeRequestSkipsProbeForConfiguredCommand() {
        let registry = ServerRegistry.builtin()
        let java = registry.forLanguage(.java)!
        var request = java.probeRequest(nil)!
        XCTAssertEqual(request.serverId, "jdtls")
        XCTAssertEqual(request.language, .java)
        XCTAssertEqual(request.candidates, ["jdtls"])
        XCTAssertNil(request.configuredCommand)
        XCTAssertEqual(request.program, "sh")
        XCTAssertEqual(request.args.first, "-c")

        var settings = EngineSettings()
        settings.languages["java"] = EngineLanguageOverride(
            lsp: EngineLspOverride(
                command: "  /opt/jdtls/bin/jdtls  "
            ))
        request = java.probeRequest(settings.forLanguage("java"))!
        XCTAssertEqual(request.configuredCommand, "/opt/jdtls/bin/jdtls")
        XCTAssertNil(request.program)
        XCTAssertTrue(request.args.isEmpty)
        XCTAssertEqual(request.candidates, ["jdtls"])

        var disabled = EngineSettings()
        disabled.languages["java"] = EngineLanguageOverride(lsp: EngineLspOverride(enabled: false))
        XCTAssertNil(java.probeRequest(disabled.forLanguage("java")))
        XCTAssertNil(registry.forLanguage(.blood)!.probeRequest(nil))
    }

    // core/crates/lsp/src/registry.rs::launch_for_path_with_probe_and_availability
    func testLaunchForPathWithProbeAndAvailability() {
        let registry = ServerRegistry.builtin()
        let settings = EngineSettings()
        var exists = existsFrom(["/ws/build.gradle.kts", "/ws/settings.gradle.kts"])
        let javaFile = "/ws/src/main/java/aoc/day01/Day01.java"
        var plan = registry.launchForPathWithProbe(javaFile, settings: settings, exists: exists) {
            $0 == "jdtls"
        }
        XCTAssertEqual(plan?.command, "jdtls")
        XCTAssertEqual(plan?.rootPath, "/ws")
        plan = registry.launchForPathWithProbe(javaFile, settings: settings, exists: exists) { _ in
            false
        }
        XCTAssertEqual(plan?.command, "jdtls")
        XCTAssertNil(
            registry.launchForPathWithAvailability(
                javaFile, settings: settings, exists: exists, available: []))
        plan = registry.launchForPathWithAvailability(
            javaFile,
            settings: settings,
            exists: exists,
            available: ["jdtls"]
        )
        XCTAssertEqual(plan?.command, "jdtls")

        exists = existsFrom(["/app/pyproject.toml"])
        plan = registry.launchForPathWithAvailability(
            "/app/app/mod.py",
            settings: settings,
            exists: exists,
            available: ["pyright-langserver"]
        )
        XCTAssertEqual(plan?.command, "pyright-langserver")
        XCTAssertNil(
            registry.launchForPathWithAvailability(
                "/ws/README.md",
                settings: settings,
                exists: exists,
                available: ["jdtls"]
            ))
        XCTAssertNil(
            registry.launchForPathWithProbe(
                "/ws/main.blood",
                settings: settings,
                exists: exists
            ) { _ in true })
    }

    // core/crates/lsp/src/registry.rs::initialization_options_per_server
    func testInitializationOptionsPerServer() {
        let registry = ServerRegistry.builtin()
        for language in Language.all {
            let definition = registry.forLanguage(language)!
            let plan = definition.buildLaunch(nil, root: nil)
            let expected = definition.initializationOptions()
            if let plan {
                XCTAssertEqual(plan.initializationOptions, expected, language.name())
            }
        }
        let cppOptions = registry.forLanguage(.cpp)!.initializationOptions()
        XCTAssertEqual(cppOptions["clangdFileStatus"].asBool, true)
        XCTAssertTrue(registry.forLanguage(.swift)!.initializationOptions().isNull)
    }

    // core/crates/lsp/src/registry.rs::configuration_merges_section_values
    func testConfigurationMergesSectionValues() {
        let registry = ServerRegistry.builtin()
        let ra = registry.forLanguage(.rust)!
        var config = ra.configuration(
            extra: parseLSPJSON(
                """
                {"rust-analyzer": {"check": {"command": "clippy"}, "cargo": {"features": "all"}}}
                """)!)
        XCTAssertEqual(config["rust-analyzer"]["check"]["command"].asString, "clippy")
        XCTAssertEqual(config["rust-analyzer"]["cargo"]["features"].asString, "all")
        config = ra.configuration(extra: parseLSPJSON(#"{"check":{"command":"check"}}"#)!)
        XCTAssertEqual(config["rust-analyzer"]["check"]["command"].asString, "check")
        config = ra.configuration(extra: parseLSPJSON(#"{"rust-analyzer":{"a":1,"b":null}}"#)!)
        XCTAssertEqual(config["rust-analyzer"]["a"].asInt, 1)
        XCTAssertFalse(config["rust-analyzer"].hasKey("b"))
        config = ra.configuration(extra: parseLSPJSON(#"{"rust-analyzer":"off"}"#)!)
        XCTAssertEqual(config["rust-analyzer"].asString, "off")
        let plan = ra.buildLaunchWithConfiguration(
            nil,
            root: nil,
            configurationExtra: parseLSPJSON(#"{"check":1}"#)!
        )
        XCTAssertEqual(plan?.configuration["rust-analyzer"]["check"].asInt, 1)
    }

    // core/crates/lsp/src/registry.rs::jdtls_defaults_pom_root_and_configuration
    func testJdtlsDefaultsPomRootAndConfiguration() {
        let registry = ServerRegistry.builtin()
        let java = registry.forLanguage(.java)!
        XCTAssertEqual(java.id, "jdtls")
        XCTAssertEqual(java.commandCandidates, ["jdtls"])
        XCTAssertEqual(java.languageIds, ["java"])
        XCTAssertTrue(java.rootMarkers.contains("pom.xml"))
        XCTAssertTrue(java.rootMarkers.contains("build.gradle"))
        XCTAssertTrue(java.rootMarkers.contains("build.gradle.kts"))
        XCTAssertFalse(java.rootMarkers.contains("settings.gradle"))
        XCTAssertFalse(java.rootMarkers.contains("settings.gradle.kts"))
        XCTAssertTrue(java.strongRootMarkers.contains("settings.gradle"))
        XCTAssertTrue(java.strongRootMarkers.contains("settings.gradle.kts"))
        XCTAssertTrue(java.initializationOptions().isNull)

        var exists = existsFrom(["/ws/pom.xml"])
        XCTAssertEqual(java.detectRoot(startDir: "/ws/src/main/java/aoc", exists: exists), "/ws")
        exists = existsFrom(["/ws/build.gradle.kts", "/ws/settings.gradle.kts"])
        XCTAssertEqual(java.detectRoot(startDir: "/ws/src/main/java/aoc", exists: exists), "/ws")

        exists = existsFrom(["/ws/settings.gradle"])
        XCTAssertEqual(
            java.detectStrongRoot(startDir: "/ws/src/main/java/aoc", exists: exists), "/ws")
        exists = existsFrom(["/ws/build.gradle", "/ws/pom.xml"])
        XCTAssertNil(java.detectStrongRoot(startDir: "/ws/src/main/java/aoc", exists: exists))
        exists = existsFrom([])
        XCTAssertNil(java.detectStrongRoot(startDir: "/ws/src/main/java/aoc", exists: exists))

        let settings = EngineSettings()
        exists = existsFrom(["/ws/pom.xml"])
        let plan = registry.launchForPath(
            "/ws/src/main/java/Day01.java", settings: settings, exists: exists)
        XCTAssertEqual(plan?.serverId, "jdtls")
        XCTAssertEqual(plan?.command, "jdtls")
        XCTAssertEqual(plan?.rootPath, "/ws")
        XCTAssertEqual(plan?.languageIds, ["java"])
        XCTAssertEqual(plan?.configuration["java"]["format"]["enabled"].asBool, true)
        XCTAssertEqual(plan?.configuration["java"]["completion"]["enabled"].asBool, true)
        XCTAssertEqual(plan?.configuration["java"]["signatureHelp"]["enabled"].asBool, true)
        XCTAssertEqual(
            plan?.configuration["java"]["configuration"]["updateBuildConfiguration"].asString,
            "automatic"
        )
        XCTAssertEqual(plan?.configuration["java"]["saveActions"]["organizeImports"].asBool, false)

        let merged = java.buildLaunchWithConfiguration(
            nil,
            root: nil,
            configurationExtra: parseLSPJSON(#"{"java":{"format":{"enabled":false}}}"#)!
        )
        XCTAssertEqual(merged?.configuration["java"]["format"]["enabled"].asBool, false)
        XCTAssertEqual(
            merged?.configuration["java"]["configuration"]["updateBuildConfiguration"].asString,
            "automatic"
        )
        let config = java.configuration(extra: parseLSPJSON(#"{"java":{"format":null}}"#)!)
        XCTAssertFalse(config["java"].hasKey("format"))
        XCTAssertEqual(config["java"]["completion"]["enabled"].asBool, true)
    }

    // core/crates/lsp/src/registry.rs::jdtls_data_dir_appended_only_on_default_path_with_root
    func testJdtlsDataDirAppendedOnlyOnDefaultPathWithRoot() {
        let registry = ServerRegistry.builtin()
        let java = registry.forLanguage(.java)!
        var plan = java.buildLaunch(nil, root: "/ws/aoc")
        XCTAssertEqual(plan?.args, ["-data", "/ws/aoc/.gradle/jdtls-workspace"])
        plan = java.buildLaunch(nil, root: nil)
        XCTAssertEqual(plan?.args, [])

        var settings = EngineSettings()
        settings.languages["java"] = EngineLanguageOverride(
            lsp: EngineLspOverride(
                command: "/opt/jdtls/bin/jdtls",
                args: ["-configuration", "/opt/jdtls/config"]
            ))
        plan = java.buildLaunch(settings.forLanguage("java"), root: "/ws/aoc")
        XCTAssertEqual(plan?.command, "/opt/jdtls/bin/jdtls")
        XCTAssertEqual(plan?.args, ["-configuration", "/opt/jdtls/config"])

        var userData = EngineSettings()
        userData.languages["java"] = EngineLanguageOverride(
            lsp: EngineLspOverride(
                args: ["-data", "/custom/data"]
            ))
        plan = java.buildLaunch(userData.forLanguage("java"), root: "/ws/aoc")
        XCTAssertEqual(plan?.args, ["-data", "/custom/data"])

        let rust = registry.forLanguage(.rust)!
        let rustPlan = rust.buildLaunch(nil, root: "/ws")
        XCTAssertEqual(rustPlan?.args, [])
    }

    // core/crates/lsp/src/registry.rs::launch_plan_initialize_params_carry_root_and_options
    func testLaunchPlanInitializeParamsCarryRootAndOptions() {
        let registry = ServerRegistry.builtin()
        let java = registry.forLanguage(.java)!
        let plan = java.buildLaunch(nil, root: "/ws/advent-of-code")!
        let params = plan.initializeParams(capabilities: defaultClientCapabilities())
        XCTAssertEqual(params.rootUri, "file:///ws/advent-of-code")
        let folders = params.workspaceFolders
        XCTAssertEqual(folders?.count, 1)
        XCTAssertEqual(folders?[0].uri, "file:///ws/advent-of-code")
        XCTAssertEqual(folders?[0].name, "advent-of-code")
        XCTAssertNil(params.initializationOptions)

        let clangd = registry.forLanguage(.cpp)!
        let clangdPlan = clangd.buildLaunch(nil, root: "/ws")!
        let clangdParams = clangdPlan.initializeParams(capabilities: defaultClientCapabilities())
        XCTAssertEqual(clangdParams.initializationOptions?["clangdFileStatus"].asBool, true)

        let singlePlan = java.buildLaunch(nil, root: nil)!
        let singleParams = singlePlan.initializeParams(capabilities: defaultClientCapabilities())
        XCTAssertNil(singleParams.rootUri)
        XCTAssertNil(singleParams.workspaceFolders)
    }

    // core/crates/lsp/src/registry.rs::gradle_settings_root_beats_nearer_subproject_build_file
    func testGradleSettingsRootBeatsNearerSubprojectBuildFile() {
        let registry = ServerRegistry.builtin()
        let java = registry.forLanguage(.java)!
        var exists = existsFrom(["/ws/settings.gradle.kts", "/ws/sub/build.gradle.kts"])
        XCTAssertEqual(
            java.detectRoot(startDir: "/ws/sub/src/main/java/aoc/day01", exists: exists), "/ws")
        exists = existsFrom(["/ws/settings.gradle", "/ws/sub/build.gradle"])
        XCTAssertEqual(
            java.detectRoot(startDir: "/ws/sub/src/main/java/aoc/day01", exists: exists), "/ws")
        let settings = EngineSettings()
        exists = existsFrom(["/ws/settings.gradle.kts", "/ws/sub/build.gradle.kts"])
        let plan = registry.launchForPath(
            "/ws/sub/src/main/java/aoc/day01/Day01.java",
            settings: settings,
            exists: exists
        )
        XCTAssertEqual(plan?.rootPath, "/ws")
    }

    // core/crates/lsp/src/registry.rs::gradle_nearest_settings_wins_and_weak_tier_still_applies
    func testGradleNearestSettingsWinsAndWeakTierStillApplies() {
        let registry = ServerRegistry.builtin()
        let java = registry.forLanguage(.java)!
        var exists = existsFrom([
            "/ws/settings.gradle.kts", "/ws/inner/settings.gradle.kts",
            "/ws/inner/build.gradle.kts",
        ])
        XCTAssertEqual(
            java.detectRoot(startDir: "/ws/inner/src/main/java/aoc", exists: exists), "/ws/inner")
        exists = existsFrom(["/ws/build.gradle.kts"])
        XCTAssertEqual(java.detectRoot(startDir: "/ws/src/main/java/aoc", exists: exists), "/ws")
        exists = existsFrom(["/ws/gradlew"])
        XCTAssertEqual(java.detectRoot(startDir: "/ws/src/main/java/aoc", exists: exists), "/ws")
        exists = existsFrom(["/ws/settings.gradle.kts", "/ws/sub/.git"])
        XCTAssertEqual(java.detectRoot(startDir: "/ws/sub/src", exists: exists), "/ws")
        let rust = registry.forLanguage(.rust)!
        XCTAssertTrue(rust.strongRootMarkers.isEmpty)
        exists = existsFrom(["/ws/Cargo.toml", "/ws/crate/Cargo.toml"])
        XCTAssertEqual(rust.detectRoot(startDir: "/ws/crate/src", exists: exists), "/ws/crate")
    }

    // core/crates/lsp/src/registry.rs::root_detection_nearest_marker_wins
    func testRootDetectionNearestMarkerWins() {
        var exists = existsFrom(["/ws/Cargo.toml", "/ws/crate/Cargo.toml"])
        XCTAssertEqual(
            findRoot(startDir: "/ws/crate/src/nested", markers: ["Cargo.toml"], exists: exists),
            "/ws/crate")
        XCTAssertEqual(
            findRoot(startDir: "/ws/crate", markers: ["Cargo.toml"], exists: exists), "/ws/crate")
        exists = existsFrom(["/ws/Cargo.toml"])
        XCTAssertEqual(
            findRoot(startDir: "/ws/a/b/c", markers: ["Cargo.toml"], exists: exists), "/ws")
    }

    // core/crates/lsp/src/registry.rs::root_detection_falls_back_to_git_then_start_dir
    func testRootDetectionFallsBackToGitThenStartDir() {
        var exists = existsFrom(["/repo/.git", "/ws/Cargo.toml"])
        XCTAssertEqual(
            findRoot(startDir: "/ws/x/y", markers: ["Cargo.toml"], exists: exists), "/ws")
        exists = existsFrom(["/repo/.git"])
        XCTAssertEqual(
            findRoot(startDir: "/repo/src/deep", markers: ["Cargo.toml"], exists: exists), "/repo")
        exists = existsFrom([])
        XCTAssertEqual(
            findRoot(startDir: "/plain/dir", markers: ["Cargo.toml"], exists: exists), "/plain/dir")
        exists = existsFrom(["/r/.git"])
        XCTAssertEqual(findRoot(startDir: "/r/a", markers: [], exists: exists), "/r")
    }

    // core/crates/lsp/src/registry.rs::root_detection_per_language_markers
    func testRootDetectionPerLanguageMarkers() {
        let registry = ServerRegistry.builtin()
        let cases: [(Language, String, String)] = [
            (.swift, "/pkg/Package.swift", "/pkg/Sources/App"),
            (.rust, "/ws/Cargo.toml", "/ws/src/bin"),
            (.cpp, "/build/CMakeLists.txt", "/build/src"),
            (.c, "/proj/Makefile", "/proj/src"),
            (.python, "/app/pyproject.toml", "/app/app/mod"),
            (.typeScript, "/web/tsconfig.json", "/web/src/ui"),
            (.java, "/aoc/build.gradle.kts", "/aoc/src/main/java/aoc/day01"),
        ]
        for (language, marker, start) in cases {
            let definition = registry.forLanguage(language)!
            let exists = existsFrom([marker])
            let expected = (marker as NSString).deletingLastPathComponent
            XCTAssertEqual(
                definition.detectRoot(startDir: start, exists: exists), expected, language.name())
        }
        for language in [Language.c, .cpp] {
            let definition = registry.forLanguage(language)!
            let exists = existsFrom(["/s/compile_commands.json"])
            XCTAssertEqual(definition.detectRoot(startDir: "/s/src/x", exists: exists), "/s")
        }
    }

    // core/crates/lsp/src/registry.rs::root_for_file_uses_real_filesystem
    func testRootForFileUsesRealFilesystem() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "kestrel-registry-test-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
            )
        let nested = base.appendingPathComponent("crate/src")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try "[package]\n".write(
            to: base.appendingPathComponent("Cargo.toml"), atomically: true, encoding: .utf8)
        let registry = ServerRegistry.builtin()
        let rust = registry.forLanguage(.rust)!
        let exists = { (path: String) in FileManager.default.fileExists(atPath: path) }
        XCTAssertEqual(rust.detectRoot(startDir: nested.path, exists: exists), base.path)
        XCTAssertEqual(
            registry.rootForFile(nested.appendingPathComponent("main.rs").path), base.path)
    }

    // core/crates/lsp/src/registry.rs::launch_for_path_end_to_end
    func testLaunchForPathEndToEnd() {
        let registry = ServerRegistry.builtin()
        let settings = EngineSettings()
        var exists = existsFrom(["/ws/Cargo.toml", "/ws/crate/Cargo.toml"])
        let plan = registry.launchForPath(
            "/ws/crate/src/main.rs", settings: settings, exists: exists)
        XCTAssertEqual(plan?.serverId, "rust-analyzer")
        XCTAssertEqual(plan?.command, "rust-analyzer")
        XCTAssertEqual(plan?.rootPath, "/ws/crate")
        XCTAssertEqual(plan?.languageIds, ["rust"])
        XCTAssertNil(registry.launchForPath("/ws/README.md", settings: settings, exists: exists))
        exists = existsFrom(["/s/CMakeLists.txt"])
        let cPlan = registry.launchForPath("/s/include/lib.h", settings: settings, exists: exists)
        XCTAssertEqual(cPlan?.language, .c)
        XCTAssertEqual(cPlan?.languageIds, ["c"])
    }

    // core/crates/lsp/src/registry.rs::health_restart_backoff_and_give_up
    func testHealthRestartBackoffAndGiveUp() {
        let t0 = Duration.zero
        var tracker = ServerHealthTracker(policy: .default)
        XCTAssertEqual(tracker.health, .stopped)
        tracker.onStarting(t0)
        XCTAssertEqual(tracker.health, .starting)
        tracker.onReady(t0)
        XCTAssertEqual(tracker.health, .ready)

        var decision = tracker.onExit(t0 + .seconds(1), intentional: false)
        XCTAssertEqual(decision, .restart(attempt: 1, delay: .seconds(1)))
        XCTAssertEqual(tracker.health, .restarting(attempt: 1, delay: .seconds(1)))

        tracker.onStarting(t0 + .seconds(2))
        decision = tracker.onExit(t0 + .seconds(2), intentional: false)
        XCTAssertEqual(decision, .restart(attempt: 2, delay: .seconds(2)))

        tracker.onStarting(t0 + .seconds(3))
        decision = tracker.onExit(t0 + .seconds(3), intentional: false)
        XCTAssertEqual(decision, .restart(attempt: 3, delay: .seconds(4)))

        tracker.onStarting(t0 + .seconds(4))
        XCTAssertEqual(tracker.onExit(t0 + .seconds(4), intentional: false), .giveUp)
        XCTAssertEqual(tracker.health, .failed(restartsInWindow: 3))
        XCTAssertEqual(tracker.totalRestarts, 3)
        XCTAssertEqual(tracker.restartsInWindow(t0 + .seconds(5)), 3)
        XCTAssertEqual(tracker.restartsInWindow(t0 + .seconds(120)), 0)
    }

    // core/crates/lsp/src/registry.rs::health_intentional_exit_stops_and_stable_run_resets_budget
    func testHealthIntentionalExitStopsAndStableRunResetsBudget() {
        let t0 = Duration.zero
        var tracker = ServerHealthTracker(policy: .default)
        tracker.onStarting(t0)
        XCTAssertEqual(tracker.onExit(t0, intentional: true), .stop)
        XCTAssertEqual(tracker.health, .stopped)
        XCTAssertEqual(tracker.restartsInWindow(t0), 0)

        var now = t0
        for _ in 0..<3 {
            tracker.onStarting(now)
            let decision = tracker.onExit(now, intentional: false)
            if case .restart = decision {} else { XCTFail("expected Restart, got \(decision)") }
            now += .seconds(1)
        }
        tracker.onStarting(now)
        XCTAssertEqual(tracker.onExit(now, intentional: false), .giveUp)

        var stable = ServerHealthTracker(policy: .default)
        stable.onStarting(t0)
        stable.onReady(t0)
        let first = stable.onExit(t0 + .seconds(1), intentional: false)
        if case .restart(let attempt, _) = first {
            XCTAssertEqual(attempt, 1)
        } else {
            XCTFail("expected Restart")
        }
        let t1 = t0 + .seconds(2)
        stable.onStarting(t1)
        stable.onReady(t1)
        XCTAssertEqual(
            stable.onExit(t1 + .seconds(61), intentional: false),
            .restart(attempt: 1, delay: .seconds(1))
        )
    }

    // core/crates/lsp/src/registry.rs::health_zero_budget_never_restarts
    func testHealthZeroBudgetNeverRestarts() {
        let policy = RestartPolicy(
            maxRestarts: 0,
            window: .seconds(60),
            backoffBase: .seconds(1),
            backoffMax: .seconds(30),
            stableAfter: .seconds(60)
        )
        var tracker = ServerHealthTracker(policy: policy)
        let t0 = Duration.zero
        tracker.onStarting(t0)
        XCTAssertEqual(tracker.onExit(t0, intentional: false), .giveUp)
        XCTAssertEqual(tracker.totalRestarts, 0)
    }

    // core/crates/lsp/src/registry.rs::proptests::backoff_never_exceeds_cap
    func testBackoffNeverExceedsCap() {
        var rng = SplitMix64(seed: 0x6001)
        for _ in 0..<256 {
            let baseMs = rng.nextInt(upperBound: 10_000)
            let maxMs = rng.nextInt(upperBound: 10_000)
            let attempt = UInt32(rng.nextInt(upperBound: 64))
            let policy = RestartPolicy(
                maxRestarts: 3,
                window: .seconds(60),
                backoffBase: .milliseconds(Int64(baseMs)),
                backoffMax: .milliseconds(Int64(maxMs)),
                stableAfter: .seconds(60)
            )
            XCTAssertLessThanOrEqual(policy.backoffDelay(attempt: attempt), policy.backoffMax)
        }
    }

    // core/crates/lsp/src/registry.rs::proptests::backoff_is_monotone_and_reaches_cap
    func testBackoffIsMonotoneAndReachesCap() {
        var rng = SplitMix64(seed: 0x6002)
        for _ in 0..<256 {
            let baseMs = 1 + rng.nextInt(upperBound: 99)
            let extraMs = rng.nextInt(upperBound: 10_000)
            let maxAttempt = rng.nextInt(upperBound: 32)
            let capMs = baseMs + extraMs
            let policy = RestartPolicy(
                maxRestarts: 3,
                window: .seconds(60),
                backoffBase: .milliseconds(Int64(baseMs)),
                backoffMax: .milliseconds(Int64(capMs)),
                stableAfter: .seconds(60)
            )
            var previous = Duration.zero
            for attempt in 0..<maxAttempt {
                let delay = policy.backoffDelay(attempt: UInt32(attempt))
                XCTAssertGreaterThanOrEqual(delay, previous)
                XCTAssertLessThanOrEqual(delay, policy.backoffMax)
                previous = delay
            }
            XCTAssertEqual(policy.backoffDelay(attempt: 40), policy.backoffMax)
        }
    }

    // core/crates/lsp/src/registry.rs::proptests::find_root_is_always_an_ancestor
    func testFindRootIsAlwaysAnAncestor() {
        var rng = SplitMix64(seed: 0x6003)
        let dirs = ["/a", "/a/b", "/a/b/c", "/a/b/c/d"]
        for _ in 0..<256 {
            let markerLevels = (0..<4).map { _ in rng.bool() }
            let startDepth = rng.nextInt(upperBound: 4)
            var present = Set<String>()
            for (index, has) in markerLevels.enumerated() where has {
                present.insert(lspPathJoin(dirs[index], "Cargo.toml"))
            }
            let exists: (String) -> Bool = { present.contains($0) }
            let start = dirs[startDepth]
            let root = findRoot(startDir: start, markers: ["Cargo.toml"], exists: exists)
            let ancestors = lspPathAncestors(start)
            XCTAssertTrue(ancestors.contains(root))
            if present.contains(lspPathJoin(root, "Cargo.toml")) {
                for ancestor in ancestors {
                    XCTAssertTrue(
                        ancestor == root || !present.contains(lspPathJoin(ancestor, "Cargo.toml")),
                        "nearer marker at \(ancestor) than root \(root)"
                    )
                    if ancestor == root { break }
                }
            }
        }
    }
}
