import SwiftUI

@main
struct KestrelApp: App {
    // Bridges UIKit scene configuration (multiple scenes, external
    // display) into the SwiftUI lifecycle. See Scenes/ExternalDisplay.swift.
    @UIApplicationDelegateAdaptor(KestrelAppDelegate.self) private var appDelegate

    var body: some Scene {
        // One WindowGroup, many scenes: with multiple-scene support in the
        // manifest, Stage Manager (and `openWindow(id:)`) can create as
        // many editor windows as needed. `for: FileReference.self` lets
        // "open in new window" / dragging a tab out hand the new scene the
        // file to show; a plain launch gets a scene with no file value.
        WindowGroup("Editor", id: SceneID.editor.rawValue, for: FileReference.self) { $initialFile in
            ContentView(initialFile: initialFile)
        }
    }
}
