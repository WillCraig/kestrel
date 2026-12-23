import KestrelTestSupport
import XCTest

@testable import KestrelTasks

final class TestResultsTests: XCTestCase {
    private let gradleConsole = """
        > Task :test
        Day01Test > part1() PASSED
        Day01Test > part2() FAILED
            org.opentest4j.AssertionFailedError: expected: <42> but was: <41>
                at org.junit.jupiter.api.Assertions.fail(Assertions.java:112)
                at aoc.day01.Day01Test.part2(Day01Test.java:57)

        Day01Test > part3() SKIPPED

        3 tests completed, 1 failed, 1 skipped

        > Task :test FAILED
        BUILD FAILED in 2s

        """

    private let junitXml =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        + "<testsuite name=\"aoc.day01.Day01Test\" tests=\"3\" skipped=\"1\" failures=\"1\" errors=\"0\" time=\"0.42\">\n"
        + "  <properties>\n"
        + "    <property name=\"java.version\" value=\"21\"/>\n"
        + "  </properties>\n"
        + "  <testcase name=\"part1()\" classname=\"aoc.day01.Day01Test\" time=\"0.01\"/>\n"
        + "  <testcase name=\"part2()\" classname=\"aoc.day01.Day01Test\" time=\"0.02\">\n"
        + "    <failure message=\"expected: &lt;42&gt; but was: &lt;41&gt;\" type=\"org.opentest4j.AssertionFailedError\">org.opentest4j.AssertionFailedError: expected: &lt;42&gt; but was: &lt;41&gt;\n"
        + "\tat org.junit.jupiter.api.Assertions.fail(Assertions.java:112)\n"
        + "\tat aoc.day01.Day01Test.part2(Day01Test.java:57)\n"
        + "</failure>\n"
        + "  </testcase>\n"
        + "  <testcase name=\"part3()\" classname=\"aoc.day01.Day01Test\" time=\"0.0\">\n"
        + "    <skipped/>\n"
        + "  </testcase>\n"
        + "  <system-out><![CDATA[printing <raw> & stuff]]></system-out>\n"
        + "</testsuite>\n"

    private let junitXmlMulti =
        "<testsuites>\n"
        + "  <testsuite name=\"aoc.day01.Day01Test\" tests=\"1\" time=\"0.1\">\n"
        + "    <testcase name=\"part1()\" classname=\"aoc.day01.Day01Test\" time=\"0.1\"/>\n"
        + "  </testsuite>\n"
        + "  <testsuite name=\"aoc.day02.Day02Test\" tests=\"1\" failures=\"0\" errors=\"1\" time=\"0.2\">\n"
        + "    <testcase name=\"part1()\" classname=\"aoc.day02.Day02Test\" time=\"0.2\">\n"
        + "      <error message=\"boom\" type=\"java.lang.NullPointerException\">java.lang.NullPointerException: boom\n"
        + "\tat aoc.day02.Day02Test.part1(Day02Test.java:9)\n"
        + "</error>\n"
        + "    </testcase>\n"
        + "  </testsuite>\n"
        + "</testsuites>\n"

    // core/crates/tasks/src/test_results.rs::attribute_value_with_literal_newline_or_angle_is_malformed
    func testAttributeValueWithLiteralNewlineOrAngleIsMalformed() {
        for xml in [
            "<testsuite name=\"s\"><testcase name=\"a\nb\" time=\"0.1\"/></testsuite>",
            "<testsuite name=\"s\"><testcase name=\"a</testcase>\" time=\"0.1\"/></testsuite>",
            "<testsuite name=\"s\"><testcase name=\"a&#10;b\" time=\"0.1\"/></testsuite>",
            "<testsuite name=\"s\"><testcase name=\"a\rb\" time=\"0.1\"/></testsuite>",
            "<testsuite name=\"s\"><testcase name=\"a&#xD;b\" time=\"0.1\"/></testsuite>",
        ] {
            XCTAssertThrowsError(
                try parseJUnitXml(xml), "must reject as malformed: \(xml.debugDescription)")
        }
        let artifact =
            "<testsuite name=\"aoc.day01.Day01Test\" tests=\"2\" failures=\"1\" time=\"0.3\">\n"
            + "  <testcase name=\"para:57)\n</failure>\n  </testcase>\n"
            + "</test time=\"0.1\"/>\n</testsuite>"
        XCTAssertThrowsError(try parseJUnitXml(artifact))
    }

