import Foundation

/// What should happen when a file (a dragged tab, a file-browser row, or a
/// file dropped from the Files app) is released over an editor window.
public enum FileDropAction: Equatable {
    /// Drop landed inside the tab bar: just select the file in this window.
    case selectInCurrentWindow(FileReference)
    /// Drop landed outside the tab bar ("drag a tab out"): open the file in
    /// a brand-new Stage Manager window via `openWindow(id:value:)`.
    case openInNewWindow(FileReference)
    case ignored
}

/// Pure decision logic for drag-and-drop between windows, kept out of the
/// views so it can be unit-tested without a live drag session.
public enum FileDropPolicy {
    public static func action(for file: FileReference?, isDropInsideTabBar: Bool) -> FileDropAction {
        guard let file, !file.path.isEmpty else { return .ignored }
        return isDropInsideTabBar ? .selectInCurrentWindow(file) : .openInNewWindow(file)
    }

    /// Whether opening `file` should create a new window rather than focus
    /// the tab in the current window. A file that is already open here is
    /// focused in place, unless the caller forces a new window (the
    /// "Open in New Window" command / context menu).
    public static func shouldOpenNewWindow(
        file: FileReference,
        openFileIDsInCurrentWindow: Set<String>,
        forceNewWindow: Bool = false
    ) -> Bool {
        forceNewWindow || !openFileIDsInCurrentWindow.contains(file.id)
    }

    /// Recovers a `FileReference` from dragged plain text: either the JSON
    /// our own tabs drag, or a bare file path dragged from another app.
    public static func fileReference(fromDraggedText text: String) -> FileReference? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let data = trimmed.data(using: .utf8),
           let reference = try? JSONDecoder().decode(FileReference.self, from: data),
           !reference.path.isEmpty {
            return reference
        }
        return FileReference(path: trimmed)
    }

    /// Recovers a `FileReference` from dragged data (our tabs drag
    /// `UTType.data` holding JSON).
    public static func fileReference(fromDraggedData data: Data) -> FileReference? {
        if let reference = try? JSONDecoder().decode(FileReference.self, from: data),
           !reference.path.isEmpty {
            return reference
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return fileReference(fromDraggedText: text)
    }
}
