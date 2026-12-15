import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// Identifiers for the app's SwiftUI window groups and scene-manifest entries.
///
/// The raw values must stay in sync with `project.yml`: XcodeGen writes them
/// into `UIApplicationSceneManifest`, and `openWindow(id:)` looks scenes up
/// by the same string at runtime.
public enum SceneID: String, CaseIterable {
    /// The (multi-instance) editor window group: one scene per `WindowGroup`
    /// instance, so Stage Manager can open several at once.
    case editor = "editor"
}

/// Constants describing the scene manifest emitted from `project.yml`.
///
/// Multiple-scene support on iPad needs both the legacy
/// `UIApplicationSupportsMultipleScenes` key and the modern
/// `UIApplicationSupportsMultipleSceneSessions` manifest key; the tests
/// assert the generated plist actually contains both.
public enum SceneManifestInfo {
    public static let supportsMultipleScenes = true
    public static let supportsMultipleSceneSessions = true
    public static let externalDisplayConfigurationName = "External Display"
    public static let externalDisplayRolePlistKey = "UIWindowSceneSessionRoleExternalDisplayNonInteractive"
}

/// A reference to a project file. This is the value type handed to
/// `openWindow(id:value:)` to open a file in its own editor window, and the
/// payload dragged out of the tab bar / file browser to create that window.
public struct FileReference: Codable, Hashable, Identifiable, Transferable {
    public let path: String

    public var id: String { path }

    public init(path: String) {
        self.path = path.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init(url: URL) {
        self.init(path: url.path)
    }

    public var displayName: String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    public var directoryName: String {
        let dir = (path as NSString).deletingLastPathComponent
        return dir.isEmpty ? path : dir
    }

    public var fileExtension: String {
        (path as NSString).pathExtension.lowercased()
    }

    /// SF Symbol used in the file browser for this file's type.
    public var symbolName: String {
        switch fileExtension {
        case "py": return "doc.text"
        case "txt": return "doc.plaintext"
        case "md": return "doc.richtext"
        case "swift": return "swift"
        case "rs": return "hammer"
        case "ts", "js": return "textformat"
        default: return "doc"
        }
    }

    public static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType.data)
    }
}
