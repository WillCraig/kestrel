import Foundation
import KestrelBuffer
import KestrelEditor
import KestrelProject
import KestrelRender
import KestrelTasks
import KestrelTerminal
import XCTest

private let integrationMainRel = "src/main/java/aoc/day01/Day01.java"
private let integrationTestRel = "src/test/java/aoc/day01/Day01Test.java"

/// Broken AoC solution as opened on Dec 15 (core/crates/tasks/tests/aoc_e2e.rs::DAY01_BROKEN):
/// typo'd total and missing `;` on line 21.
private let integrationDay01Broken = """
    package aoc.day01;

    import java.io.IOException;
    import java.nio.file.Files;
    import java.nio.file.Path;
    import java.util.List;

    public final class Day01 {
        public static void main(String[] args) throws IOException {
            Path input = Path.of("inputs/day01.txt");
            String data = Files.readString(input);
            System.out.println("part 1: " + solve(data));
        }

        static int solve(String data) {
            int totl = 0;
            for (String token : data.trim().split("\\s+")) {
                int value = Integer.parseInt(token);
                totl += value;
            }
            return totl
        }
    }

    """

private final class IntegrationFixture {
    let root: String

    init() {
        root = NSTemporaryDirectory() + "k-" + String(UUID().uuidString.prefix(8))
        try? FileManager.default.createDirectory(
            atPath: root, withIntermediateDirectories: true)
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: root)
    }

    func write(_ rel: String, _ contents: String) {
        let path = root + "/" + rel
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: Data(contents.utf8))
    }

    func read(_ rel: String) -> String? {
        try? String(contentsOfFile: root + "/" + rel, encoding: .utf8)
    }
}

