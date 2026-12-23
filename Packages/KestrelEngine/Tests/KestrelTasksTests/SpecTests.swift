import KestrelTestSupport
import XCTest

@testable import KestrelTasks

final class SpecTests: XCTestCase {
    private func vars() -> [String: String] {
        ["FILE": "src/main.rs", "ROOT": "/w"]
    }

    // core/crates/tasks/src/spec.rs::substitutes_known_vars
    func testSubstitutesKnownVars() {
        let v = vars()
        XCTAssertEqual(
            substitute("rustc $FILE -o $ROOT/out", vars: v),
            "rustc src/main.rs -o /w/out")
        XCTAssertEqual(substitute("echo $NOPE $", vars: v), "echo $NOPE $")
    }

    // core/crates/tasks/src/spec.rs::substitutes_braced_vars
    func testSubstitutesBracedVars() {
        let v = vars()
        XCTAssertEqual(substitute("rustc ${FILE}x", vars: v), "rustc src/main.rsx")
        XCTAssertEqual(substitute("${ROOT}::${FILE}", vars: v), "/w::src/main.rs")
        XCTAssertEqual(substitute("${NOPE}", vars: v), "${NOPE}")
        XCTAssertEqual(substitute("${} ${FILE", vars: v), "${} ${FILE")
    }

    // core/crates/tasks/src/spec.rs::dollar_edge_cases
    func testDollarEdgeCases() {
        let v = vars()
        XCTAssertEqual(substitute("", vars: v), "")
        XCTAssertEqual(substitute("$", vars: v), "$")
        XCTAssertEqual(substitute("$$", vars: v), "$$")
        XCTAssertEqual(substitute("$file", vars: v), "$file")
        XCTAssertEqual(substitute("$_", vars: v), "$_")
        XCTAssertEqual(substitute("$FILE2", vars: v), "src/main.rs2")
        XCTAssertEqual(substitute("$$FILE", vars: v), "$src/main.rs")
        XCTAssertEqual(substitute("$FILE$ROOT", vars: v), "src/main.rs/w")
        XCTAssertEqual(substitute("costs $5", vars: v), "costs $5")
        XCTAssertEqual(substitute("héllo $FILE →", vars: v), "héllo src/main.rs →")
    }

    // core/crates/tasks/src/spec.rs::expand_replaces_all_fields
    func testExpandReplacesAllFields() {
        var spec = TaskSpec(label: "Run $FILE", command: "python3")
        spec.args = ["$FILE", "--line=$LINE", "${ROOT}/x"]
        spec.cwd = "$ROOT/sub"
        spec.env["WHERE"] = "$FILE"
        spec.env["LITERAL_$FILE"] = "kept"
        spec.group = .run

        let ctx = TaskContext(root: "/ws").withFile("a.py").withLine(42)
        let e = spec.expand(ctx)
        XCTAssertEqual(e.label, "Run $FILE")
        XCTAssertEqual(e.command, "python3")
        XCTAssertEqual(e.args, ["a.py", "--line=42", "/ws/x"])
        XCTAssertEqual(e.cwd, "/ws/sub")
        XCTAssertEqual(e.env["WHERE"], "a.py")
        XCTAssertEqual(e.env["LITERAL_$FILE"], "kept")
        XCTAssertEqual(e.group, .run)
    }

    // core/crates/tasks/src/spec.rs::expand_missing_values_and_unknown_vars
    func testExpandMissingValuesAndUnknownVars() {
        var spec = TaskSpec(label: "T", command: "echo")
        spec.args = ["$FILE", "$LINE", "$HOME", "${ROOT}"]
        let e = spec.expand(TaskContext())
        XCTAssertEqual(e.args, ["", "", "$HOME", ""])
    }

    // core/crates/tasks/src/spec.rs::parse_canonical_object_form
    func testParseCanonicalObjectForm() throws {
        let json = """
            {
                "version": 1,
                "tasks": [{
                    "label": "Build",
                    "command": "cargo",
                    "args": ["build"],
                    "cwd": "crates/app",
                    "env": { "RUSTFLAGS": "-D warnings" },
                    "group": "build",
                    "unknown_future_field": true
                }]
            }
            """
        let f = try parseTasksFile(json)
        XCTAssertEqual(f.version, 1)
        XCTAssertEqual(f.tasks.count, 1)
        let t = f.tasks[0]
        XCTAssertEqual(t.label, "Build")
        XCTAssertEqual(t.command, "cargo")
        XCTAssertEqual(t.args, ["build"])
        XCTAssertEqual(t.cwd, "crates/app")
        XCTAssertEqual(t.env["RUSTFLAGS"], "-D warnings")
        XCTAssertEqual(t.group, .build)
    }

