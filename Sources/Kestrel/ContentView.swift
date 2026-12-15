import SwiftUI

/// Placeholder editor surface. The real editor is a UIKit view that draws the
/// kestrel-core display list with Metal (see the backlog).
struct ContentView: View {
    @State private var text = "// Welcome to Kestrel\n"
    @StateObject private var remoteStore = RemoteHostStore()
    private let core = KestrelCore()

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
                    Text("core \(core.version)").font(.caption).foregroundStyle(.secondary)
                }
        }
    }
}
