import SwiftUI
import UIKit

/// App delegate (bridged into the SwiftUI lifecycle with
/// `@UIApplicationDelegateAdaptor`) that hands the external-display scene
/// role to our own UIKit scene delegate instead of letting the system
/// mirror the main screen.
///
/// The `UIWindowSceneSessionRoleExternalDisplayNonInteractive` entry in
/// the scene manifest (`project.yml`) makes the system create a separate
/// scene — not a mirror — when an external display is connected; this
/// delegate names the configuration for that role.
final class KestrelAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if let shortcut = options.shortcutItem,
           let action = ScratchpadQuickAction(shortcutType: shortcut.type) {
            ScratchpadQuickActionCenter.shared.rememberForLaunch(action)
        }
        if connectingSceneSession.role == .windowExternalDisplayNonInteractive {
            let configuration = UISceneConfiguration(
                name: SceneManifestInfo.externalDisplayConfigurationName,
                sessionRole: connectingSceneSession.role
            )
            configuration.delegateClass = ExternalDisplaySceneDelegate.self
            return configuration
        }
        // Main windows: let SwiftUI own the scene configuration.
        return UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
    }

    func application(
        _ application: UIApplication,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        guard let action = ScratchpadQuickAction(shortcutType: shortcutItem.type) else {
            completionHandler(false)
            return
        }
        ScratchpadQuickActionCenter.shared.deliver(action)
        completionHandler(true)
    }
}

/// Scene delegate for the external display. Runs as its own scene (its own
/// `UIWindow`, its own `EditorWindowModel` restored from its own
/// `NSUserActivity` / per-scene defaults), so content on the big screen is
/// independent of — not a mirror of — the iPad's main window.
final class ExternalDisplaySceneDelegate: NSObject, UISceneDelegate {
    var window: UIWindow?
    private var model = EditorWindowModel()

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        // Signposted like the main scene's restore (issue #9);
        // first recorded duration wins across scenes.
        LaunchProfiler.shared.withInterval(.sessionRestore) {
            if let restored = EditorWindowModel.loadRestoration(
                from: .standard,
                key: Self.persistenceKey(for: scene)
            ) {
                model.apply(restored)
            }
        }
        if let userActivity = connectionOptions.userActivities.first,
           let restored = EditorWindowModel.restorationState(from: userActivity) {
            model.apply(restored)
        }

        let window = UIWindow(windowScene: windowScene)
        self.window = window
        window.rootViewController = UIHostingController(
            rootView: ExternalDisplayView(
                model: model,
                screenNativeSize: windowScene.screen.nativeBounds.size
            )
        )
        window.makeKeyAndVisible()
    }

    func scene(_ scene: UIScene, restoreInteractionStateWith stateRestorationActivity: NSUserActivity) {
        guard let restored = EditorWindowModel.restorationState(from: stateRestorationActivity) else { return }
        model.apply(restored)
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        model.saveRestoration(
            to: .standard,
            key: Self.persistenceKey(for: scene),
            layoutMode: .externalLarge
        )
    }

    static func persistenceKey(for scene: UIScene) -> String {
        EditorWindowModel.persistenceKey(scenePersistentIdentifier: scene.session.persistentIdentifier)
            + ".externalDisplay"
    }
}

/// What the external display shows: a wide, at-a-glance view of the same
/// project (file list + scrollable, selectable text) laid out for the
/// panel's real size via `AdaptiveLayout`. The scene role is
/// non-interactive by design — editing happens on the iPad (or with a
/// keyboard/cursor on the main scene) — so this surface is for reading
/// while you type on the main display.
struct ExternalDisplayView: View {
    @ObservedObject var model: EditorWindowModel
    var screenNativeSize: CGSize
    // Increase Contrast (issue #5): same black/white swap as the
    // main window chrome, so the big screen does not stay low-
    // contrast when the iPad's editor goes high-contrast.
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var chromeBackground: Color {
        colorSchemeContrast == .increased
            ? .black
            : Color(red: 0x28 / 255, green: 0x2a / 255, blue: 0x36 / 255)
    }

    private var editorForeground: Color {
        colorSchemeContrast == .increased
            ? .white
            : Color(red: 0xf8 / 255, green: 0xf8 / 255, blue: 0xf2 / 255)
    }

    var body: some View {
        GeometryReader { geometry in
            let mode = AdaptiveLayout.resolve(AdaptiveLayoutContext(
                containerWidth: Double(geometry.size.width),
                isHorizontalSizeClassRegular: true,
                isExternalDisplay: true
            ))

            VStack(spacing: 0) {
                HStack {
                    Label("Kestrel — External Display", systemImage: "display")
                        .font(.headline)
                    Spacer()
                    Text("\(Int(screenNativeSize.width)) × \(Int(screenNativeSize.height)) px")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(mode.rawValue)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.06))

                HStack(spacing: 0) {
                    List(selection: Binding(
                        get: { model.selectedFileID },
                        set: { if let id = $0 { model.select(path: id) } }
                    )) {
                        Section("Advent of Code") {
                            ForEach(model.documents) { document in
                                Label(document.displayName, systemImage: document.reference.symbolName)
                                    .tag(document.id)
                            }
                        }
                    }
                    .listStyle(.sidebar)
                    .frame(width: mode.sidebarWidth)
                    .accessibilityLabel("Files on external display")

                    Divider()

                    if let document = model.selectedDocument {
                        ScrollView {
                            Text(document.text.isEmpty ? "(empty)" : document.text)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        }
                        .accessibilityLabel("\(document.displayName) on external display")
                    } else {
                        ContentUnavailableView(
                            "No File Open",
                            systemImage: "display",
                            description: Text("Open a file on the iPad display to read it here.")
                        )
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .background(chromeBackground)
            .foregroundStyle(editorForeground)
        }
    }
}
