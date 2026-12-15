import SwiftUI

/// Disk-vs-buffer diff sheet for an external-change conflict
/// (issue #50): line hunks from `LineDiffer` (the source-control
/// differ, reused rather than reinvented), disk side as `old`,
/// buffer side as `new` — so `+` lines are your unsaved edits and
/// `−` lines are what the other writer changed. A deleted file
/// diffs against empty (every buffer line reads as added).
struct ExternalChangeDiffView: View {
    let path: String
    let bufferText: String
    var onReload: () -> Void
    var onClose: () -> Void

    @State private var diskText: String = ""
    @State private var hunks: [DiffHunk] = []
    @State private var fileDeleted = false

    private var fileName: String {
        (path as NSString).lastPathComponent
    }

    var body: some View {
        NavigationStack {
            Group {
                if hunks.isEmpty {
                    ContentUnavailableView(
                        "No Differences",
                        systemImage: "doc.text",
                        description: Text(
                            "The file on disk and your buffer currently match."))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(hunks) { hunk in
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(hunk.header)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                                        diffRow(line)
                                    }
                                }
                            }
                        }
                        .padding()
                    }
                }
            }
            .navigationTitle(fileName)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Keep Mine") { onClose() }
                }
                if !fileDeleted {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Reload Disk Version", role: .destructive) {
                            onReload()
                        }
                    }
                }
            }
            .onAppear(perform: loadDiff)
        }
        .presentationDetents([.medium, .large])
    }

    private func loadDiff() {
        let url = URL(fileURLWithPath: path)
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            diskText = text
            fileDeleted = false
        } else {
            diskText = ""
            fileDeleted = true
        }
        hunks = LineDiffer.displayHunks(old: diskText, new: bufferText)
    }

    private func diffRow(_ line: DiffLine) -> some View {
        let marker: String
        let color: Color
        switch line.kind {
        case .added:
            marker = "+"
            color = .green
        case .removed:
            marker = "−"
            color = .red
        case .context:
            marker = " "
            color = .primary
        }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(marker)
                .font(.caption.monospaced())
                .foregroundStyle(color)
                .frame(width: 10)
            Text(line.text.trimmingCharacters(in: .newlines))
                .font(.caption.monospaced())
                .foregroundStyle(color)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .accessibilityLabel(accessibilityText(for: line))
    }

    private func accessibilityText(for line: DiffLine) -> String {
        let text = line.text.trimmingCharacters(in: .newlines)
        switch line.kind {
        case .added: return "Added in your buffer: \(text)"
        case .removed: return "Only on disk: \(text)"
        case .context: return text
        }
    }
}

/// Launch-time crash-recovery sheet (issue #50): every swap entry
/// core's store still holds, oldest first, each restorable into a
/// dirty editor buffer or discardable. Restoring keeps the entry
/// until the buffer saves cleanly (core's flow); discarding is
/// immediate and permanent.
struct RecoveryRestoreView: View {
    let entries: [RecoveryEntry]
    var onRestore: (RecoveryEntry) -> Void
    var onDiscard: (RecoveryEntry) -> Void
    var onDiscardAll: () -> Void
    var onClose: () -> Void

    private static let savedDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Kestrel didn't quit cleanly last time. "
                        + "These buffers hold changes that never reached "
                        + "their files. Restoring reopens each one with "
                        + "its recovered text; discarding loses it for good.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.badge.clock")
                            Text(entry.displayName)
                                .font(.headline)
                            Spacer()
                            Button("Restore") { onRestore(entry) }
                                .buttonStyle(.borderedProminent)
                            Button("Discard", role: .destructive) {
                                onDiscard(entry)
                            }
                        }
                        Text(entry.targetPath.isEmpty ? entry.key : entry.targetPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text("Saved \(Self.savedDateFormatter.string(from: entry.savedAt))"
                            + " · \(entry.payloadLen) bytes")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(
                        "\(entry.displayName), saved "
                            + "\(Self.savedDateFormatter.string(from: entry.savedAt)), "
                            + "\(entry.payloadLen) bytes of unsaved changes")
                }
            }
            .navigationTitle("Recover Unsaved Changes")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Discard All", role: .destructive) {
                        onDiscardAll()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { onClose() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled()
    }
}
