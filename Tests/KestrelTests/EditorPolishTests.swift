import UIKit
import XCTest

@testable import Kestrel

/// Unit tests for issue #32 (editor polish): persisted settings and
/// themes, the command registry and fuzzy ranking behind ⌘⇧P,
/// recent files and Quick Open (⌘P) ordering, keyboard tab
/// switching/closing in the window model, and the smooth-scroll
/// planner. No XCUITests tonight by design — the same logic paths
/// are exercised here without UI automation.
@MainActor
final class EditorPolishTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "KestrelTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        if let suiteName {
            defaults.removePersistentDomain(forName: suiteName)
        }
        try super.tearDownWithError()
    }

    // MARK: - Settings persistence & clamping

    func testSettingsDefaultToDynamicTypeDraculaAndSmoothScrolling() {
        let settings = EditorSettings()
        XCTAssertNil(settings.fontSize, "no explicit size: follow Dynamic Type")
        XCTAssertEqual(settings.theme, .draculaColorful,
                       "fresh installs default to Dracula Colorful (issue #45)")
        XCTAssertFalse(settings.vimEnabled)
        XCTAssertTrue(settings.smoothScrollingEnabled)
        XCTAssertEqual(settings.effectiveFontSize(dynamicTypeSize: 20), 20)
    }

    func testSettingsClampFontSizeIntoSupportedRange() {
        XCTAssertEqual(EditorSettings.clampedFontSize(1), EditorSettings.minimumFontSize)
        XCTAssertEqual(EditorSettings.clampedFontSize(99), EditorSettings.maximumFontSize)
        XCTAssertEqual(EditorSettings.clampedFontSize(15.5), 15.5)
        XCTAssertEqual(EditorSettings.clampedFontSize(Double.nan), EditorSettings.defaultFontSize)
        XCTAssertEqual(
            EditorSettings.clampedFontSize(Double.infinity), EditorSettings.defaultFontSize)
        XCTAssertEqual(EditorSettings(fontSize: 99).fontSize, EditorSettings.maximumFontSize)
    }

    func testSettingsStorePersistsAcrossInstances() {
        let store = EditorSettingsStore(defaults: defaults)
        store.setFontSize(21)
        store.theme = .dracula
        store.vimEnabled = true
        store.smoothScrollingEnabled = false

        let reloaded = EditorSettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.fontSize, 21)
        XCTAssertEqual(reloaded.theme, .dracula)
        XCTAssertTrue(reloaded.vimEnabled)
        XCTAssertFalse(reloaded.smoothScrollingEnabled)
        XCTAssertEqual(reloaded.settings, store.settings)
    }

    func testSettingsStoreFallsBackToDefaultsOnCorruptData() {
        defaults.set(Data("not json".utf8), forKey: EditorSettingsStore.defaultsKey)
        let store = EditorSettingsStore(defaults: defaults)
        XCTAssertEqual(store.settings, EditorSettings())
    }

    func testSettingsStorePartiallyCorruptDataKeepsValidFields() throws {
        // Valid JSON, missing keys: present fields survive, missing
        // ones take defaults (decodeIfPresent per field).
        let json = #"{"vimEnabled":true,"fontSize":13}"#
        defaults.set(Data(json.utf8), forKey: EditorSettingsStore.defaultsKey)
        let store = EditorSettingsStore(defaults: defaults)
        XCTAssertTrue(store.vimEnabled)
        XCTAssertEqual(store.fontSize, 13)
        XCTAssertEqual(store.theme, .draculaColorful,
                       "a missing theme key takes the current default (issue #45)")
        XCTAssertTrue(store.smoothScrollingEnabled)
    }

    func testAdjustFontSizeStartsFromFallbackAndResetRestoresDynamicType() {
        let store = EditorSettingsStore(defaults: defaults)
        store.adjustFontSize(by: 2, fallback: 17)
        XCTAssertEqual(store.fontSize, 19, "first ⌘+ from Dynamic Type continues on-screen size")
        store.adjustFontSize(by: 1, fallback: 17)
        XCTAssertEqual(store.fontSize, 20)
        store.adjustFontSize(by: -100, fallback: 17)
        XCTAssertEqual(store.fontSize, EditorSettings.minimumFontSize)
        store.resetFontSizeToDynamicType()
        XCTAssertNil(store.fontSize)
    }

    // MARK: - Theme resolution

    func testThemeKindResolutionMatrix() {
        // Automatic: follows the system contrast trait (#5 behaviour).
        XCTAssertEqual(
            EditorThemeKind.automatic.resolvedTheme(accessibilityContrast: .high),
            .kestrelNightHighContrast)
        XCTAssertEqual(
            EditorThemeKind.automatic.resolvedTheme(accessibilityContrast: .normal),
            .dracula)
        // Explicit choices ignore the trait.
        XCTAssertEqual(
            EditorThemeKind.dracula.resolvedTheme(accessibilityContrast: .high), .dracula)
        XCTAssertEqual(
            EditorThemeKind.highContrast.resolvedTheme(accessibilityContrast: .normal),
            .kestrelNightHighContrast)
        XCTAssertFalse(EditorThemeKind.automatic.isExplicit)
        XCTAssertTrue(EditorThemeKind.dracula.isExplicit)
        XCTAssertTrue(EditorThemeKind.highContrast.isExplicit)
    }

    func testDraculaPaletteMatchesThemeAndMeetsContrast() {
        XCTAssertEqual(EditorFrameBuilder.Theme.dracula.background, DraculaPalette.background)
        XCTAssertEqual(EditorFrameBuilder.Theme.dracula.foreground, DraculaPalette.foreground)
        XCTAssertEqual(EditorFrameBuilder.Theme.dracula.selection, DraculaPalette.currentLine)
        // Foreground on background must stay AAA-legible; the token
        // colours are decorative accents and only need to read.
        XCTAssertGreaterThanOrEqual(
            EditorFrameBuilder.Theme.contrastRatio(
                foreground: DraculaPalette.foreground, background: DraculaPalette.background),
            7.0)
        XCTAssertGreaterThan(
            EditorFrameBuilder.Theme.contrastRatio(
                foreground: DraculaPalette.comment, background: DraculaPalette.background),
            3.0)
    }

    // MARK: - FuzzyMatcher

    func testFuzzyMatcherRejectsNonSubsequences() {
        XCTAssertNil(FuzzyMatcher.score(query: "xyz", against: "solution.py"))
        XCTAssertNil(FuzzyMatcher.score(query: "sol.pyx", against: "solution.py"))
    }

    func testFuzzyMatcherRanksPrefixAboveSubstringAboveScattered() {
        let prefix = FuzzyMatcher.score(query: "sol", against: "solution.py")
        let substring = FuzzyMatcher.score(query: "sol", against: "my-solution.py")
        let scattered = FuzzyMatcher.score(query: "sol", against: "s_x_o_l.py")
        XCTAssertNotNil(prefix)
        XCTAssertNotNil(substring)
        XCTAssertNotNil(scattered)
        XCTAssertGreaterThan(prefix!, substring!)
        XCTAssertGreaterThan(substring!, scattered!)
    }

    func testFuzzyMatcherEmptyQueryMatchesEverythingInOrder() {
        XCTAssertEqual(FuzzyMatcher.score(query: "  ", against: "anything"), 0)
        XCTAssertEqual(
            FuzzyMatcher.ranked(["beta", "alpha"], query: "") { $0 }, ["beta", "alpha"])
        XCTAssertEqual(
            FuzzyMatcher.ranked(["beta", "alpha"], query: "a") { $0 }.first, "alpha")
    }

    // MARK: - CommandRegistry

    private func stubCommand(_ id: String, _ title: String, subtitle: String? = nil) -> EditorCommand {
        EditorCommand(id: id, title: title, subtitle: subtitle, systemImage: "doc") {}
    }

    func testRegistryReplacesDuplicateIDsInPlace() {
        var registry = CommandRegistry()
        registry.register(stubCommand("a", "Alpha"))
        registry.register(stubCommand("b", "Beta"))
        registry.register(stubCommand("a", "Alpha Prime"))
        XCTAssertEqual(registry.commands.map(\.id), ["a", "b"])
        XCTAssertEqual(registry.command(id: "a")?.title, "Alpha Prime")
    }

    func testRegistrySearchRanksTitleHitsAboveSubtitleHits() {
        var registry = CommandRegistry()
        registry.register(stubCommand("sub", "Open Panel", subtitle: "Go to File settings"))
        registry.register(stubCommand("title", "Go to File…"))
        let results = registry.search("go to file")
        XCTAssertEqual(results.map(\.id), ["title", "sub"])
    }

    func testRegistryEmptySearchKeepsRegistrationOrderAndHonoursLimit() {
        var registry = CommandRegistry()
        for index in 0..<5 {
            registry.register(stubCommand("c\(index)", "Command \(index)"))
        }
        XCTAssertEqual(registry.search("").map(\.id), ["c0", "c1", "c2", "c3", "c4"])
        XCTAssertEqual(registry.search("", limit: 2).map(\.id), ["c0", "c1"])
        XCTAssertTrue(registry.search("zzzz").isEmpty)
    }

    // MARK: - RecentFilesStore

    func testRecentFilesAreMostRecentFirstDeduplicatedAndCapped() {
        let store = RecentFilesStore(defaults: defaults)
        let t0 = Date(timeIntervalSince1970: 1_000)
        store.recordOpen(path: "/tmp/alpha.swift", now: t0)
        store.recordOpen(path: "/tmp/beta.swift", now: t0.addingTimeInterval(10))
        store.recordOpen(path: "/tmp/alpha.swift", now: t0.addingTimeInterval(20))
        XCTAssertEqual(store.recents.map(\.displayName), ["alpha.swift", "beta.swift"])

        for index in 0..<(RecentFilesStore.maxRecents + 5) {
            store.recordOpen(path: "/tmp/file\(index).txt", now: t0)
        }
        XCTAssertEqual(store.recents.count, RecentFilesStore.maxRecents)
    }

    func testRecentFilesIgnoreRelativePathsAndPersist() {
        let store = RecentFilesStore(defaults: defaults)
        store.recordOpen(path: "advent-of-code/day-01/solution.py")
        store.recordOpen(path: "")
        XCTAssertTrue(store.recents.isEmpty, "starter samples have no backing file to reopen")

        store.recordOpen(
            path: "/tmp/solution.py", now: Date(timeIntervalSince1970: 42))
        let reloaded = RecentFilesStore(defaults: defaults)
        XCTAssertEqual(reloaded.recents.map(\.path), ["/tmp/solution.py"])

        reloaded.remove(path: "/tmp/solution.py")
        XCTAssertTrue(RecentFilesStore(defaults: defaults).recents.isEmpty)
        reloaded.recordOpen(path: "/tmp/x.py")
        reloaded.clearAll()
        XCTAssertTrue(reloaded.recents.isEmpty)
    }

    // MARK: - QuickOpen ranking & enumeration

    func testQuickOpenEmptyQueryOrdersRecentsThenTabsThenWorkspaceFiles() {
        let recents = [
            RecentFile(path: "/ws/recent.py", lastOpenedAt: Date(timeIntervalSince1970: 2)),
            RecentFile(path: "/ws/shared.py", lastOpenedAt: Date(timeIntervalSince1970: 1)),
        ]
        let open = [
            EditorDocument(path: "/ws/shared.py", text: ""),
            EditorDocument(path: "/ws/tab.py", text: ""),
            EditorDocument(path: SampleProject.solutionPath, text: ""),
        ]
        let workspace = [
            URL(fileURLWithPath: "/ws/zeta.py"),
            URL(fileURLWithPath: "/ws/shared.py"),
            URL(fileURLWithPath: "/ws/alpha.py"),
        ]
        let results = QuickOpenRanker.results(
            query: "", recents: recents, openDocuments: open, workspaceFiles: workspace)
        XCTAssertEqual(results.map(\.path), [
            "/ws/recent.py", "/ws/shared.py", "/ws/tab.py", "/ws/alpha.py", "/ws/zeta.py",
        ], "deduped by path, sources in recents → tabs → files order; samples excluded")
        XCTAssertEqual(results[1].source, .recent)
        XCTAssertEqual(results[2].source, .openDocument)
    }

    func testQuickOpenQueryPrefersFileNameMatches() {
        let results = QuickOpenRanker.results(
            query: "sol",
            recents: [],
            openDocuments: [],
            workspaceFiles: [
                URL(fileURLWithPath: "/ws/sol/notes.md"),
                URL(fileURLWithPath: "/ws/hard/solution.py"),
            ])
        XCTAssertEqual(results.first?.path, "/ws/hard/solution.py")
    }

    func testWorkspaceFileEnumeratorFindsFilesSkipsHiddenAndCaps() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KestrelQuickOpenTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("day-01", isDirectory: true)
        let hidden = root.appendingPathComponent(".git/objects", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try "x".write(to: nested.appendingPathComponent("solution.py"), atomically: true, encoding: .utf8)
        try "x".write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "x".write(to: hidden.appendingPathComponent("blob"), atomically: true, encoding: .utf8)
        try "x".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)

        let files = WorkspaceFileEnumerator.files(under: root)
        XCTAssertEqual(files.map(\.lastPathComponent), ["README.md", "solution.py"])
        XCTAssertEqual(WorkspaceFileEnumerator.files(under: root, cap: 1).count, 1)
    }

    // MARK: - Tab switching & closing (window model)

    private func makeModel() -> EditorWindowModel {
        EditorWindowModel(recentFiles: RecentFilesStore(defaults: defaults))
    }

    func testTabSwitchingWrapsAndSelectsByIndex() {
        let model = makeModel()
        XCTAssertEqual(model.documents.count, 3)
        model.select(path: SampleProject.notesPath)
        model.selectNextDocument()
        XCTAssertEqual(model.selectedFileID, SampleProject.solutionPath, "wraps past the end")
        model.selectPreviousDocument()
        XCTAssertEqual(model.selectedFileID, SampleProject.notesPath)
        model.selectDocument(atIndex: 1)
        XCTAssertEqual(model.selectedFileID, SampleProject.inputPath)
        model.selectDocument(atIndex: 9)
        XCTAssertEqual(model.selectedFileID, SampleProject.inputPath, "⌘9 with 3 tabs stays put")
        model.selectDocument(atIndex: -1)
        XCTAssertEqual(model.selectedFileID, SampleProject.inputPath)
    }

    func testTabDisplayNameDisambiguatesDuplicateFileNames() {
        let model = makeModel()
        XCTAssertEqual(
            model.tabDisplayName(forPath: SampleProject.solutionPath), "solution.py",
            "a unique file name stays unqualified")

        // The starter sample solution.py plus a workspace copy in a
        // different folder used to render as two indistinguishable tabs.
        model.open(FileReference(path: "/workspace/solution.py"))
        XCTAssertEqual(
            model.tabDisplayName(forPath: SampleProject.solutionPath),
            "day-01/solution.py")
        XCTAssertEqual(
            model.tabDisplayName(forPath: "/workspace/solution.py"),
            "workspace/solution.py")
        XCTAssertEqual(
            model.tabDisplayName(forPath: SampleProject.inputPath), "input.txt",
            "unrelated tabs keep their bare names")

        // Same parent folder name under different roots still resolves.
        model.open(FileReference(path: "/other/solution.py"))
        XCTAssertEqual(
            model.tabDisplayName(forPath: "/workspace/solution.py"),
            "workspace/solution.py")
        XCTAssertEqual(
            model.tabDisplayName(forPath: "/other/solution.py"),
            "other/solution.py")
    }

    func testClosingTabsSelectsNeighborsAndHandlesLastTab() {
        let model = makeModel()
        // Close the middle tab while it is selected → right neighbour.
        model.select(path: SampleProject.inputPath)
        XCTAssertTrue(model.closeDocument(forPath: SampleProject.inputPath))
        XCTAssertEqual(model.selectedFileID, SampleProject.notesPath)
        XCTAssertEqual(model.documents.count, 2)
        // Close the last tab while selected → new last tab.
        XCTAssertTrue(model.closeSelectedDocument())
        XCTAssertEqual(model.selectedFileID, SampleProject.solutionPath)
        // Close a background tab → selection unchanged.
        model.open(FileReference(path: "/tmp/tab-close-check.swift"))
        XCTAssertEqual(model.selectedFileID, "/tmp/tab-close-check.swift")
        XCTAssertTrue(model.closeDocument(forPath: SampleProject.solutionPath))
        XCTAssertEqual(model.selectedFileID, "/tmp/tab-close-check.swift")
        // Unknown tab refuses.
        XCTAssertFalse(model.closeDocument(forPath: "/nope.swift"))
        // The final tab cannot be closed (main's rule from the
        // Vim :bd work, issue #16: the window always shows
        // something) — kept over #32's original close-to-empty.
        XCTAssertFalse(model.closeSelectedDocument())
        XCTAssertEqual(model.documents.map(\.path), ["/tmp/tab-close-check.swift"])
        XCTAssertEqual(model.selectedFileID, "/tmp/tab-close-check.swift")
        model.selectNextDocument()
        XCTAssertEqual(model.selectedFileID, "/tmp/tab-close-check.swift",
                       "single tab: next wraps to itself")
    }

    func testOpeningAFileRecordsItInRecents() throws {
        let store = RecentFilesStore(defaults: defaults)
        let model = EditorWindowModel(recentFiles: store)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("KestrelPolish-\(UUID().uuidString).py")
        defer { try? FileManager.default.removeItem(at: file) }
        try "# answer\n".write(to: file, atomically: true, encoding: .utf8)

        XCTAssertTrue(model.openTextFile(at: file))
        XCTAssertEqual(store.recents.map(\.path), [file.path])
        XCTAssertEqual(model.selectedDocument?.text, "# answer\n")
    }

    // MARK: - Smooth scrolling planner

    func testSmoothScrollDurationRules() {
        let start = CGPoint(x: 0, y: 0)
        let far = CGPoint(x: 0, y: 10_000)
        XCTAssertEqual(
            SmoothScrollPlanner.duration(
                from: start, to: far, smoothScrollingEnabled: false, reduceMotionEnabled: false),
            0)
        XCTAssertEqual(
            SmoothScrollPlanner.duration(
                from: start, to: far, smoothScrollingEnabled: true, reduceMotionEnabled: true),
            0, "Reduce Motion always wins")
        XCTAssertEqual(
            SmoothScrollPlanner.duration(
                from: start, to: start, smoothScrollingEnabled: true, reduceMotionEnabled: false),
            0)
        XCTAssertEqual(
            SmoothScrollPlanner.duration(
                from: start, to: CGPoint(x: CGFloat.nan, y: 0),
                smoothScrollingEnabled: true, reduceMotionEnabled: false),
            0)
        let near = SmoothScrollPlanner.duration(
            from: start, to: CGPoint(x: 0, y: 100),
            smoothScrollingEnabled: true, reduceMotionEnabled: false)
        XCTAssertEqual(near, 0.12, "short hops clamp to the minimum")
        let distant = SmoothScrollPlanner.duration(
            from: start, to: far, smoothScrollingEnabled: true, reduceMotionEnabled: false)
        XCTAssertEqual(distant, 0.45, "long hops clamp to the maximum")
    }

    func testSmoothScrollEasingIsMonotonicWithExactEndpoints() {
        XCTAssertEqual(SmoothScrollPlanner.easedProgress(0), 0)
        XCTAssertEqual(SmoothScrollPlanner.easedProgress(1), 1)
        XCTAssertEqual(SmoothScrollPlanner.easedProgress(-1), 0)
        XCTAssertEqual(SmoothScrollPlanner.easedProgress(2), 1)
        var previous = -1.0
        for step in 0...20 {
            let value = SmoothScrollPlanner.easedProgress(Double(step) / 20)
            XCTAssertGreaterThanOrEqual(value, previous)
            previous = value
        }
        let start = CGPoint(x: 10, y: 20)
        let target = CGPoint(x: 110, y: 220)
        XCTAssertEqual(SmoothScrollPlanner.offset(from: start, to: target, progress: 0), start)
        XCTAssertEqual(SmoothScrollPlanner.offset(from: start, to: target, progress: 1), target)
        XCTAssertEqual(SmoothScrollPlanner.offset(from: start, to: target, progress: 5), target)
        // Ease-out: halfway through time is most of the way there.
        let halfway = SmoothScrollPlanner.offset(from: start, to: target, progress: 0.5)
        XCTAssertGreaterThan(halfway.y, start.y + (target.y - start.y) / 2)
    }

    func testSmoothScrollAnimationLandsExactlyOnTarget() {
        var animation = SmoothScrollAnimation(
            startOffset: CGPoint(x: 0, y: 0),
            targetOffset: CGPoint(x: 0, y: 300),
            duration: 0.3)
        XCTAssertEqual(animation.offset(at: 100), CGPoint(x: 0, y: 300),
                       "unstamped animation reports its target, never a mid-flight guess")
        animation.startTimestamp = 100
        XCTAssertFalse(animation.isComplete(at: 100.1))
        XCTAssertEqual(animation.offset(at: 100 + 1), CGPoint(x: 0, y: 300))
        XCTAssertTrue(animation.isComplete(at: 100.3))
    }

    // MARK: - Editor view font & theme application

    func testPreferredPointSizeOverridesEditorFontMetrics() {
        let view = MetalEditorView(text: "hello")
        view.preferredPointSize = 28
        XCTAssertEqual(view.currentFontMetrics.pointSize, 28, accuracy: 0.001)
        view.preferredPointSize = 11
        XCTAssertEqual(view.currentFontMetrics.pointSize, 11, accuracy: 0.001)
    }

    func testApplySettingsThemeRecordsExplicitnessForContrastSwap() {
        let view = MetalEditorView(text: "hello")
        view.applySettingsTheme(.dracula, explicitly: true)
        XCTAssertTrue(view.themeSetExplicitly)
        XCTAssertEqual(view.theme, .dracula)
        view.applySettingsTheme(.kestrelNight, explicitly: false)
        XCTAssertFalse(view.themeSetExplicitly,
                       "automatic re-arms the Increase-Contrast swap")
    }
}
