import Foundation
import KestrelEditor

/// Native engine oracle for external-change classification (issue #50).
///
/// Seeds a fresh `KestrelEditor.Editor` with the saved text (its saved
/// baseline), replays the live buffer as a select-all + paste edit, and
/// asks the engine to compare saved/disk/buffer state. Production
/// documents classify directly through
/// `NativeEditorDocument.checkExternalChange(diskBytes:)`; this helper is
/// retained as the parity oracle for tests and as a native Swift API
/// independent of the C-ABI bridge.
enum CoreExternalClassifier {
    static func classify(
        savedText: String,
        bufferText: String,
        diskBytes: [UInt8]?
    ) -> ExternalChangeVerdict? {
        let editor = KestrelEditor.Editor.fromText(savedText)
        let all = KestrelEditor.SelectionSet([
            KestrelEditor.Selection(anchor: 0, head: editor.buffer.lenChars)
        ])
        do {
            _ = try editor.handle(.setSelections(all))
            _ = try editor.handle(.paste(bufferText))
        } catch {
            return nil
        }
        switch editor.checkExternalChange(diskBytes: diskBytes) {
        case .unchanged: return .unchanged
        case .externalOnly: return .externalOnly
        case .localOnly: return .localOnly
        case .conflict: return .conflict
        case .deleted: return .deleted
        }
    }
}
