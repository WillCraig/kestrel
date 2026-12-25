import UIKit
import XCTest

@testable import Kestrel

/// Unit tests for the memory watchdog and large-file UX (issue #13):
/// `os_proc_available_memory` thresholds, memory-driven escalation of
/// the core large-file policy, bounded preview loading, and the model
/// guarantees that previews are read-only, unsavable, and never
/// restored. No XCUITests tonight by instruction; banner *text* is
/// asserted here via `LargeFileAssessment`.
///
/// Acceptance evidence: `testModelOpensHugeSparseFilesAsPreviews`
/// opens real 100 MB and 500 MB files (sparse, so the test stays
/// fast) and asserts only a bounded preview is read — on the
/// simulator, which is also where a whole-file read would jetsam
/// first. On-device repeated-run evidence stays a follow-up.
@MainActor
final class LargeFileTests: XCTestCase {
    private var tempRoot: URL!

    private let mib: UInt64 = 1024 * 1024
    /// Simulated available memory far above every default threshold.
    private let abundantAvailable: UInt64 = 8 * 1024 * 1024 * 1024

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("KestrelLargeFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private final class MemoryBox {
        var available: UInt64
        init(_ available: UInt64) { self.available = available }
    }

    private func makeWatchdog(
        box: MemoryBox,
        thresholds: MemoryPressureThresholds = .default
    ) -> MemoryWatchdog {
        MemoryWatchdog(
            thresholds: thresholds,
            availableMemoryProvider: { box.available },
            observeMemoryWarnings: false)
    }

    private func makeModel(
        box: MemoryBox,
        limits: LargeFileLimits = .default
    ) -> EditorWindowModel {
        EditorWindowModel(
            memoryWatchdog: makeWatchdog(box: box),
            largeFileLimits: limits)
    }

    /// File of repeated short lines, approximately `approxBytes` long.
    private func contentFile(_ name: String, approxBytes: Int) throws -> URL {
        let line = "0123456789abcdef\n"
        let text = String(repeating: line, count: approxBytes / line.count + 1)
        let url = tempRoot.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Sparse file of exactly `bytes` size: instant to create at any
    /// size, real on disk, and only ever preview-read by the loader.
    private func sparseFile(_ name: String, bytes: UInt64) throws -> URL {
        let url = tempRoot.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data([0x41]))
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncateFile(atOffset: bytes)
        return url
    }

    // MARK: - Watchdog thresholds

    func testWatchdogLevelBoundaries() {
        let thresholds = MemoryPressureThresholds(
            elevatedAvailableBytes: 1000, criticalAvailableBytes: 400)
        func level(_ available: UInt64) -> MemoryPressureLevel {
            MemoryPressureLevel.level(availableBytes: available, thresholds: thresholds)
        }
        XCTAssertEqual(level(5000), .normal)
        XCTAssertEqual(level(1000), .normal, "boundary belongs to the better level")
        XCTAssertEqual(level(999), .elevated)
        XCTAssertEqual(level(400), .elevated, "boundary belongs to the better level")
        XCTAssertEqual(level(399), .critical)
        XCTAssertEqual(level(0), .critical)
    }

    func testWatchdogThresholdsAreSanitized() {
        let inverted = MemoryPressureThresholds(
            elevatedAvailableBytes: 100, criticalAvailableBytes: 5000)
        XCTAssertEqual(inverted.elevatedAvailableBytes, 100)
        XCTAssertEqual(inverted.criticalAvailableBytes, 99)
        let zero = MemoryPressureThresholds(
            elevatedAvailableBytes: 0, criticalAvailableBytes: 0)
        XCTAssertTrue(zero.criticalAvailableBytes < zero.elevatedAvailableBytes)
        XCTAssertEqual(MemoryPressureThresholds.default.elevatedAvailableBytes, 1024 * mib)
        XCTAssertEqual(MemoryPressureThresholds.default.criticalAvailableBytes, 512 * mib)
    }