    // core/crates/tasks/src/test_results.rs::console_pass_fail_skip_with_failure_detail
    func testConsolePassFailSkipWithFailureDetail() {
        let results = parseGradleConsoleTests(gradleConsole)
        XCTAssertEqual(results.count, 3, "\(results)")
        XCTAssertEqual(results[0].outcome, .passed)
        XCTAssertEqual(results[0].displayName, "Day01Test > part1()")
        XCTAssertNil(results[0].failure)

        let failed = results[1]
        XCTAssertEqual(failed.outcome, .failed)
        XCTAssertTrue(failed.outcome.isFailure)
        let failure = failed.failure!
        XCTAssertEqual(failure.typeName, "org.opentest4j.AssertionFailedError")
        XCTAssertTrue(failure.message.contains("expected: <42> but was: <41>"), failure.message)
        XCTAssertEqual(failure.file, "Day01Test.java")
        XCTAssertEqual(failure.line, 57)
        XCTAssertNotNil(failure.stackTrace)

        XCTAssertEqual(results[2].outcome, .skipped)
        XCTAssertFalse(results[2].outcome.isFailure)

        let problems = testResultsToProblems(results)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].file, "Day01Test.java")
        XCTAssertEqual(problems[0].line, 57)
        XCTAssertEqual(problems[0].kind, .java)
        let matched = parseProblems(gradleConsole)
        XCTAssertEqual(matched.count, 1, "\(matched)")
        XCTAssertEqual(matched[0].line, 57)
    }

    // core/crates/tasks/src/test_results.rs::console_nested_and_parameterised_names
    func testConsoleNestedAndParameterisedNames() {
        let text = "Day01Test > nested class > part1()[1] PASSED\nDay01Test > part1()[2] PASSED\n"
        let results = parseGradleConsoleTests(text)
        XCTAssertEqual(results.count, 2, "\(results)")
        XCTAssertEqual(results[0].className, "Day01Test > nested class")
        XCTAssertEqual(results[0].name, "part1()[1]")
        XCTAssertEqual(results[1].name, "part1()[2]")
    }

    // core/crates/tasks/src/test_results.rs::console_failed_without_detail_still_records_failure
    func testConsoleFailedWithoutDetailStillRecordsFailure() {
        let text = "Day01Test > part2() FAILED\n\nBUILD FAILED in 1s\n"
        let results = parseGradleConsoleTests(text)
        XCTAssertEqual(results.count, 1)
        let failure = results[0].failure!
        XCTAssertNil(failure.file)
        XCTAssertNil(failure.line)
        let problems = testResultsToProblems(results)
        XCTAssertEqual(problems.count, 1)
        XCTAssertFalse(problems[0].hasLocation)
    }

    // core/crates/tasks/src/test_results.rs::console_ansi_and_crlf_do_not_change_results
    func testConsoleAnsiAndCrlfDoNotChangeResults() {
        let plain = "Day01Test > part1() PASSED\n"
        let fancy = "\u{1b}[32mDay01Test > part1() PASSED\u{1b}[0m\r\n"
        XCTAssertEqual(parseGradleConsoleTests(fancy), parseGradleConsoleTests(plain))
        XCTAssertTrue(parseGradleConsoleTests("> Task :test FAILED\nBUILD FAILED\n").isEmpty)
        XCTAssertTrue(parseGradleConsoleTests("").isEmpty)
    }

    // core/crates/tasks/src/test_results.rs::junit_xml_single_suite_pass_fail_skip
    func testJunitXmlSingleSuitePassFailSkip() throws {
        let suites = try parseJUnitXml(junitXml)
        XCTAssertEqual(suites.count, 1)
        let suite = suites[0]
        XCTAssertEqual(suite.name, "aoc.day01.Day01Test")
        XCTAssertEqual(suite.durationSecs, 0.42)
        XCTAssertEqual(suite.total, 3)
        XCTAssertEqual(suite.passed, 1)
        XCTAssertEqual(suite.failed, 1)
        XCTAssertEqual(suite.errors, 0)
        XCTAssertEqual(suite.skipped, 1)

        let failed = suite.results[1]
        XCTAssertEqual(failed.className, "aoc.day01.Day01Test")
        XCTAssertEqual(failed.name, "part2()")
        XCTAssertEqual(failed.durationSecs, 0.02)
        let failure = failed.failure!
        XCTAssertEqual(failure.message, "expected: <42> but was: <41>")
        XCTAssertEqual(failure.typeName, "org.opentest4j.AssertionFailedError")
        XCTAssertEqual(failure.file, "Day01Test.java")
        XCTAssertEqual(failure.line, 57)
        XCTAssertTrue(failure.stackTrace?.contains("Day01Test.part2") == true)

        let problems = suitesToProblems(suites)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].severity, .error)
        XCTAssertEqual(problems[0].line, 57)
        XCTAssertEqual(problems[0].code, "org.opentest4j.AssertionFailedError")
        XCTAssertTrue(
            problems[0].message.contains("expected: <42> but was: <41>"), problems[0].message)
    }

    // core/crates/tasks/src/test_results.rs::junit_xml_wrapper_and_error_outcome
    func testJunitXmlWrapperAndErrorOutcome() throws {
        let suites = try parseJUnitXml(junitXmlMulti)
        XCTAssertEqual(suites.count, 2)
        XCTAssertEqual(suites[0].passed, 1)
        let err = suites[1].results[0]
        XCTAssertEqual(err.outcome, .error)
        XCTAssertEqual(suites[1].errors, 1)
        let failure = err.failure!
        XCTAssertEqual(failure.message, "boom")
        XCTAssertEqual(failure.typeName, "java.lang.NullPointerException")
        XCTAssertEqual(failure.file, "Day02Test.java")
        XCTAssertEqual(failure.line, 9)
    }

    // core/crates/tasks/src/test_results.rs::junit_xml_failure_without_message_attr_uses_first_line
    func testJunitXmlFailureWithoutMessageAttrUsesFirstLine() throws {
        let xml =
            "<testsuite name=\"s\"><testcase name=\"t()\" classname=\"C\">"
            + "<failure>java.lang.AssertionError: nope\n\tat C.t(C.java:3)</failure>"
            + "</testcase></testsuite>"
        let suites = try parseJUnitXml(xml)
        let f = suites[0].results[0].failure!
        XCTAssertEqual(f.typeName, "java.lang.AssertionError")
        XCTAssertTrue(f.message.contains("nope"), f.message)
        XCTAssertEqual(f.file, "C.java")
        XCTAssertEqual(f.line, 3)
    }

    // core/crates/tasks/src/test_results.rs::junit_xml_entities_and_numeric_refs
    func testJunitXmlEntitiesAndNumericRefs() throws {
        let xml = "<testsuite name=\"a &amp; b\"><testcase name=\"t &#65;&#x42;\"/></testsuite>"
        let suites = try parseJUnitXml(xml)
        XCTAssertEqual(suites[0].name, "a & b")
        XCTAssertEqual(suites[0].results[0].name, "t AB")
    }

    // core/crates/tasks/src/test_results.rs::junit_xml_malformed_inputs_error
    func testJunitXmlMalformedInputsError() throws {
        for bad in [
            "",
            "not xml at all",
            "<testsuite>",
            "<testsuite name=\"s\">",
            "<testsuite name=\"s\"></testsuites>",
            "<testsuite name=\"s\"><testcase/></testsuite>",
            "<testsuite name=\"s\"><testcase name=\"t\"></testsuite>",
            "<testcase name=\"t\"/>",
            "<testsuite name=\"s\"><testcase name=\"t\"><failure></testcase></testsuite>",
            "<testsuite name='s'><testcase name=\"t\"/></testsuite",
        ] {
            XCTAssertThrowsError(try parseJUnitXml(bad), "should reject: \(bad.debugDescription)")
        }
        let ok = try parseJUnitXml("<testsuite name=\"s\" tests=\"0\"/>")
        XCTAssertEqual(ok[0].total, 0)
    }

    // core/crates/tasks/src/test_results.rs::outcome_spellings_and_display_name
    func testOutcomeSpellingsAndDisplayName() {
        XCTAssertEqual(TestOutcome.passed.asString, "passed")
        XCTAssertEqual(TestOutcome.failed.asString, "failed")
        XCTAssertEqual(TestOutcome.error.asString, "error")
        XCTAssertEqual(TestOutcome.skipped.asString, "skipped")
        let bare = TestResult(
            className: nil, name: "t()", outcome: .passed, durationSecs: nil, failure: nil)
        XCTAssertEqual(bare.displayName, "t()")
        XCTAssertNil(bare.problem())
    }

    private func randomString(_ rng: inout SplitMix64, maxLen: Int) -> String {
        let count = Int(rng.nextInt(upperBound: maxLen + 1))
        var out = ""
        for _ in 0..<count {
            let v = rng.next()
            let pool: [String] = [
                "<testsuite name=\"s\">", "</testsuite>", "<testcase name=\"t\" classname=\"C\"/>",
                "<failure message=\"m\" type=\"e\">", "</failure>", "<error>", "</error>",
                "<skipped/>", "java.lang.Error: boom", "\tat a.b(C.java:3)", "aoc.C.m(C.java:4)",
                "<![CDATA[x]]>", "&amp;", "&#65;", "<!-- c -->", "<?xml?>", "<testsuites>",
                "</testsuites>", "<testsuite name=\"s\"/>", "Day01Test > p() FAILED",
                "Day01Test > p() PASSED", "    org.opentest4j.AssertionFailedError: x",
                "        at aoc.Day01Test.p(Day01Test.java:8)", "\n", "\t", " ",
            ]
            if v % 3 == 0 {
                out.append(pool[Int(rng.nextInt(upperBound: pool.count))])
            } else {
                out.unicodeScalars.append(Unicode.Scalar(0x20 + UInt32(v % 95))!)
            }
        }
        return out
    }

    // core/crates/tasks/src/test_results.rs::prop::junit_xml_arbitrary_never_panics
    func testJunitXmlArbitraryNeverPanics() {
        var rng = SplitMix64(seed: 0x7E57_0001)
        for _ in 0..<256 {
            let xml = randomString(&rng, maxLen: 512)
            if let suites = try? parseJUnitXml(xml) {
                XCTAssertFalse(suites.isEmpty)
                for suite in suites {
                    XCTAssertEqual(
                        suite.passed + suite.failed + suite.errors + suite.skipped, suite.total)
                    for r in suite.results {
                        XCTAssertFalse(r.name.isEmpty, "\(r)")
                        if let f = r.failure {
                            XCTAssertFalse(f.message.isEmpty, "\(f)")
                            if let n = f.line { XCTAssertGreaterThan(n, 0, "\(f)") }
                            if let file = f.file {
                                XCTAssertFalse(file.isEmpty, "\(f)")
                                XCTAssertFalse(file.contains("\n"), "\(f)")
                            }
                            if r.outcome.isFailure {
                                XCTAssertNotNil(r.problem(), "\(r)")
                            }
                        }
                    }
                }
            }
        }
    }

    // core/crates/tasks/src/test_results.rs::prop::console_arbitrary_never_panics
    func testConsoleArbitraryNeverPanics() {
        var rng = SplitMix64(seed: 0x7E57_0002)
        for _ in 0..<256 {
            let text = randomString(&rng, maxLen: 512)
            for r in parseGradleConsoleTests(text) {
                XCTAssertFalse(r.name.isEmpty, "\(r)")
                if let f = r.failure {
                    XCTAssertFalse(f.message.isEmpty, "\(f)")
                    if let n = f.line { XCTAssertGreaterThan(n, 0, "\(f)") }
                }
            }
        }
    }

    // core/crates/tasks/src/test_results.rs::prop::decode_entities_total
    func testDecodeEntitiesTotal() {
        var rng = SplitMix64(seed: 0x7E57_0003)
        for _ in 0..<256 {
            let text = randomString(&rng, maxLen: 128)
            let once = decodeEntities(text)
            if !text.contains("&") {
                XCTAssertEqual(once, text)
            }
        }
    }
}
