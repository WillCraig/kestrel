import AppIntents
import Foundation

/// Routes App Intent runs through the same entry point as the ⌘⇧J hot
/// action and the Home Screen quick actions (issue #71): the shared
/// `ScratchpadQuickActionCenter` holds the action as pending for a
/// window that has not appeared yet (cold launch) and posts it to the
/// window that is already open. The editor window claims the pending
/// action exactly once, so multiple windows do not each jump.
enum ScratchpadIntentRouting {
    static func openScratchpad(center: ScratchpadQuickActionCenter = .shared) {
        center.deliver(.open)
    }

    static func newScratchFile(center: ScratchpadQuickActionCenter = .shared) {
        center.deliver(.newFile)
    }
}

/// "Open Scratchpad in Kestrel" — Shortcuts, Siri, and Spotlight.
struct OpenScratchpadIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Scratchpad"
    static let description = IntentDescription("Opens Kestrel in the Scratchpad folder.")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        // `deliver` posts a notification; keep it on the main actor so
        // the already-open window receives it there.
        await MainActor.run {
            ScratchpadIntentRouting.openScratchpad()
        }
        return .result()
    }
}

/// "New Scratch File in Kestrel" — creates a timestamped file via
/// `ScratchpadNewFileCreator` (issue #73 adopts it for the palette and
/// sidebar), then opens Kestrel in the Scratchpad. If creation fails,
/// the Scratchpad still opens so the run lands somewhere useful.
struct NewScratchFileIntent: AppIntent {
    static let title: LocalizedStringResource = "New Scratch File"
    static let description = IntentDescription(
        "Creates a new timestamped file in the Scratchpad and opens Kestrel there.")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        if let resolution = try? await ScratchpadStore().resolve() {
            _ = try? ScratchpadNewFileCreator().create(in: resolution.location.url)
        }
        await MainActor.run {
            ScratchpadIntentRouting.newScratchFile()
        }
        return .result()
    }
}

/// App Shortcuts phrases for Shortcuts, Siri, and Spotlight (issue #72).
struct KestrelShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenScratchpadIntent(),
            phrases: [
                "Open Scratchpad in \(.applicationName)",
                "Open the Scratchpad in \(.applicationName)",
            ],
            shortTitle: "Open Scratchpad",
            systemImageName: "square.and.pencil")
        AppShortcut(
            intent: NewScratchFileIntent(),
            phrases: [
                "New Scratch File in \(.applicationName)",
                "Create a new scratch file in \(.applicationName)",
            ],
            shortTitle: "New Scratch File",
            systemImageName: "doc.badge.plus")
    }
}
