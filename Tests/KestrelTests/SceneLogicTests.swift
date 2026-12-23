import XCTest
@testable import Kestrel

/// Unit tests for the multi-scene logic (issue #8): adaptive layout,
/// per-scene restoration, open-in-new-window policy, and the generated
/// scene manifest. No XCUITests tonight by instruction.
@MainActor
final class SceneLogicTests: XCTestCase {

    // MARK: - Adaptive layout

    func testSlideOverWidthUsesSlideOverLayout() {
        let mode = AdaptiveLayout.resolve(AdaptiveLayoutContext(
            containerWidth: 360, isHorizontalSizeClassRegular: false, isExternalDisplay: false))
        XCTAssertEqual(mode, .slideOver)
        XCTAssertFalse(mode.showsSidebarByDefault)
    }

    func testCompactSizeClassUsesCompactLayout() {
        let mode = AdaptiveLayout.resolve(AdaptiveLayoutContext(
            containerWidth: 600, isHorizontalSizeClassRegular: false, isExternalDisplay: false))
        XCTAssertEqual(mode, .compact)
    }

    func testFullWidthRegularUsesSplitSidebar() {
        let mode = AdaptiveLayout.resolve(AdaptiveLayoutContext(
            containerWidth: 1180, isHorizontalSizeClassRegular: true, isExternalDisplay: false))
        XCTAssertEqual(mode, .regular)
        XCTAssertTrue(mode.showsSidebarByDefault)
        XCTAssertFalse(mode.showsInspectorByDefault)
    }

    func testExternal4KUsesExternalLargeLayout() {
        // A 4K panel at 2x logical scale presents ~1920pt wide.
        let mode = AdaptiveLayout.resolve(AdaptiveLayoutContext(
            containerWidth: 1920, isHorizontalSizeClassRegular: true, isExternalDisplay: true))
        XCTAssertEqual(mode, .externalLarge)
        XCTAssertTrue(mode.showsSidebarByDefault)
        XCTAssertTrue(mode.showsInspectorByDefault)
        XCTAssertGreaterThan(mode.sidebarWidth, AdaptiveLayoutMode.regular.sidebarWidth)
    }

    func testSmallExternalDisplayStillGetsRegularLayout() {
        let mode = AdaptiveLayout.resolve(AdaptiveLayoutContext(
            containerWidth: 1280, isHorizontalSizeClassRegular: true, isExternalDisplay: true))
        XCTAssertEqual(mode, .regular)
    }

    // MARK: - Restoration state

    func testRestorationStateRoundTripsThroughJSON() throws {
        let state = EditorSceneRestorationState(
            selectedFilePath: SampleProject.solutionPath,
            openFilePaths: [SampleProject.solutionPath, SampleProject.inputPath],
            documentTexts: [SampleProject.solutionPath: "print(42)\n"],
            cursorLine: 7,
            cursorColumn: 3,
            sidebarVisible: false,
            layoutModeRawValue: AdaptiveLayoutMode.externalLarge.rawValue
        )
        let decoded = EditorSceneRestorationState.decoded(from: try state.encoded())
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(EditorSceneRestorationState.decoded(fromJSONString: state.encodedJSONString), state)
    }

    func testRestorationStateDecodingRejectsGarbage() {
        XCTAssertNil(EditorSceneRestorationState.decoded(fromJSONString: ""))
        XCTAssertNil(EditorSceneRestorationState.decoded(fromJSONString: "not json"))
        XCTAssertNil(EditorSceneRestorationState.decoded(from: Data([0x00, 0x01])))
    }

    func testModelRestoresSelectionCursorAndEditedText() {
        let model = EditorWindowModel()
        model.updateText("answer = 42\n", forPath: SampleProject.solutionPath)
        model.select(path: SampleProject.inputPath)
        model.cursorLine = 2
        model.cursorColumn = 5
        model.sidebarVisible = false

        let restored = EditorWindowModel(restoration: model.restorationState(layoutMode: .regular))

        XCTAssertEqual(restored.selectedFileID, SampleProject.inputPath)
        XCTAssertEqual(restored.cursorLine, 2)
        XCTAssertEqual(restored.cursorColumn, 5)
        XCTAssertFalse(restored.sidebarVisible)
        XCTAssertTrue(restored.selectedDocument?.text.contains("1000") ?? false)
        XCTAssertEqual(restored.document(forPath: SampleProject.solutionPath)?.text, "answer = 42\n")
        XCTAssertTrue(restored.document(forPath: SampleProject.solutionPath)?.isDirty ?? false)
    }

    func testModelInitialFileSelectsThatDocument() {
        let model = EditorWindowModel(initialFile: FileReference(path: SampleProject.notesPath))
        XCTAssertEqual(model.selectedFileID, SampleProject.notesPath)
    }

    func testModelOpensUnknownFileAsEmptyDocument() {
        let model = EditorWindowModel()
        let document = model.open(FileReference(path: "advent-of-code/day-02/solution.py"))
        XCTAssertEqual(document.displayName, "solution.py")
        XCTAssertEqual(model.selectedFileID, document.id)
        // Opening it again focuses the same document instead of duplicating.
        _ = model.open(FileReference(path: "advent-of-code/day-02/solution.py"))
        XCTAssertEqual(model.documents.filter { $0.path == "advent-of-code/day-02/solution.py" }.count, 1)
    }

