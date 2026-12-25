import Foundation

/// 1-based source range in a remote document, in editor coordinates.
struct RemoteSourceRange: Equatable {
    var startLine: Int
    var startColumn: Int
    var endLine: Int
    var endColumn: Int
}

/// Hover card contents from the host language server, rendered as
/// markdown by the card. `range` is the symbol range the server
/// attached to the hover, when it reported one.
struct RemoteHoverInfo: Equatable {
    var markdown: String
    var range: RemoteSourceRange?
}

/// One navigation target (definition, type definition, or reference)
/// on the remote host. `path` is the host path resolved from the
/// server's `file://` URI — never a local path.
struct RemoteNavigationTarget: Equatable, Identifiable {
    var path: String
    /// 1-based line in the host document.
    var line: Int
    /// 1-based character column in the host document.
    var column: Int
    var endLine: Int
    var endColumn: Int

    var id: String { "\(path):\(line):\(column):\(endLine):\(endColumn)" }

    init(path: String, line: Int, column: Int,
         endLine: Int? = nil, endColumn: Int? = nil) {
        self.path = path
        self.line = line
        self.column = column
        self.endLine = endLine ?? line
        self.endColumn = endColumn ?? column
    }
}

/// One row in the references panel: a navigation target plus the
/// host line preview, shaped like a project-search hit.
struct RemoteReferenceItem: Equatable, Identifiable {
    var target: RemoteNavigationTarget
    var preview: String?

    var id: String { target.id }
    var path: String { target.path }
    var line: Int { target.line }
    var column: Int { target.column }
}

/// One text replacement in an LSP workspace edit. Lines and
/// characters are 0-based UTF-16 units, exactly as LSP sends them.
struct RemoteTextEdit: Equatable {
    var startLine: Int
    var startCharacter: Int
    var endLine: Int
    var endCharacter: Int
    var newText: String
}

/// A workspace edit normalized to host document paths: only text
/// edits (the shape rename produces). Resource operations are
/// rejected at conversion time rather than silently half-applied.
struct RemoteWorkspaceEdit: Equatable {
    var editsByPath: [String: [RemoteTextEdit]]

    static let empty = RemoteWorkspaceEdit(editsByPath: [:])

    var isEmpty: Bool { editsByPath.values.allSatisfy(\.isEmpty) }
    var editCount: Int { editsByPath.values.reduce(0) { $0 + $1.count } }
    var fileCount: Int { editsByPath.values.filter { !$0.isEmpty }.count }
}

/// Placeholder metadata from `textDocument/prepareRename`.
struct RemoteRenamePlaceholder: Equatable {
    var range: RemoteSourceRange?
    var placeholder: String?
}

/// What a rename actually changed on the host.
struct RemoteRenameOutcome: Equatable {
    var changedPaths: [String]
    var editCount: Int
}

/// Applies LSP text edits (UTF-16 positions) to a document string.
enum RemoteTextEditApplier {
    enum ApplyError: Error, Equatable, LocalizedError {
        case invalidRange
        case overlappingEdits

        var errorDescription: String? {
            switch self {
            case .invalidRange: return "A rename edit pointed outside the document."
            case .overlappingEdits: return "The rename edits overlapped."
            }
        }
    }

    static func apply(_ edits: [RemoteTextEdit], to text: String) throws -> String {
        guard !edits.isEmpty else { return text }
        let units = Array(text.utf16)
        var lineStarts: [Int] = [0]
        for (index, unit) in units.enumerated() where unit == 0x0A {
            lineStarts.append(index + 1)
        }

        func offset(line: Int, character: Int) -> Int? {
            guard line >= 0, line < lineStarts.count, character >= 0 else { return nil }
            let start = lineStarts[line]
            let lineEnd: Int
            if line + 1 < lineStarts.count {
                lineEnd = lineStarts[line + 1] - 1
            } else {
                lineEnd = units.count
            }
            guard character <= lineEnd - start else { return nil }
            return start + character
        }

        struct AbsoluteEdit {
            var range: Range<Int>
            var newText: String
        }
        var absolute: [AbsoluteEdit] = []
        absolute.reserveCapacity(edits.count)
        for edit in edits {
            guard let start = offset(line: edit.startLine, character: edit.startCharacter),
                  let end = offset(line: edit.endLine, character: edit.endCharacter),
                  start <= end else {
                throw ApplyError.invalidRange
            }
            absolute.append(AbsoluteEdit(range: start..<end, newText: edit.newText))
        }
        absolute.sort { lhs, rhs in
            if lhs.range.lowerBound != rhs.range.lowerBound {
                return lhs.range.lowerBound > rhs.range.lowerBound
            }
            return lhs.range.upperBound > rhs.range.upperBound
        }
        var result = units
        var previousLower = Int.max
        for edit in absolute {
            guard edit.range.upperBound <= previousLower else {
                throw ApplyError.overlappingEdits
            }
            previousLower = edit.range.lowerBound
            result.replaceSubrange(
                edit.range.lowerBound..<edit.range.upperBound,
                with: Array(edit.newText.utf16))
        }
        return String(decoding: result, as: UTF16.self)
    }
}
