import XCTest

/// Strict accessibility audits that report *every* issue at once
/// (issue #258). The audit handler collects all issues instead of
/// stopping at the first failure, attaches them as one JSON file
/// (`kestrel-accessibility-audit.json`, lifetime `.keepAlways` so it
/// lands in the `.xcresult`), and still fails strictly: no audit
/// category is ignored or filtered. `scripts/test-report.py` reads the
/// exported attachment and prints every issue in the compact report.
///
/// Shared so the direct-launch audit (issue #259) can reuse the exact
/// same collection + attachment behaviour instead of re-implementing it.
enum AccessibilityAuditReport {
    // XCUIAccessibilityAuditType is an NS_OPTIONS bitmask; these are the
    // iOS bits documented in XCUIAccessibilityAuditTypes.h. (The macOS-only
    // .action/.parentChild bits do not exist in the iOS SDK; if Apple ever
    // surfaces them here they land in unknown(...) below, never dropped.)
    private static let knownTypes: [(XCUIAccessibilityAuditType, String)] = [
        (.contrast, "contrast"),
        (.elementDetection, "elementDetection"),
        (.hitRegion, "hitRegion"),
        (.sufficientElementDescription, "sufficientElementDescription"),
        (.dynamicType, "dynamicType"),
        (.textClipped, "textClipped"),
        (.trait, "trait"),
    ]

    /// Stable string for a (possibly combined or future) audit type.
    /// Unknown bits are kept as `unknown(<rawValue>)` so nothing is
    /// silently dropped when Apple adds audit categories.
    static func auditTypeName(_ type: XCUIAccessibilityAuditType) -> String {
        var names: [String] = []
        var knownMask: XCUIAccessibilityAuditType = []
        for (candidate, name) in knownTypes {
            if type.contains(candidate) {
                names.append(name)
                knownMask.insert(candidate)
            }
        }
        let unknown = type.rawValue & ~knownMask.rawValue
        if unknown != 0 {
            names.append("unknown(\(unknown))")
        }
        return names.isEmpty ? "none" : names.joined(separator: "+")
    }

    struct IssueRecord: Encodable {
        var auditType: String
        var compactDescription: String
        var detailedDescription: String
        var elementIdentifier: String?
        var elementLabel: String?
        var elementFrame: ElementFrame?

        struct ElementFrame: Encodable {
            var x: Double
            var y: Double
            var width: Double
            var height: Double
        }
    }

    /// Snapshot one issue. Elements can be missing (the audit reports
    /// issues for elements that no longer exist); every element field
    /// is then nil rather than trapping on a stale element.
    static func record(_ issue: XCUIAccessibilityAuditIssue) -> IssueRecord {
        var identifier: String?
        var label: String?
        var frame: IssueRecord.ElementFrame?
        if let element = issue.element, element.exists {
            identifier = element.identifier
            label = element.label
            let rect = element.frame
            frame = IssueRecord.ElementFrame(
                x: Double(rect.origin.x), y: Double(rect.origin.y),
                width: Double(rect.size.width), height: Double(rect.size.height))
        }
        return IssueRecord(
            auditType: auditTypeName(issue.auditType),
            compactDescription: issue.compactDescription,
            detailedDescription: issue.detailedDescription,
            elementIdentifier: identifier,
            elementLabel: label,
            elementFrame: frame)
    }

    static func attachJSON(issues: [IssueRecord], to testCase: XCTestCase) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(issues) else { return }
        let attachment = XCTAttachment(
            data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "kestrel-accessibility-audit.json"
        attachment.lifetime = .keepAlways
        testCase.add(attachment)
    }
}

extension XCTestCase {
    /// Run the full accessibility audit on `app`, collecting every issue.
    ///
    /// The handler returns `false` for every issue (ignore nothing), so
    /// `performAccessibilityAudit` fails/throws exactly as the old
    /// print-only audit did. Issues are attached as one JSON attachment
    /// before any error propagates, so a failing run always carries the
    /// complete list. If the audit API ever returns without throwing
    /// despite issues, the explicit assertion below keeps the audit
    /// strict instead of quietly passing.
    func performStrictAccessibilityAudit(on app: XCUIApplication) throws {
        var issues: [AccessibilityAuditReport.IssueRecord] = []
        var thrown: Error?
        do {
            try app.performAccessibilityAudit { issue in
                let record = AccessibilityAuditReport.record(issue)
                issues.append(record)
                print("Audit issue: [\(record.auditType)] \(record.compactDescription)")
                return false
            }
        } catch {
            thrown = error
        }
        if !issues.isEmpty {
            AccessibilityAuditReport.attachJSON(issues: issues, to: self)
        }
        if let thrown {
            throw thrown
        }
        XCTAssertTrue(
            issues.isEmpty,
            "accessibility audit found \(issues.count) issue(s); "
                + "see kestrel-accessibility-audit.json attachment")
    }
}
