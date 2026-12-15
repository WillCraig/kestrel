import SwiftUI

@main
struct KestrelApp: App {
    // Bridges UIKit scene configuration (multiple scenes, external
    // display) into the SwiftUI lifecycle. See Scenes/ExternalDisplay.swift.
    @UIApplicationDelegateAdaptor(KestrelAppDelegate.self) private var appDelegate

    init() {
        // Startup budget (issue #9): start the launch clock as early
        // as the lifecycle allows, run deferred work after the
        // first frame, and record the measured total in the
        // on-device baseline. A harness measuring a warm launch can
        // pass --kestrel-warm-launch; every other process start is a
        // cold launch by definition.
        LaunchProfiler.shared.begin(.launch)
        LaunchProfiler.shared.begin(.firstFrame)
        DeferredStartupTasks.shared.runWhenFirstFrameReady()
        LaunchProfiler.shared.whenFirstFrameReady {
            let kind: LaunchKind = ProcessInfo.processInfo.arguments
                .contains("--kestrel-warm-launch") ? .warm : .cold
            if let total = LaunchProfiler.shared.snapshot.totalLaunchMilliseconds {
                LaunchBaseline.record(total, for: kind)
            }
        }
    }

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