    func testWatchdogPollOnceRepublishesInjectedProvider() {
        let box = MemoryBox(abundantAvailable)
        let watchdog = makeWatchdog(box: box)
        XCTAssertEqual(watchdog.level, .normal)
        XCTAssertEqual(watchdog.availableBytes, abundantAvailable)

        box.available = 700 * mib // below 1 GiB elevated threshold
        watchdog.pollOnce()
        XCTAssertEqual(watchdog.level, .elevated)
        XCTAssertEqual(watchdog.availableBytes, 700 * mib)

        box.available = 128 * mib // below 512 MiB critical threshold
        watchdog.pollOnce()
        XCTAssertEqual(watchdog.level, .critical)

        box.available = abundantAvailable
        watchdog.pollOnce()
        XCTAssertEqual(watchdog.level, .normal)
    }

    func testWatchdogMemoryWarningEscalatesAtLeastToElevated() {
        let box = MemoryBox(abundantAvailable)
        let watchdog = makeWatchdog(box: box)
        watchdog.handleMemoryWarning()
        XCTAssertEqual(watchdog.level, .elevated,
                       "a system warning must not report normal on one sample")
        // And a warning under genuinely critical memory stays critical.
        box.available = 64 * mib
        watchdog.handleMemoryWarning()
        XCTAssertEqual(watchdog.level, .critical)
    }

    func testWatchdogStartStopPolling() {
        let watchdog = makeWatchdog(box: MemoryBox(abundantAvailable))
        XCTAssertFalse(watchdog.isPolling)
        watchdog.startPolling(interval: 60) // long interval: no firing needed
        XCTAssertTrue(watchdog.isPolling)
        watchdog.startPolling(interval: 60)
        XCTAssertTrue(watchdog.isPolling, "double start is a no-op")
        watchdog.stopPolling()
        XCTAssertFalse(watchdog.isPolling)
    }

    // MARK: - Core policy mirror and assessor tiers

    func testLargeFileModeMirrorsCorePolicyAtDefaultThreshold() {
        let mode = LargeFileMode.default
        let threshold = 8 * mib
        XCTAssertFalse(mode.isLarge(fileBytes: threshold - 1))
        XCTAssertTrue(mode.isLarge(fileBytes: threshold))
        XCTAssertEqual(mode.policy(fileBytes: threshold - 1), .full)
        XCTAssertEqual(mode.policy(fileBytes: threshold), .largeFile)
        XCTAssertFalse(mode.policy(fileBytes: threshold).softWrap)
        XCTAssertEqual(mode.policy(fileBytes: threshold).highlightScope, .viewportOnly)
        XCTAssertFalse(mode.policy(fileBytes: threshold).lspEnabledByDefault)
    }

    func testAssessorTiersBySizeWithPlentyOfMemory() {
        func assess(_ bytes: UInt64) -> LargeFileAssessment {
            LargeFileAssessor.assess(fileBytes: bytes, availableBytes: abundantAvailable)
        }
        let small = assess(7 * mib)
        XCTAssertEqual(small.degradation, .none)
        XCTAssertEqual(small.featurePolicy, .full)
        XCTAssertTrue(small.pausedFeatures.isEmpty)
        XCTAssertTrue(small.allowsFullTextEditing)

        let large = assess(8 * mib)
        XCTAssertEqual(large.degradation, .largeFile)
        XCTAssertEqual(large.featurePolicy, .largeFile)
        XCTAssertEqual(large.pausedFeatures,
                       ["Soft wrap", "Full syntax highlighting", "Language server"])
        XCTAssertTrue(large.allowsFullTextEditing)
        XCTAssertFalse(large.escalatedByMemory)

        XCTAssertEqual(assess(31 * mib).degradation, .largeFile)
        let atLimit = assess(32 * mib)
        XCTAssertEqual(atLimit.degradation, .previewOnly)
        XCTAssertTrue(atLimit.pausedFeatures.contains("Editing"))
        XCTAssertFalse(atLimit.allowsFullTextEditing)

        let huge = assess(500 * mib)
        XCTAssertEqual(huge.degradation, .previewOnly)
        XCTAssertFalse(huge.escalatedByMemory, "size alone put it in preview tier")
    }

