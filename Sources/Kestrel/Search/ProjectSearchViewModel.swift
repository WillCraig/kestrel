import Foundation

/// Project-search panel state (issue #37): query/replacement/
/// options/glob as typed, streamed hits grouped by file, search
/// lifecycle (searching / done / error / truncated), replacement
/// preview, and the last Replace-All summary. The transport does
/// the walking; this model only accumulates and derives — the
/// window orchestrates jumps and writes, so the same apply path
/// covers open documents (dirty, undoable when selected) and
/// files on disk.
///
/// Generation-guarded like the task runner: starting a new search
/// cancels and supersedes the old one, and late callbacks from a
/// superseded generation never touch published state.
@MainActor
public final class ProjectSearchViewModel: ObservableObject {
    /// Search field contents.
    @Published public var query: String = ""
    /// Replace field contents (empty disables Replace All).
    @Published public var replacement: String = ""
    /// Match-case / whole-word / regex toggles.
    @Published public var options: FindOptions = FindOptions()
    /// Include glob (empty = every text file).
    @Published public var glob: String = ""

    /// Streamed hits in arrival order; `groups` derives the
    /// per-file sections from these.
    @Published public private(set) var hits: [ProjectSearchHit] = []
    @Published public private(set) var isSearching: Bool = false
    /// True once any search has run (drives empty-state copy).
    @Published public private(set) var hasSearched: Bool = false
    @Published public private(set) var truncated: Bool = false
    @Published public private(set) var filesSearched: Int = 0
    @Published public private(set) var errorMessage: String?
    /// One-line result of the last Replace All ("Replaced 12
    /// matches in 3 files." / per-file failures), shown in the
    /// panel footer until the next search.
    @Published public private(set) var lastApplySummary: String?

    public init() {}

    /// Hits grouped by file, files sorted by relative path, hits
    /// in file order within each group (arrival order is already
    /// line-ascending per file for the transports shipped here).
    public var groups: [ProjectSearchFileGroup] {
        var byPath: [String: ProjectSearchFileGroup] = [:]
        for hit in hits {
            if var group = byPath[hit.filePath] {
                group.hits.append(hit)
                byPath[hit.filePath] = group
            } else {
                byPath[hit.filePath] = ProjectSearchFileGroup(
                    filePath: hit.filePath, relativePath: hit.relativePath, hits: [hit])
            }
        }
        return byPath.values.sorted { $0.relativePath < $1.relativePath }
    }

    public var totalMatches: Int { hits.count }

    /// Footer status: searching progress, totals, truncation, or
    /// the last apply summary. Empty before the first search.
    public var statusText: String {
        if let lastApplySummary { return lastApplySummary }
        if isSearching {
            return hits.isEmpty
                ? "Searching…"
                : "\(hits.count) matches so far…"
        }
        guard hasSearched else { return "" }
        if let errorMessage { return errorMessage }
        if hits.isEmpty { return "No results" }
        var text = "\(hits.count) \(hits.count == 1 ? "match" : "matches") in "
            + "\(groups.count) \(groups.count == 1 ? "file" : "files")"
        if filesSearched > 0 {
            text += " · \(filesSearched) searched"
        }
        if truncated {
            text += " · truncated at \(hits.count) — refine the query"
        }
        return text
    }

    /// Runs `query` under `root` over `transport`, streaming hits
    /// into published state. Starting a search supersedes (and
    /// cancels) any in-flight one.
    public func search(root: String, transport: ProjectSearchTransport, maxResults: Int = 1_000) {
        cancellable?.cancel()
        generation += 1
        let searchGeneration = generation
        hits = []
        errorMessage = nil
        lastApplySummary = nil
        truncated = false
        filesSearched = 0
        hasSearched = true
        isSearching = true
        let request = ProjectSearchRequest(
            query: query, root: root, options: options,
            glob: glob.isEmpty ? nil : glob, maxResults: maxResults)
        cancellable = transport.search(
            request,
            onHit: { [weak self] hit in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == searchGeneration else { return }
                    self.hits.append(hit)
                }
            },
            onCompletion: { [weak self] completion in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == searchGeneration else { return }
                    self.isSearching = false
                    switch completion {
                    case .finished(let outcome):
                        self.truncated = outcome.truncated
                        self.filesSearched = outcome.filesSearched
                    case .failed(let message):
                        self.errorMessage = message
                    case .cancelled:
                        if self.errorMessage == nil {
                            self.errorMessage = "Search cancelled"
                        }
                    }
                }
            })
    }

    /// Cancels the in-flight search, if any. The transport's
    /// `.cancelled` completion lands the status line.
    public func cancel() {
        cancellable?.cancel()
    }

    /// Replacement preview for the current hits + replacement
    /// text, or the engine's error (invalid regex) when the
    /// preview cannot be computed.
    public func preview() -> (files: [ProjectReplacementPreviewFile], error: String?) {
        guard !replacement.isEmpty else { return ([], nil) }
        do {
            let files = try ProjectSearchReplacer.previewFiles(
                groups: groups, query: query, replacement: replacement, options: options)
            return (files, nil)
        } catch FindError.invalidRegex(let message) {
            return ([], "Invalid regular expression: \(message)")
        } catch {
            return ([], "Preview failed")
        }
    }

    /// Records the window's Replace-All outcome for the footer.
    public func noteApplied(summary: String) {
        lastApplySummary = summary
    }

    private var cancellable: ProjectSearchCancellable?
    private var generation = 0
}