/// Cross-module AoC journeys from core/crates/tasks/tests/aoc_e2e.rs,
/// driving the real KestrelEditor, KestrelProject LocalFs, KestrelTasks
/// run-plan/problem matchers and KestrelTerminal grid links instead of the
/// Rust C ABI.
final class AocCrossModuleIntegrationTests: XCTestCase {
    // core/crates/tasks/tests/aoc_e2e.rs::capi_editor_drives_like_the_shell
    // Cross-module port: the C-API editor handle / selection / command /
    // text-export / KDL1-frame / event-queue steps are replaced by direct
    // KestrelEditor.Editor + KestrelRender APIs; the saved solution then
    // drives the real KestrelTasks fixture/matcher paths.
    func testCapiEditorDrivesLikeTheShell() throws {
        let fixture = IntegrationFixture()
        defer { fixture.cleanup() }
        fixture.write("build.gradle.kts", "plugins { java }\n")
        fixture.write("settings.gradle.kts", "rootProject.name = \"aoc\"\n")
        fixture.write("gradlew", "#!/bin/sh\nexec gradle \"$@\"\n")
        fixture.write(integrationTestRel, "class Day01Test {}\n")
        fixture.write("inputs/day01.txt", "42\n17\n")
        fixture.write(integrationMainRel, integrationDay01Broken)
        let mainPath = fixture.root + "/" + integrationMainRel

        // Open the broken solution in the real editor. A freshly opened
        // editor is clean and its C-ABI "no pending events" state maps to
        // no undo transaction/history yet.
        let editor = Editor.fromText(integrationDay01Broken)
        XCTAssertFalse(editor.canUndo)
        XCTAssertEqual(editor.buffer.text, integrationDay01Broken)
        XCTAssertFalse(editor.isDirty)

        // The C API computes `line21_end` from the original text as the
        // end of line 21 (`        return totl`) before its newline. Since
        // the C command-code surface is absent in Swift (EditorCommand is
        // a typed enum), the unknown-command InvalidArgument check has no
        // direct analogue; every valid command is exercised below.
        let lines = integrationDay01Broken.split(separator: "\n", omittingEmptySubsequences: false)
        let line21End = lines.prefix(21).reduce(0) { $0 + $1.utf8.count + 1 } - 1
        let lineStart21 = editor.buffer.lineStartChar(20)
        XCTAssertEqual(editor.buffer.line(20), "        return totl\n")
        XCTAssertEqual(line21End - lineStart21, 19)

        _ = try editor.handle(.setSelections(SelectionSet([.cursor(line21End)])))
        _ = try editor.handle(.move(.lineStart))
        _ = try editor.handle(.move(.lineEnd))
        let outcome = try editor.handle(.insertText(";"))

        // The edit queued one BufferChanged event in the C ABI; the Swift
        // equivalent is one non-nil transaction with one edit and a dirty
        // editor. Undo/redo round-trip the exact fixed text.
        XCTAssertTrue(outcome.bufferChanged)
        XCTAssertEqual(outcome.transaction?.edits.count, 1)
        XCTAssertTrue(editor.canUndo)
        XCTAssertTrue(editor.buffer.text.contains("return totl;"))
        let fixedText = editor.buffer.text
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, integrationDay01Broken)
        XCTAssertFalse(editor.isDirty)
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, fixedText)
        XCTAssertTrue(editor.isDirty)

        // A frame renders and encodes as a KDL1 blob that decodes back to
        // the exact frame (C ABI kestrel_frame + decode).
        let frame = editor.frame(Viewport(0, 10, 400))
        let blob = try encode(frame)
        XCTAssertEqual(Array(blob.prefix(4)), Array("KDL1".utf8), "KDL1 magic")
        XCTAssertEqual(try decode(blob), frame)
        XCTAssertEqual(try editor.encodeFrame(Viewport(0, 10, 400)), blob)

        // Save the fixed editor text through KestrelProject LocalFs and
        // verify byte-exact readback + dirty/external transitions.
        let fs = try LocalFs(root: fixture.root)
        try fs.writeAtomic(integrationMainRel, Array(editor.buffer.text.utf8))
        let readBack = String(decoding: try fs.read(integrationMainRel), as: UTF8.self)
        XCTAssertEqual(readBack, fixedText)
        XCTAssertEqual(fixture.read(integrationMainRel), fixedText)
        editor.markSaved()
        XCTAssertFalse(editor.isDirty)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: Array(fixedText.utf8)), .unchanged)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array((fixedText + "// ext\n").utf8)),
            .externalOnly)

        // Local edit after save: disk unchanged reads localOnly, both
        // sides moved reads conflict; undo returns to the saved bytes and
        // the hash fallback reads clean.
        _ = try editor.handle(
            .setSelections(
                SelectionSet([.cursor(editor.buffer.lenChars)])))
        _ = try editor.handle(.insertText("// local\n"))
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: Array(fixedText.utf8)), .localOnly)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array((fixedText + "// ext\n").utf8)),
            .conflict)
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, fixedText)
        XCTAssertFalse(editor.isDirty)

        // Compiler output is matched against the exact editor-derived
        // location: line 21 (1-based) is editor line index 20 and the
        // caret column is the char offset where the `;` was inserted + 1.
        let javac =
            "\(mainPath):21: error: ';' expected\n"
            + "        return totl\n"
            + "                   ^\n"
            + "1 error\n"
        let compileProblems = parseProblems(javac)
        XCTAssertEqual(compileProblems.count, 1, "\(compileProblems)")
        XCTAssertEqual(compileProblems[0].file, mainPath)
        XCTAssertEqual(compileProblems[0].line, 21)
        XCTAssertEqual(compileProblems[0].col, 20)
        XCTAssertEqual(compileProblems[0].severity, .error)
        XCTAssertEqual(compileProblems[0].kind, .java)
        XCTAssertTrue(compileProblems[0].message.contains("';' expected"))
        XCTAssertEqual(
            compileProblems[0].line,
            UInt32(editor.buffer.lineOfChar(line21End) + 1))
        XCTAssertEqual(compileProblems[0].col, UInt32(line21End - lineStart21 + 1))

        // JUnit console output anchors at the user frame's Day01Test.java
        // line 10 with the failure exception as the code.
        let junit =
            "Day01Test > part1() FAILED\n"
            + "    org.opentest4j.AssertionFailedError: expected: <41> but was: <42>\n"
            + "        at org.junit.jupiter.api.AssertionUtils.fail(AssertionUtils.java:55)\n"
            + "        at aoc.day01.Day01Test.part1(Day01Test.java:10)\n\n"
            + "1 test completed, 1 failed\n"
        let junitProblems = parseProblems(junit)
        XCTAssertEqual(junitProblems.count, 1, "\(junitProblems)")
        XCTAssertEqual(junitProblems[0].file, "Day01Test.java")
        XCTAssertEqual(junitProblems[0].line, 10)
        XCTAssertEqual(junitProblems[0].code, "org.opentest4j.AssertionFailedError")
        XCTAssertTrue(junitProblems[0].message.contains("expected: <41> but was: <42>"))

        // Gradle project detection, run-plan helper and run-on-save
        // debounce policy behave as the shell expects for this fixture.
        XCTAssertEqual(detectInDir(fixture.root), [.gradle])
        let exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
        let ctx = RunContext(root: fixture.root, file: mainPath)
        guard let plan = runPlan(ctx, exists: exists) else {
            return XCTFail("gradle run plan for day01")
        }
        XCTAssertEqual(plan.run.program, "./gradlew")
        XCTAssertEqual(plan.run.args, ["run", "-Pday=1"])
        XCTAssertEqual(plan.run.cwd, fixture.root)

        var onSave = RunOnSave(debounceMs: DEFAULT_DEBOUNCE_MS)
        let now: UInt64 = 1_000
        XCTAssertEqual(
            onSave.onSaved(now, relevant: true),
            .schedule(now + DEFAULT_DEBOUNCE_MS))
        XCTAssertNil(onSave.poll(now + DEFAULT_DEBOUNCE_MS - 1))
        XCTAssertNotNil(onSave.poll(now + DEFAULT_DEBOUNCE_MS))
        XCTAssertNil(onSave.onRunFinished(now))
    }

    // core/crates/tasks/tests/aoc_e2e.rs::terminal_links_the_javac_line
    // Cross-module port: raw javac bytes -> real Terminal parser/grid ->
    // clickable file link -> extracted row text -> KestrelTasks problem
    // matcher, end to end.
    func testTerminalLinksTheJavacLine() throws {
        let fixture = IntegrationFixture()
        defer { fixture.cleanup() }
        let mainPath = fixture.root + "/" + integrationMainRel
        var terminal = Terminal(cols: 120, rows: 24)
        terminal.feedStr("\(mainPath):21: error: ';' expected\n")

        let links = terminal.grid.allLinks()
        XCTAssertFalse(links.isEmpty, "javac path is clickable")
        guard let located = links.first(where: { $0.link.path.hasSuffix("Day01.java") }) else {
            return XCTFail("javac line is clickable: \(links)")
        }
        XCTAssertEqual(located.link.line, 21)
        XCTAssertTrue(
            located.link.path.contains(integrationMainRel),
            "\(located.link.path)")

        // Feed the terminal-extracted diagnostic through the problem
        // matcher and confirm path/line/severity/message agree with the
        // link coordinates end to end.
        let extracted = terminal.grid.plainText
        XCTAssertTrue(extracted.contains("error: ';' expected"))
        let problems = parseProblems(extracted + "\n")
        XCTAssertEqual(problems.count, 1, "\(problems)")
        let problem = problems[0]
        XCTAssertEqual(problem.file, mainPath)
        XCTAssertEqual(problem.file, located.link.path)
        XCTAssertEqual(problem.line, 21)
        XCTAssertEqual(problem.line, located.link.line)
        XCTAssertEqual(problem.severity, .error)
        XCTAssertEqual(problem.kind, .java)
        XCTAssertNil(problem.col)
        XCTAssertTrue(problem.message.contains("';' expected"))
    }
}
