import UIKit

/// How urgently an announcement should be spoken: `.high` cannot
/// be interrupted by other VoiceOver speech (used for new errors),
/// `.normal` queues behind it (used for results and resolutions).
public enum EditorAnnouncementPriority {
    case normal
    case high
}

/// Sink for spoken editor announcements. The editor view posts
/// through this protocol instead of calling `UIAccessibility`
/// directly, so unit tests can substitute a spy and assert exactly
/// what VoiceOver would have said when diagnostics change or a
/// rotor jump lands — the announcement itself is otherwise
/// invisible to tests.
public protocol AccessibilityAnnouncer {
    func announce(_ message: String, priority: EditorAnnouncementPriority)
}

/// The production announcer: posts a VoiceOver `.announcement`.
/// Announcements (not `.layoutChanged`/`.screenChanged`) are right
/// for diagnostics and task results — discrete events with no new
/// focusable target; focus stays where the user put it.
public struct SystemAccessibilityAnnouncer: AccessibilityAnnouncer {
    public init() {}

    public func announce(_ message: String, priority: EditorAnnouncementPriority) {
        switch priority {
        case .high:
            // Carrying the priority as an attributed-string attribute
            // is what keeps the message from being dropped when
            // VoiceOver is mid-sentence reading other content.
            let attributed = NSAttributedString(
                string: message,
                attributes: [
                    .accessibilitySpeechAnnouncementPriority:
                        UIAccessibilityPriority.high,
                ])
            UIAccessibility.post(notification: .announcement, argument: attributed)
        case .normal:
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }
}

/// Speaking announcements from SwiftUI chrome (save results,
/// task results, large-file mode changes) without importing UIKit
/// plumbing at every call site. Wording comes from
/// `EditorAccessibilityPlanner`, so spoken results are phrased
/// consistently wherever they are produced.
public enum EditorAccessibilityAnnouncer {
    /// Posts `message` as a VoiceOver announcement.
    public static func announce(
        _ message: String,
        priority: EditorAnnouncementPriority = .normal
    ) {
        SystemAccessibilityAnnouncer().announce(message, priority: priority)
    }

    /// Announces a finished task's result (build/run/test):
    /// "Build finished. 0 errors." / "Run tests failed. 2 failed."
    public static func announceTaskResult(
        taskName: String,
        succeeded: Bool,
        detail: String = ""
    ) {
        let announcement = EditorAccessibilityPlanner.taskResultAnnouncement(
            taskName: taskName, succeeded: succeeded, detail: detail)
        announce(
            announcement.message,
            priority: announcement.isUrgent ? .high : .normal)
    }
}
