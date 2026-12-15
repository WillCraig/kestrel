import SwiftUI

/// Root of one editor window scene. All multi-window / adaptive-layout /
/// external-display behaviour lives in `Sources/Kestrel/Scenes/`; this view
/// only forwards the file the scene was opened for (issue #8).
struct ContentView: View {
    var initialFile: FileReference?

    var body: some View {
        EditorWindowView(initialFile: initialFile)
    }
}