    func testPerScenePersistenceRoundTrip() {
        let defaults = UserDefaults(suiteName: "KestrelSceneLogicTests")!
        defaults.removePersistentDomain(forName: "KestrelSceneLogicTests")
        let key = EditorWindowModel.persistenceKey(scenePersistentIdentifier: "scene-123.externalDisplay")

        let model = EditorWindowModel()
        model.select(path: SampleProject.notesPath)
        model.saveRestoration(to: defaults, key: key, layoutMode: .externalLarge)

        let loaded = EditorWindowModel.loadRestoration(from: defaults, key: key)
        XCTAssertEqual(loaded?.selectedFilePath, SampleProject.notesPath)
        XCTAssertEqual(loaded?.layoutModeRawValue, AdaptiveLayoutMode.externalLarge.rawValue)
        XCTAssertNil(EditorWindowModel.loadRestoration(from: defaults, key: "missing"))
    }

    func testUserActivityRoundTrip() {
        let model = EditorWindowModel()
        model.select(path: SampleProject.solutionPath)
        model.updateText("x = 1\n", forPath: SampleProject.solutionPath)

        let activity = model.makeUserActivity(layoutMode: .slideOver)
        let restored = EditorWindowModel.restorationState(from: activity)

        XCTAssertEqual(activity.activityType, EditorWindowModel.userActivityType)
        XCTAssertEqual(restored?.selectedFilePath, SampleProject.solutionPath)
        XCTAssertEqual(restored?.documentTexts[SampleProject.solutionPath], "x = 1\n")
        XCTAssertNil(EditorWindowModel.restorationState(from: NSUserActivity(activityType: "other.type")))
        XCTAssertNil(EditorWindowModel.restorationState(from: nil))
    }

    // MARK: - Open-in-new-window policy

    func testDropInsideTabBarSelectsDropOutsideOpensNewWindow() {
        let file = FileReference(path: SampleProject.solutionPath)
        XCTAssertEqual(FileDropPolicy.action(for: file, isDropInsideTabBar: true), .selectInCurrentWindow(file))
        XCTAssertEqual(FileDropPolicy.action(for: file, isDropInsideTabBar: false), .openInNewWindow(file))
        XCTAssertEqual(FileDropPolicy.action(for: nil, isDropInsideTabBar: false), .ignored)
        XCTAssertEqual(
            FileDropPolicy.action(for: FileReference(path: ""), isDropInsideTabBar: false), .ignored)
    }

    func testShouldOpenNewWindowFocusesAlreadyOpenFileUnlessForced() {
        let open = FileReference(path: SampleProject.solutionPath)
        let other = FileReference(path: SampleProject.inputPath)
        let openIDs: Set<String> = [open.id]
        XCTAssertFalse(FileDropPolicy.shouldOpenNewWindow(file: open, openFileIDsInCurrentWindow: openIDs))
        XCTAssertTrue(FileDropPolicy.shouldOpenNewWindow(
            file: open, openFileIDsInCurrentWindow: openIDs, forceNewWindow: true))
        XCTAssertTrue(FileDropPolicy.shouldOpenNewWindow(file: other, openFileIDsInCurrentWindow: openIDs))
    }

    func testFileReferenceSurvivesDragEncodingAndTextFallback() throws {
        let file = FileReference(path: "advent-of-code/day-03/input.txt")
        let data = try JSONEncoder().encode(file)
        XCTAssertEqual(FileDropPolicy.fileReference(fromDraggedData: data), file)
        XCTAssertEqual(
            FileDropPolicy.fileReference(fromDraggedText: " advent-of-code/day-03/input.txt\n"), file)
        XCTAssertNil(FileDropPolicy.fileReference(fromDraggedText: "   "))
        XCTAssertEqual(file.displayName, "input.txt")
        XCTAssertEqual(file.directoryName, "advent-of-code/day-03")
    }

    // MARK: - Scene manifest (generated Info.plist)

    func testGeneratedInfoPlistEnablesMultipleScenesAndExternalDisplay() throws {
        let info = Bundle.main.infoDictionary
        XCTAssertEqual(info?["UIApplicationSupportsMultipleScenes"] as? Bool, true)

        let manifest = try XCTUnwrap(info?["UIApplicationSceneManifest"] as? [String: Any])
        XCTAssertEqual(manifest["UIApplicationSupportsMultipleSceneSessions"] as? Bool, true)

        let configurations = try XCTUnwrap(manifest["UISceneConfigurations"] as? [String: Any])
        let external = try XCTUnwrap(
            configurations[SceneManifestInfo.externalDisplayRolePlistKey] as? [[String: Any]])
        XCTAssertEqual(external.first?["UISceneConfigurationName"] as? String, "External Display")
        XCTAssertEqual(
            external.first?["UISceneDelegateClassName"] as? String,
            "Kestrel.ExternalDisplaySceneDelegate")
    }

    func testSceneIDsAreStableStrings() {
        XCTAssertEqual(SceneID.editor.rawValue, "editor")
        XCTAssertTrue(SceneManifestInfo.supportsMultipleSceneSessions)
        XCTAssertTrue(SceneManifestInfo.supportsMultipleScenes)
    }
}
