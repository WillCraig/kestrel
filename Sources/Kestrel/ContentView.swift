import SwiftUI

/// Placeholder editor surface. The real editor is a UIKit view that draws the
/// kestrel-core display list with Metal (see the backlog).
struct ContentView: View {
    private static let welcomeText = "// Welcome to Kestrel\n"

    @State private var text = ContentView.welcomeText
    @StateObject private var remoteStore = RemoteHostStore()
    private let core = KestrelCore()

    init() {
        // Seed the engine buffer. The C ABI has no read-back yet, so the
        // TextEditor below still owns the displayed text; the toolbar
        // count comes from the engine buffer.
        _ = core.insert(Self.welcomeText, atCharIndex: 0)
    }

    var body: some View {
        NavigationSplitView {
            List {
                Label("Files", systemImage: "folder")
                Label("Search", systemImage: "magnifyingglass")
                Label("Source Control", systemImage: "arrow.triangle.branch")

                Section("Development") {
                    NavigationLink {
                        RemoteHostsView()
                            .environmentObject(remoteStore)
                    } label: {
                        Label("Remote Hosts", systemImage: "server.rack")
                    }
                    .accessibilityIdentifier("sidebar.remoteHosts")
                }
            }
            .navigationTitle("Kestrel")
        } detail: {
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .background(Color(red: 0x28 / 255, green: 0x2a / 255, blue: 0x36 / 255))
                .foregroundStyle(Color(red: 0xf8 / 255, green: 0xf8 / 255, blue: 0xf2 / 255))
                .toolbar {
                    Text("core \(core.version) · \(core.characterCount) chars").font(.caption).foregroundStyle(.secondary)
                }
        }
    }
}