    func testAssessorElevatedMemoryLowersEffectiveThreshold() {
        let elevatedAvailable = 1024 * mib - 1 // just under the elevated threshold
        let assessNormal = LargeFileAssessor.assess(
            fileBytes: 5 * mib, availableBytes: abundantAvailable)
        XCTAssertEqual(assessNormal.degradation, .none)

        let assessElevated = LargeFileAssessor.assess(
            fileBytes: 5 * mib, availableBytes: elevatedAvailable)
        XCTAssertEqual(assessElevated.memoryLevel, .elevated)
        XCTAssertEqual(assessElevated.effectiveThresholdBytes, 4 * mib)
        XCTAssertEqual(assessElevated.degradation, .largeFile)
        XCTAssertTrue(assessElevated.escalatedByMemory)
        XCTAssertTrue(assessElevated.bannerDetail.contains("Memory is low"))

        let belowEffective = LargeFileAssessor.assess(
            fileBytes: 3 * mib, availableBytes: elevatedAvailable)
        XCTAssertEqual(belowEffective.degradation, .none)
    }

    func testAssessorCriticalMemoryEscalatesLargeFilesToPreview() {
        let criticalAvailable = 512 * mib - 1
        let file = LargeFileAssessor.assess(
            fileBytes: 3 * mib, availableBytes: criticalAvailable)
        XCTAssertEqual(file.memoryLevel, .critical)
        XCTAssertEqual(file.effectiveThresholdBytes, 2 * mib)
        XCTAssertEqual(file.degradation, .previewOnly)
        XCTAssertTrue(file.escalatedByMemory)
        XCTAssertFalse(file.allowsFullTextEditing)

        let midSize = LargeFileAssessor.assess(
            fileBytes: 8 * mib, availableBytes: criticalAvailable)
        XCTAssertEqual(midSize.degradation, .previewOnly)
        XCTAssertTrue(midSize.escalatedByMemory,
                      "size alone would only be largeFile tier")

        let tiny = LargeFileAssessor.assess(
            fileBytes: 1 * mib, availableBytes: criticalAvailable)
        XCTAssertEqual(tiny.degradation, .none, "small files stay editable")
        XCTAssertTrue(tiny.allowsFullTextEditing)
    }

    func testBannerTextAndAccessibilityLabel() {
        let large = LargeFileAssessor.assess(
            fileBytes: 8 * mib, availableBytes: abundantAvailable)
        XCTAssertEqual(large.bannerTitle, "Large file — some features are paused")
        XCTAssertTrue(large.bannerDetail.contains(
            LargeFileAssessment.formattedBytes(8 * mib)))
        XCTAssertTrue(large.accessibilityLabel.contains("Large file"))
        XCTAssertTrue(large.accessibilityLabel.contains("Soft wrap"))
        XCTAssertTrue(large.accessibilityLabel.contains("Language server"))

        let preview = LargeFileAssessor.assess(
            fileBytes: 500 * mib, availableBytes: abundantAvailable)
        XCTAssertEqual(preview.bannerTitle, "Large file preview — editing is paused")
        XCTAssertTrue(preview.bannerDetail.contains(
            LargeFileAssessment.formattedBytes(500 * mib)))
        XCTAssertFalse(preview.bannerDetail.contains("Editing"),
                       "detail explains the rest stays on disk; the paused list names Editing")
        XCTAssertTrue(preview.accessibilityLabel.contains("Paused:"))
        XCTAssertTrue(preview.accessibilityLabel.contains("Editing"))

        let none = LargeFileAssessor.assess(
            fileBytes: 1024, availableBytes: abundantAvailable)
        XCTAssertEqual(none.bannerTitle, "")
        XCTAssertEqual(none.bannerDetail, "")
        XCTAssertEqual(none.accessibilityLabel, "")
    }

    // MARK: - Bounded loader

    func testLoaderPreviewIsBoundedAndLineAligned() throws {
        let url = try contentFile("lines.txt", approxBytes: 200 * 1024)
        let total = LargeFileLoader.fileSize(at: url)
        XCTAssertNotNil(total)

        let preview = try XCTUnwrap(LargeFileLoader.preview(at: url, maxBytes: 1024))
        XCTAssertTrue(preview.bytesRead <= 1024)
        XCTAssertEqual(preview.totalBytes, total)
        XCTAssertTrue(preview.isTruncated)
        XCTAssertTrue(preview.text.hasSuffix("\n"),
                      "preview ends at a line boundary, not mid-line")
        XCTAssertLessThanOrEqual(preview.text.utf8.count, 1024)
    }

