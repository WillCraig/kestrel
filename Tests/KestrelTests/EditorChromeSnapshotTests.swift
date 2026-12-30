import Foundation
import SnapshotTesting
import SwiftUI
import UIKit
import XCTest

@testable import Kestrel

/// In-process snapshot tests for the editor chrome (issue #261,
/// Wave 2 of the fast agent-loop work): the tab bar, status line,
/// Quick Open and the command palette render through a
/// `UIHostingController` at 820pt and 1180pt, in light and dark
/// colour schemes, at the standard (`large`) and first
/// accessibility (`accessibility1`) Dynamic Type sizes — 32
/// combinations via Point-Free's swift-snapshot-testing.
///
/// Why this layer exists: contrast/layout regressions used to be
/// found only by slow end-to-end UI tests, bisected by hand
/// against the full accessibility audit (PR #256). These images
/// fail in seconds through `scripts/dev.sh unit …` and the diff
/// shows the exact component. The full XCUITest audit in
/// `scripts/test-gate.sh all` remains the final authority — this
/// is the fast inner loop, not a replacement. The whole editor is
/// deliberately *not* snapshotted here: UIKit/Metal content does
/// not render reliably offscreen (`ImageRenderer` likewise).
///
/// Fixtures embody the PR #256 accessibility lessons so they stay
/// visible in the images: icon-only buttons with labels (tab
/// close ×, new-scratch +, palette close), a long tab title that
/// middle-truncates at standard sizes and wraps at accessibility
/// sizes, a dirty tab, and status-line text (Vim pill, problems
/// button, Ln/Col).
///
/// Recording/updating references: run the suite once with
/// `SNAPSHOT_TESTING_RECORD=all` in the environment (see the
/// `recording` switch below), review the PNGs under
/// `__Snapshots__/EditorChromeSnapshotTests/`, then commit only
/// the reference images — never failure diffs. See
/// docs/testing.md, "Contrast, snapshot, preview, and final-gate
/// layers".
@MainActor
final class EditorChromeSnapshotTests: XCTestCase {

    /// Recording switch (docs/testing.md, "Snapshot tests" layer): set
    /// `SNAPSHOT_TESTING_RECORD=all` in the environment of the
    /// test run to (re)record reference images from the current
    /// rendering. Unset/`missing` asserts against the committed
    /// references. The library would read this env var itself;
    /// resolving it here makes the recording run work identically
    /// through `scripts/dev.sh unit …`.
    private var recording: Bool? {
        ProcessInfo.processInfo.environment["SNAPSHOT_TESTING_RECORD"] == "all"
            ? true : nil
    }

    // MARK: - Snapshot matrix

    private struct Combo {
        let width: CGFloat
        let scheme: ColorScheme
        let schemeName: String
        let typeSize: DynamicTypeSize
        let typeName: String

        var isLight: Bool { scheme == .light }

        var contentSizeCategory: UIContentSizeCategory {
            typeSize.isAccessibilitySize ? .accessibilityMedium : .large
        }

        var name: String { "\(Int(width))-\(schemeName)-\(typeName)" }
    }

    private var combos: [Combo] {
        [820, 1180].flatMap { width in
            [(ColorScheme.light, "light"), (ColorScheme.dark, "dark")].flatMap { scheme, schemeName in
                [(DynamicTypeSize.large, "large"),
                 (DynamicTypeSize.accessibility1, "ax1")].map { typeSize, typeName in
                    Combo(width: CGFloat(width), scheme: scheme, schemeName: schemeName,
                          typeSize: typeSize, typeName: typeName)
                }
            }
        }
    }

