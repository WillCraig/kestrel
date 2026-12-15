import SwiftUI

/// Root split view: workspace file browser (leading) + editor (detail).
///
/// Additive wiring for issue #10: the placeholder sidebar labels are
/// replaced by the real `FileBrowserSidebar` (folder picking, recents,
/// file tree), and the detail shows the selected workspace file — falling
/// back to the original scratch `TextEditor` when no file is open. The
/// real editor remains a UIKit/Metal view drawing the kestrel-core
/// display list (see the backlog); the bridge below is untouched.
struct ContentView: View {
    @StateObject private var session = WorkspaceSession()
    @State private var showFolderPicker = false
    @State private var text = "// Welcome to Kestrel\n// Open a folder from the sidebar to browse and edit real files.\n"
    private let core = KestrelCore()

    var body: some View {
        NavigationSplitView {
            FileBrowserSidebar(session: session) {
                showFolderPicker = true
            }
            .navigationBarTitleDisplayMode(.inline)
        } detail: {
            Group {
                if let fileURL = session.selectedFileURL {
                    WorkspaceDocumentEditor(fileURL: fileURL)
                } else {
                    TextEditor(text: $text)
                        .font(.system(.body, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .background(Color(red: 0x28 / 255, green: 0x2a / 255, blue: 0x36 / 255))
                        .foregroundStyle(Color(red: 0xf8 / 255, green: 0xf8 / 255, blue: 0xf2 / 255))
                        .accessibilityLabel("Scratch editor")
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showFolderPicker = true
                    } label: {
                        Label("Open Folder", systemImage: "folder.badge.plus")
                    }
                    .accessibilityLabel("Open folder")
                    .accessibilityHint("Choose a folder from Files to open as a workspace")
                }
                ToolbarItem(placement: .secondaryAction) {
                    Text("core \(core.version)").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .sheet(isPresented: $showFolderPicker) {
            WorkspaceFolderPicker(
                onPick: { url in
                    showFolderPicker = false
                    session.openFolder(at: url)
                },
                onCancel: {
                    showFolderPicker = false
                }
            )
        }
        .alert(
            "Workspace",
            isPresented: Binding(
                get: { session.errorMessage != nil },
                set: { if !$0 { session.clearError() } }
            ),
            presenting: session.errorMessage
        ) { _ in
            Button("OK", role: .cancel) { session.clearError() }
        } message: { message in
            Text(message)
        }
        .task {
            session.restoreMostRecent()
        }
    }
}