    func testPreviewTextViewLaysOutBoundedPreview() throws {
        // Issue #189: SwiftUI Text drew blank for the 512 KB preview
        // bound; the TextKit preview view must lay the string out with
        // real glyphs and scrollable content while staying read-only.
        let url = try contentFile("big-preview.log", approxBytes: 600 * 1024)
        let preview = try XCTUnwrap(LargeFileLoader.preview(at: url, maxBytes: 512 * 1024))
        let font = UIFont.monospacedSystemFont(ofSize: 17, weight: .regular)
        let view = LargeFilePreviewView.makeTextView(
            text: preview.text, font: font, textColor: .white)
        view.frame = CGRect(x: 0, y: 0, width: 500, height: 800)
        view.layoutIfNeeded()

        XCTAssertFalse(view.isEditable)
        XCTAssertTrue(view.isSelectable)
        XCTAssertEqual(view.text, preview.text)
        XCTAssertGreaterThan(view.contentSize.height, 800)
        XCTAssertGreaterThan(view.layoutManager.numberOfGlyphs, 0)
    }

    func testLoaderPreviewOfSmallFileIsWholeFile() throws {
        let url = try contentFile("small.txt", approxBytes: 100)
        let preview = try XCTUnwrap(LargeFileLoader.preview(at: url, maxBytes: 1024 * 1024))
        XCTAssertFalse(preview.isTruncated)
        XCTAssertEqual(preview.bytesRead, Int(preview.totalBytes))
        XCTAssertFalse(preview.text.isEmpty)
    }

    func testLoaderMissingFileReturnsNil() {
        let missing = tempRoot.appendingPathComponent("nope.txt")
        XCTAssertNil(LargeFileLoader.fileSize(at: missing))
        XCTAssertNil(LargeFileLoader.preview(at: missing, maxBytes: 1024))
    }

    func testLoaderLossyDecodeReplacesInvalidBytes() throws {
        let url = tempRoot.appendingPathComponent("blob.bin")
        try Data([0xFF, 0xFE, 0x61, 0x0A]).write(to: url)
        let preview = try XCTUnwrap(LargeFileLoader.preview(at: url, maxBytes: 1024))
        XCTAssertTrue(preview.text.contains("\u{FFFD}"))
        XCTAssertTrue(preview.text.contains("a"))
    }

    // MARK: - Model integration

    func testModelImportsSmallFileFullyAndClean() throws {
        let url = try contentFile("answer.py", approxBytes: 200)
        let model = makeModel(box: MemoryBox(abundantAvailable))
        let expected = try String(contentsOf: url, encoding: .utf8)

        XCTAssertTrue(model.openTextFile(at: url))
        let document = try XCTUnwrap(model.selectedDocument)
        XCTAssertEqual(document.text, expected)
        // The helper writes one extra line past the approximation.
        XCTAssertEqual(document.fileBytes, UInt64(expected.utf8.count))
        XCTAssertEqual(document.degradation, .none)
        XCTAssertTrue(document.holdsFullText)
        XCTAssertFalse(document.isDirty)
    }