    // core/crates/tasks/src/spec.rs::parse_bare_array_and_defaults
    func testParseSingleTaskSpecJSON() throws {
        let spec = try parseTaskSpecJSON(
            #"{"label":"Rust: Build","command":"cargo","args":["build"],"cwd":"sub","env":{"A":"1"},"group":"build"}"#
        )
        XCTAssertEqual(spec.label, "Rust: Build")
        XCTAssertEqual(spec.command, "cargo")
        XCTAssertEqual(spec.args, ["build"])
        XCTAssertEqual(spec.cwd, "sub")
        XCTAssertEqual(spec.env, ["A": "1"])
        XCTAssertEqual(spec.group, .build)
        XCTAssertThrowsError(try parseTaskSpecJSON(#"{"label":"Broken"}"#))
        XCTAssertThrowsError(try parseTaskSpecJSON("not json"))
    }

    func testParseBareArrayAndDefaults() throws {
        let f = try parseTasksFile("[{\"label\": \"Hi\", \"command\": \"echo\"}]")
        XCTAssertEqual(f.version, TASKS_FILE_VERSION)
        let t = f.tasks[0]
        XCTAssertTrue(t.args.isEmpty)
        XCTAssertNil(t.cwd)
        XCTAssertTrue(t.env.isEmpty)
        XCTAssertNil(t.group)

        let f2 = try parseTasksFile("{\"tasks\": []}")
        XCTAssertEqual(f2.version, 1)
        XCTAssertTrue(f2.tasks.isEmpty)

        let f3 = try parseTasksFile("  \n [{\"label\": \"a\", \"command\": \"b\"}]")
        XCTAssertEqual(f3.tasks.count, 1)
    }

    // core/crates/tasks/src/spec.rs::parse_rejects_invalid_and_oversized
    func testParseRejectsInvalidAndOversized() {
        do {
            _ = try parseTasksFile("not json")
            XCTFail("expected Json error")
        } catch ParseError.json {
            // expected
        } catch {
            XCTFail("unexpected error \(error)")
        }
        do {
            _ = try parseTasksFile("{\"tasks\": [{\"label\": 1}]}")
            XCTFail("expected Json error")
        } catch ParseError.json {
        } catch {
            XCTFail("unexpected error \(error)")
        }
        do {
            _ = try parseTasksFile("[{\"label\": \"x\", \"command\": \"y\", \"group\": \"lint\"}]")
            XCTFail("expected Json error")
        } catch ParseError.json {
        } catch {
            XCTFail("unexpected error \(error)")
        }
        let big = String(repeating: "x", count: MAX_TASKS_FILE_BYTES + 1)
        do {
            _ = try parseTasksFile(big)
            XCTFail("expected TooLarge")
        } catch ParseError.tooLarge {
        } catch {
            XCTFail("unexpected error \(error)")
        }
        let atLimit = String(repeating: "x", count: MAX_TASKS_FILE_BYTES)
        do {
            _ = try parseTasksFile(atLimit)
            XCTFail("expected Json error")
        } catch ParseError.json {
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    // core/crates/tasks/src/spec.rs::json_round_trip
    func testJsonRoundTrip() throws {
        var spec = TaskSpec(label: "Test", command: "cargo")
        spec.args = ["test"]
        spec.group = .test
        spec.env["A"] = "1"
        let file = TasksFile(tasks: [spec])
        let json = file.toJSON()
        XCTAssertTrue(json.contains("\"version\": 1"), json)
        XCTAssertTrue(json.contains("\"group\": \"test\""), json)
        XCTAssertEqual(try parseTasksFile(json), file)
    }

    // MARK: - Property tests (core/crates/tasks/src/spec.rs::prop)

    private func randomString(_ rng: inout SplitMix64, maxLen: Int = 48) -> String {
        let count = Int(rng.nextInt(upperBound: maxLen + 1))
        var out = ""
        for _ in 0..<count {
            let v = rng.next()
            let choice = v % 8
            if choice == 0 {
                out.append("\"")
            } else if choice == 1 {
                out.append("\\")
            } else if choice == 2 {
                out.append("$")
            } else if choice == 3 {
                out.append("\n")
            } else if choice == 4 {
                out.unicodeScalars.append(Unicode.Scalar(0x41 + UInt32(v % 26))!)
            } else {
                out.unicodeScalars.append(Unicode.Scalar(0x20 + UInt32(v % 95))!)
            }
        }
        return out
    }

    private func randomVarName(_ rng: inout SplitMix64) -> String {
        let chars: [Character] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ_")
        let count = 1 + Int(rng.nextInt(upperBound: 5))
        var out = ""
        for _ in 0..<count {
            out.append(chars[Int(rng.nextInt(upperBound: chars.count))])
        }
        return out
    }

    private func dollarFree(_ rng: inout SplitMix64) -> String {
        let chars = Array("abcxyz01/.-_")
        let count = Int(rng.nextInt(upperBound: 12))
        var out = ""
        for _ in 0..<count {
            out.append(chars[Int(rng.nextInt(upperBound: chars.count))])
        }
        return out
    }

    private func randomTaskSpec(_ rng: inout SplitMix64) -> TaskSpec {
        let label = randomString(&rng)
        let command = randomString(&rng)
        let argCount = Int(rng.nextInt(upperBound: 3))
        let args = (0..<argCount).map { _ in randomString(&rng) }
        let cwd: String? = rng.bool() ? randomString(&rng) : nil
        var env: [String: String] = [:]
        let envCount = Int(rng.nextInt(upperBound: 2))
        for _ in 0..<envCount {
            env[randomVarName(&rng)] = randomString(&rng)
        }
        let groups: [TaskGroup?] = [nil, .build, .run, .test]
        let group = groups[Int(rng.nextInt(upperBound: groups.count))]
        return TaskSpec(
            label: label, command: command, args: args, cwd: cwd, env: env, group: group)
    }

    // core/crates/tasks/src/spec.rs::prop::substitute_never_panics
    func testSubstituteNeverPanics() {
        var rng = SplitMix64(seed: 0xABCD_EF01)
        for _ in 0..<256 {
            let template = randomString(&rng)
            var map: [String: String] = [:]
            let count = Int(rng.nextInt(upperBound: 4))
            for _ in 0..<count {
                map[randomVarName(&rng)] = randomString(&rng)
            }
            _ = substitute(template, vars: map)
        }
    }

    // core/crates/tasks/src/spec.rs::prop::substitute_is_identity_without_dollar
    func testSubstituteIsIdentityWithoutDollar() {
        var rng = SplitMix64(seed: 0xABCD_EF02)
        for _ in 0..<256 {
            var template = ""
            let count = Int(rng.nextInt(upperBound: 48))
            for _ in 0..<count {
                let v = rng.next()
                // Printable scalars excluding '$'.
                let value = 0x20 + UInt32(v % 0x5F)
                if value != 0x24 {
                    template.unicodeScalars.append(Unicode.Scalar(value)!)
                }
            }
            XCTAssertEqual(substitute(template, vars: [:]), template)
        }
    }

    // core/crates/tasks/src/spec.rs::prop::expand_eliminates_known_vars
    func testExpandEliminatesKnownVars() {
        let pieces = [
            "$FILE", "$ROOT", "$LINE", "${FILE}", "${ROOT}", "${LINE}", "$NOPE", "$", "x",
            "/", " ", "abc", "}",
        ]
        var rng = SplitMix64(seed: 0xABCD_EF03)
        let tokens = ["$FILE", "$ROOT", "$LINE", "${FILE}", "${ROOT}", "${LINE}"]
        for _ in 0..<256 {
            let pieceCount = Int(rng.nextInt(upperBound: 8))
            var template = ""
            for _ in 0..<pieceCount {
                template += pieces[Int(rng.nextInt(upperBound: pieces.count))]
            }
            let file = dollarFree(&rng)
            let root = dollarFree(&rng)
            let line = UInt32(truncatingIfNeeded: rng.next())
            let ctx = TaskContext(file: file, root: root, line: line)
            var spec = TaskSpec(label: "t", command: "c")
            spec.args = [template]
            let out = spec.expand(ctx).args[0]
            for token in tokens {
                XCTAssertFalse(
                    out.contains(token), "expanded \(out.debugDescription) still contains \(token)")
            }
        }
    }

    // core/crates/tasks/src/spec.rs::prop::tasks_file_json_roundtrip
    func testTasksFileJsonRoundtrip() {
        var rng = SplitMix64(seed: 0xABCD_EF04)
        for _ in 0..<256 {
            let count = Int(rng.nextInt(upperBound: 6))
            let tasks = (0..<count).map { _ in randomTaskSpec(&rng) }
            let file = TasksFile(tasks: tasks)
            let json = file.toJSON()
            do {
                let parsed = try parseTasksFile(json)
                XCTAssertEqual(parsed, file)
            } catch {
                XCTFail("roundtrip failed for \(json): \(error)")
            }
        }
    }

    // core/crates/tasks/src/spec.rs::prop::parse_arbitrary_bytes_never_panics
    func testParseArbitraryBytesNeverPanics() {
        var rng = SplitMix64(seed: 0xABCD_EF05)
        let alphabet: [UInt8] = Array("{}[]\",:0123456789abcdefghijklmnopqrstuvwxyz \n$".utf8)
        for _ in 0..<256 {
            let count = Int(rng.nextInt(upperBound: 256))
            var bytes: [UInt8] = []
            for _ in 0..<count {
                if rng.bool() {
                    bytes.append(alphabet[Int(rng.nextInt(upperBound: alphabet.count))])
                } else {
                    bytes.append(UInt8(truncatingIfNeeded: rng.next()))
                }
            }
            _ = try? parseTasksFile(String(decoding: bytes, as: UTF8.self))
        }
    }
}
