import Foundation
import SwiftUI

/// Editor pane for one text file inside the open workspace.
///
/// Loads the file as UTF-8 text, edits in a monospaced `TextEditor`
/// (the Metal surface from kestrel-core replaces this later), and saves
/// back atomically — ⌘S or the Save button. Non-UTF-8/binary files get
/// an explicit unavailable state instead of garbage text. Access rides on
/// the workspace folder's security-scoped grant, held by `WorkspaceSession`
/// for as long as the workspace is open.
struct WorkspaceDocumentEditor: View {
    let fileURL: URL

    @State private var text = ""
    @State private var savedText = ""
    @State private var loadError: String?

    private var isDirty: Bool {
        text != savedText
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(fileURL.lastPathComponent)
                    .font(.headline)
                    .lineLimit(1)
                if isDirty {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 8, height: 8)
                        .accessibilityLabel("Unsaved changes")
                }
                Spacer()
                Button(action: save) {
                    Label("Save", systemImage: "square.and.arrow.down")
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(isDirty == false || loadError != nil)
                .accessibilityLabel("Save file")
                .accessibilityHint("Writes changes back to \(fileURL.lastPathComponent)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            if let loadError {
                ContentUnavailableView {
                    Label("Can't open this file", systemImage: "doc.questionmark")
                } description: {
                    Text(loadError)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TextEditor(text: $text)
                    .font(.system(.body, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .background(Color(red: 0x28 / 255, green: 0x2a / 255, blue: 0x36 / 255))
                    .foregroundStyle(Color(red: 0xf8 / 255, green: 0xf8 / 255, blue: 0xf2 / 255))
                    .accessibilityLabel("Editor for \(fileURL.lastPathComponent)")
            }
        }
        .task(id: fileURL) {
            load()
        }
    }

    private func load() {
        do {
            let loaded = try String(contentsOf: fileURL, encoding: .utf8)
            text = loaded
            savedText = loaded
            loadError = nil
        } catch {
            text = ""
            savedText = ""
            loadError = "“\(fileURL.lastPathComponent)” isn't readable UTF-8 text, so Kestrel can't edit it here. \(error.localizedDescription)"
        }
    }

    private func save() {
        do {
            try text.write(to: fileURL, atomically: true, encoding: .utf8)
            savedText = text
            loadError = nil
        } catch {
            loadError = "Couldn't save “\(fileURL.lastPathComponent)”. \(error.localizedDescription)"
        }
    }
}