    func testModelLargeFileOpensAsBoundedReadOnlyPreview() throws {
        let url = try contentFile("big.log", approxBytes: 2 * 1024 * 1024)
        let limits = LargeFileLimits(fullTextLimitBytes: 1024 * 1024, previewByteLimit: 64 * 1024)
        let model = makeModel(box: MemoryBox(abundantAvailable), limits: limits)

        XCTAssertTrue(model.openTextFile(at: url))
        let document = try XCTUnwrap(model.selectedDocument)
        XCTAssertEqual(document.degradation, .previewOnly)
        XCTAssertTrue(document.isPreviewOnly)
        XCTAssertFalse(document.holdsFullText)
        XCTAssertFalse(document.isDirty)
        XCTAssertLessThanOrEqual(document.text.utf8.count, 64 * 1024)
        XCTAssertGreaterThan(document.fileBytes, 1024 * 1024)
        XCTAssertTrue(document.text.hasSuffix("\n"))

        // Read-only: edits are refused, saving is refused, and the
        // file on disk is untouched.
        let before = try String(contentsOf: url, encoding: .utf8)
        model.updateText("overwritten\n", forPath: url.path)
        XCTAssertEqual(model.selectedDocument?.text, document.text)
        XCTAssertFalse(model.saveDocument(forPath: url.path))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), before)

        // Preview text never rides into scene restoration.
        XCTAssertNil(model.restorationState().documentTexts[url.path])
        XCTAssertNotNil(document.largeFileAssessment)
        XCTAssertEqual(document.largeFileAssessment?.degradation, .previewOnly)
    }

    func testModelImportFileSmallArrivesDirtyPreviewArrivesClean() throws {
        let box = MemoryBox(abundantAvailable)
        let limits = LargeFileLimits(fullTextLimitBytes: 1024 * 1024, previewByteLimit: 64 * 1024)
        let model = makeModel(box: box, limits: limits)

        let small = try contentFile("small.py", approxBytes: 100)
        let importedSmall = try XCTUnwrap(model.importFile(at: small))
        XCTAssertTrue(importedSmall.isDirty, "existing dropped-file behaviour preserved")
        XCTAssertTrue(importedSmall.holdsFullText)

        let big = try contentFile("big.log", approxBytes: 2 * 1024 * 1024)
        let importedBig = try XCTUnwrap(model.importFile(at: big))
        XCTAssertFalse(importedBig.isDirty, "a preview is not an edit")
        XCTAssertTrue(importedBig.isPreviewOnly)
    }

    func testModelOpensHugeSparseFilesAsPreviews() throws {
        // The issue's acceptance scenario: 100 MB and 500 MB files.
        // Sparse files keep creation instant; the loader only ever
        // reads the bounded preview, which is the memory guarantee.
        let model = makeModel(box: MemoryBox(abundantAvailable))
        for (name, megabytes) in [("huge-100.log", 100), ("huge-500.log", 500)] {
            let url = try sparseFile(name, bytes: UInt64(megabytes) * mib)
            XCTAssertTrue(model.openTextFile(at: url), "opens \(name)")
            let document = try XCTUnwrap(model.document(forPath: url.path))
            XCTAssertEqual(document.fileBytes, UInt64(megabytes) * mib)
            XCTAssertEqual(document.degradation, .previewOnly)
            XCTAssertTrue(document.isPreviewOnly)
            XCTAssertLessThanOrEqual(document.text.utf8.count, 512 * 1024,
                                     "memory cost is the preview cap, not \(megabytes) MB")
        }
    }

    func testModelCriticalMemoryAtOpenEscalatesMidSizeFileToPreview() throws {
        let url = try contentFile("mid.txt", approxBytes: 3 * 1024 * 1024)
        let box = MemoryBox(128 * mib) // below the 512 MiB critical threshold
        let model = makeModel(box: box)

        XCTAssertTrue(model.openTextFile(at: url))
        let document = try XCTUnwrap(model.selectedDocument)
        XCTAssertEqual(document.degradation, .previewOnly)
        XCTAssertTrue(document.isPreviewOnly)
        XCTAssertEqual(document.largeFileAssessment?.memoryLevel, .critical)
        XCTAssertLessThanOrEqual(document.text.utf8.count, 512 * 1024)
    }

    func testPreviewIsStickyAfterMemoryRecovers() throws {
        // Regression: a preview-only document whose excerpt is all the
        // model holds must not become editable again when memory
        // recovers — that would let a save overwrite the real file
        // with the excerpt. A 3 MiB file is preview-only here solely
        // because memory started critical; size alone would edit it.
        let url = try contentFile("sticky.log", approxBytes: 3 * 1024 * 1024)
        let box = MemoryBox(128 * mib)
        let model = makeModel(box: box)
        XCTAssertTrue(model.openTextFile(at: url))
        XCTAssertTrue(model.selectedDocument?.isPreviewOnly ?? false)

        box.available = abundantAvailable
        model.memoryWatchdog.pollOnce()

        let document = try XCTUnwrap(model.selectedDocument)
        XCTAssertEqual(document.degradation, .previewOnly)
        XCTAssertTrue(document.isPreviewOnly)
        XCTAssertFalse(document.holdsFullText)
        XCTAssertFalse(model.saveDocument(forPath: url.path),
                       "still refused: saving would truncate the file to the preview")
        model.updateText("nope\n", forPath: url.path)
        XCTAssertEqual(model.selectedDocument?.text, document.text)
    }

    func testAssessmentWithDegradationAdjustsPolicyOnly() {
        let normal = LargeFileAssessor.assess(
            fileBytes: 3 * mib, availableBytes: abundantAvailable)
        let forced = normal.withDegradation(.previewOnly)
        XCTAssertEqual(forced.degradation, .previewOnly)
        XCTAssertEqual(forced.featurePolicy, .largeFile)
        XCTAssertFalse(forced.escalatedByMemory,
                       "fresh flag preserved: memory is not low at force time")
        XCTAssertEqual(forced.fileBytes, normal.fileBytes)
        XCTAssertEqual(normal.withDegradation(.none).featurePolicy, .full)
    }

    func testModelRejectsSmallBinaryFileAsBefore() throws {
        let url = tempRoot.appendingPathComponent("blob.bin")
        try Data([0xFF, 0xFE, 0x00]).write(to: url)
        XCTAssertFalse(makeModel(box: MemoryBox(abundantAvailable)).openTextFile(at: url))
    }

    func testMemoryPressureDemotesAndTrimsCleanBackgroundDocument() throws {
        let url = try contentFile("notes.log", approxBytes: 10 * 1024 * 1024)
        let box = MemoryBox(abundantAvailable)
        let limits = LargeFileLimits(fullTextLimitBytes: 64 * 1024 * 1024, previewByteLimit: 64 * 1024)
        let model = makeModel(box: box, limits: limits)
        XCTAssertTrue(model.openTextFile(at: url))
        XCTAssertEqual(model.selectedDocument?.degradation, .largeFile)
        XCTAssertTrue(model.selectedDocument?.holdsFullText ?? false)

        // Move focus away so the big document is in the background.
        model.select(path: SampleProject.notesPath)

        box.available = 128 * mib
        model.memoryWatchdog.pollOnce() // sink applies the pressure

        let demoted = try XCTUnwrap(model.document(forPath: url.path))
        XCTAssertEqual(demoted.degradation, .previewOnly)
        XCTAssertFalse(demoted.holdsFullText)
        XCTAssertTrue(demoted.isPreviewOnly)
        XCTAssertLessThanOrEqual(demoted.text.utf8.count, 64 * 1024,
                                 "background text was actually released")
        XCTAssertFalse(demoted.isDirty)
    }

    func testMemoryPressureNeverTrimsDirtyDocument() throws {
        let url = try contentFile("draft.log", approxBytes: 10 * 1024 * 1024)
        let box = MemoryBox(abundantAvailable)
        let limits = LargeFileLimits(fullTextLimitBytes: 64 * 1024 * 1024, previewByteLimit: 64 * 1024)
        let model = makeModel(box: box, limits: limits)
        XCTAssertTrue(model.openTextFile(at: url))

        let edited = (model.selectedDocument?.text ?? "") + "unsaved work\n"
        model.updateText(edited, forPath: url.path)
        XCTAssertEqual(model.selectedDocument?.isDirty, true)
        model.select(path: SampleProject.notesPath)

        box.available = 128 * mib
        model.memoryWatchdog.pollOnce()

        let document = try XCTUnwrap(model.document(forPath: url.path))
        XCTAssertEqual(document.degradation, .previewOnly)
        XCTAssertTrue(document.holdsFullText, "dirty full text is never trimmed away")
        XCTAssertEqual(document.text, edited)
        XCTAssertFalse(document.isPreviewOnly)

        // Still editable and savable: the memory was already spent
        // holding unsaved work, so blocking it would only lose data.
        model.updateText(edited + "more\n", forPath: url.path)
        XCTAssertEqual(model.document(forPath: url.path)?.text, edited + "more\n")
        XCTAssertTrue(model.saveDocument(forPath: url.path))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), edited + "more\n")
    }
}