    /// Measures `view` at `combo.width` in a `UIHostingController`
    /// (height hugs the content unless `fixedHeight` is given —
    /// the palettes use the window's real 440pt sheet detent),
    /// then snapshots it through swift-snapshot-testing's SwiftUI
    /// strategy, which hosts the view in its own
    /// `UIHostingController` at the fixed size with the combo's
    /// trait overrides. (Snapshotting a hand-hosted `UIView`
    /// instead shifts SwiftUI `List` rows sideways — icons and
    /// badges clip at both edges; verified by inspection of the
    /// first recording. The library strategy sizes its host
    /// window correctly.) `perceptualPrecision` absorbs sub-pixel
    /// anti-aliasing jitter (and a blinking search caret) without
    /// letting a layout or colour change pass.
    private func assertChromeSnapshot<V: View>(
        _ view: V,
        combo: Combo,
        fillColor: Color,
        fixedHeight: CGFloat? = nil,
        testName: String = #function,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let traits = UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: combo.isLight ? .light : .dark),
            UITraitCollection(preferredContentSizeCategory: combo.contentSizeCategory),
        ])

        let measurer = UIHostingController(rootView: view
            .environment(\.colorScheme, combo.scheme)
            .environment(\.dynamicTypeSize, combo.typeSize))
        measurer.overrideUserInterfaceStyle = combo.isLight ? .light : .dark
        let fittingHeight = measurer.sizeThatFits(
            in: CGSize(width: combo.width, height: CGFloat.greatestFiniteMagnitude)).height
        let height = fixedHeight ?? fittingHeight

        // Fill the fixed size like the real window chrome does (a
        // tab/status bar stretches edge to edge; its own
        // background must cover the whole row, not hug the tabs).
        // Measured first, unwrapped, so `.infinity` cannot poison
        // the hug height.
        let hosted = view
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(fillColor)

        assertSnapshot(
            of: hosted,
            as: .image(
                drawHierarchyInKeyWindow: true,
                precision: 0.999,
                perceptualPrecision: 0.99,
                layout: .fixed(width: combo.width, height: height),
                traits: traits),
            named: combo.name,
            record: recording,
            file: file,
            testName: testName,
            line: line)
    }

    // MARK: - Tab bar

    func testTabBarSnapshots() throws {
        let model = try makeTabBarModel()
        for combo in combos {
            let theme = combo.isLight
                ? EditorFrameBuilder.Theme.kestrelDay
                : EditorFrameBuilder.Theme.kestrelNight
            assertChromeSnapshot(
                EditorTabBarView(
                    model: model,
                    panelBackground: SidebarChrome.panelBackground(
                        isLightTheme: combo.isLight, increasedContrast: false),
                    isLightTheme: combo.isLight,
                    editorBackground: Color(editorRGBA: theme.background),
                    onCloseTab: { _ in },
                    onOpenInNewWindow: { _ in },
                    onNewScratchFile: {}),
                combo: combo,
                fillColor: SidebarChrome.panelBackground(
                    isLightTheme: combo.isLight, increasedContrast: false))
        }
    }

    /// Three sample tabs (the middle one dirty, so the unsaved dot
    /// shows) plus a long-named tab: middle-truncates at standard
    /// sizes, wraps at accessibility sizes (PR #256 lesson). Temp
    /// paths never render in the tab bar — only display names do —
    /// so the per-run temp directory cannot leak into the image.
    private func makeTabBarModel() throws -> EditorWindowModel {
        let model = EditorWindowModel()
        let notes = try XCTUnwrap(
            model.nativeDocument(forPath: SampleProject.notesPath))
        _ = try notes.insertText("!")
        XCTAssertTrue(model.document(forPath: SampleProject.notesPath)?.isDirty ?? false)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KestrelSnapshotTabs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let longNamed = dir.appendingPathComponent(
            "a-very-long-document-title-that-wraps-in-the-tab-bar.swift")
        try "let x = 1\n".write(to: longNamed, atomically: true, encoding: .utf8)
        XCTAssertTrue(model.openTextFile(at: longNamed))
        // Keep the first sample selected so its close × (icon-only,
        // labelled "Close …") and accent rule are in frame.
        model.selectedFileID = SampleProject.solutionPath
        return model
    }

    // MARK: - Status line

    func testStatusLineSnapshots() async throws {
        let model = EditorWindowModel()
        let solution = try XCTUnwrap(
            model.nativeDocument(forPath: SampleProject.solutionPath))
        _ = try solution.insertText("!")
        model.selectedFileID = SampleProject.solutionPath
        model.cursorLine = 12
        model.cursorColumn = 34

        let vimUI = makeVimUIState()
        let sourceControl = SourceControlModel()
        let taskRunner = try await makeTaskRunnerWithProblems()

        for combo in combos {
            let theme = combo.isLight
                ? EditorFrameBuilder.Theme.kestrelDay
                : EditorFrameBuilder.Theme.kestrelNight
            assertChromeSnapshot(
                EditorStatusBarView(
                    mode: .regular,
                    model: model,
                    vimUI: vimUI,
                    sourceControl: sourceControl,
                    taskRunner: taskRunner,
                    panelBackground: SidebarChrome.panelBackground(
                        isLightTheme: combo.isLight, increasedContrast: false),
                    vimModeColor: Color(editorRGBA: theme.vimPalette.color(for: .normal)),
                    onShowProblems: {}),
                combo: combo,
                fillColor: SidebarChrome.panelBackground(
                    isLightTheme: combo.isLight, increasedContrast: false))
        }
    }

    private func makeVimUIState() -> VimUIState {
        let suiteName = "KestrelSnapshotTests.vim"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let vimUI = VimUIState(defaults: defaults)
        vimUI.apply(snapshot: VimSnapshot(
            mode: .normal, text: "", cursor: 0, modified: true,
            showMode: true, showCmd: true, showcmdText: "2d",
            pendingKeys: "2d", pendingOperator: nil, typedCount: nil,
            exInput: nil, searchInput: nil, incsearchRange: nil,
            visualSelections: [], sneakEnabled: false, whichKeyDelayMs: 0,
            whichKeyHints: [], registers: [], effects: []))
        XCTAssertFalse(vimUI.modeIndicatorText.isEmpty, "status fixture needs the mode pill")
        return vimUI
    }

    /// Drives the scripted fake transport so the status line shows
    /// its "2 problems" button (PR #256 status-text lesson). The
    /// parser output is fixed strings, so the count is stable.
    private func makeTaskRunnerWithProblems() async throws -> TaskRunViewModel {
        let viewModel = TaskRunViewModel()
        let transport = ScriptedExecTransport(
            chunks: [
                (.stderr, "src/Main.java:14: error: ';' expected\n"),
                (.stderr, "src/Util.java:3: error: cannot find symbol\n"),
            ],
            outcome: .exited(1))
        let spec = TaskSpec(label: "Java: Build (Gradle)", command: "./gradlew",
                            args: ["build"], group: .build)
        viewModel.run(spec: spec, context: TaskContext(root: "/workspace"),
                      root: "/workspace", transport: transport)
        let deadline = Date().addingTimeInterval(10)
        while viewModel.isRunning && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(viewModel.problems.count, 2, "status fixture needs two problems")
        return viewModel
    }

    // MARK: - Quick Open palette

    func testQuickOpenSnapshots() throws {
        let documents = EditorWindowModel().documents
        let recents = [
            RecentFile(path: "/workspace/advent-of-code/day-01/solution.py",
                       lastOpenedAt: Date(timeIntervalSince1970: 0)),
            RecentFile(path: "/workspace/notes.md",
                       lastOpenedAt: Date(timeIntervalSince1970: 1)),
        ]
        let workspaceFiles = [
            URL(fileURLWithPath: "/workspace/src/EditorWindowView.swift"),
            URL(fileURLWithPath: "/workspace/src/vingt-quatre-heures-of-wrapping-title.swift"),
            URL(fileURLWithPath: "/workspace/README.md"),
        ]
        for combo in combos {
            assertChromeSnapshot(
                QuickOpenView(
                    recents: recents,
                    openDocuments: documents,
                    workspaceFiles: workspaceFiles,
                    onPick: { _ in },
                    onDismiss: {}),
                combo: combo,
                fillColor: Color(uiColor: .systemBackground),
                fixedHeight: 440)
        }
    }

    // MARK: - Command palette

    func testCommandPaletteSnapshots() throws {
        let commands = [
            PaletteCommand(id: "build", title: "Java: Build (Gradle)",
                           subtitle: "./gradlew build", systemImage: "hammer.fill",
                           action: {}),
            PaletteCommand(id: "run-file", title: "Run Current File",
                           subtitle: "python3 day-01/solution.py",
                           systemImage: "play.fill", action: {}),
            PaletteCommand(id: "long", title: "Toggle a Very Long Command Name That Wraps in the Palette",
                           subtitle: "Editor: Toggle Soft Wrap", systemImage: "text.wrap",
                           action: {}),
            PaletteCommand(id: "settings", title: "Open Settings",
                           systemImage: "gearshape", action: {}),
            PaletteCommand(id: "split", title: "Split Editor Right",
                           subtitle: "Window: New Editor to the Right",
                           systemImage: "rectangle.split.2x1", action: {}),
        ]
        for combo in combos {
            assertChromeSnapshot(
                CommandPaletteView(commands: commands, onDismiss: {}),
                combo: combo,
                fillColor: Color(uiColor: .systemBackground),
                fixedHeight: 440)
        }
    }
}
