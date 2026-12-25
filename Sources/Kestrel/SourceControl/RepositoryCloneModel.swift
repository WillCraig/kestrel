import Foundation
import KestrelGit

/// Drives the "Clone Repository" sheet: URL, destination folder + name,
/// progress, cancel and clear errors. All repository work runs off the main
/// actor through KestrelGit's `Repository.clone`.
@MainActor
final class RepositoryCloneModel: ObservableObject {
    @Published var url = ""
    @Published var repoName = ""
    @Published var parentDirectory: URL
    @Published private(set) var isCloning = false
    @Published private(set) var progressText: String?
    @Published var errorMessage: String?

    private let remoteEnvironment: SourceControlRemoteEnvironment
    private var activeCancelToken: CancelToken?
    private var repoNameEdited = false

    init(
        remoteEnvironment: SourceControlRemoteEnvironment = .live(),
        defaultParentDirectory: URL? = nil
    ) {
        self.remoteEnvironment = remoteEnvironment
        self.parentDirectory = defaultParentDirectory ?? Self.defaultKestrelFolder()
    }

    func attach(
        remoteStore: RemoteHostStore,
        promptCoordinator: RemoteHostKeyPromptCoordinator,
        preferredKeyID: UUID? = nil
    ) {
        (remoteEnvironment.ssh as? SourceControlSSHAuthProvider)?
            .attach(
                remoteStore: remoteStore,
                promptCoordinator: promptCoordinator,
                preferredKeyID: preferredKeyID)
    }

    static func defaultKestrelFolder() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let base = documents ?? FileManager.default.temporaryDirectory
        return base.standardizedFileURL
    }

    var destinationURL: URL {
        parentDirectory.appendingPathComponent(repoName, isDirectory: true)
    }

    /// Updates the URL and derives the destination folder name until the
    /// user edits the name themselves.
    func updateURL(_ text: String) {
        url = text
        if !repoNameEdited || repoName.isEmpty {
            repoName = Self.suggestedName(from: text)
        }
    }

    func updateRepoName(_ name: String) {
        repoName = name
        repoNameEdited = true
    }

    func updateParentDirectory(_ directory: URL) {
        parentDirectory = directory.standardizedFileURL
    }

    /// First validation problem, or nil when the form can clone.
    var validationMessage: String? {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedURL.isEmpty {
            return "Enter a repository URL."
        }
        if let urlError = remoteURLValidationError(url) {
            return urlError
        }
        let name = repoName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            return "Enter a folder name for the cloned repository."
        }
        if name == "." || name == ".." || name.contains("/") || name.contains("\\")
            || name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f })
        {
            return "Folder name cannot contain slashes or control characters."
        }
        return nil
    }

    var canClone: Bool { !isCloning && validationMessage == nil }

    static func suggestedName(from rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var candidate: String
        if let components = URLComponents(string: trimmed),
            components.scheme != nil,
            let scheme = components.scheme?.lowercased(),
            ["http", "https", "ssh", "file"].contains(scheme)
        {
            candidate = components.path
        } else if let colon = trimmed.lastIndex(of: ":"), trimmed.contains("@") {
            candidate = String(trimmed[trimmed.index(after: colon)...])
        } else {
            candidate = trimmed
        }
        while candidate.hasSuffix("/") { candidate.removeLast() }
        if let slash = candidate.lastIndex(of: "/") {
            candidate = String(candidate[candidate.index(after: slash)...])
        }
        if candidate.hasSuffix(".git") { candidate.removeLast(4) }
        let cleaned = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." || cleaned.contains("/") {
            return ""
        }
        return cleaned
    }

    func cancel() {
        activeCancelToken?.cancel()
    }

    /// Clones into `destinationURL`; returns the destination on success.
    func clone() async -> URL? {
        guard !isCloning else { return nil }
        if let validation = validationMessage {
            errorMessage = validation
            return nil
        }
        guard let urlError = remoteURLValidationError(url) else {
            let token = CancelToken()
            activeCancelToken = token
            isCloning = true
            progressText = "Cloning…"
            errorMessage = nil
            let destination = destinationURL
            let sourceURL = url
            let parent = parentDirectory
            let environment = remoteEnvironment
            let scoped = parent.startAccessingSecurityScopedResource()
            defer {
                if scoped { parent.stopAccessingSecurityScopedResource() }
            }
            let progress = CloneProgressForwarder { [weak self] text in
                Task { @MainActor in
                    self?.progressText = text
                }
            }
            let task = Task.detached(priority: .userInitiated) { () -> Result<CloneOutcome, Error> in
                let options = CloneOptions(
                    remoteOptions: RemoteOptions(
                        credentials: environment.credentials,
                        ssh: environment.ssh,
                        progress: progress,
                        cancel: token),
                    remoteTransport: RoutingRemoteTransport(
                        http: environment.httpTransport,
                        ssh: environment.sshTransport,
                        local: environment.localTransport))
                do {
                    return .success(
                        try Repository.clone(
                            from: sourceURL,
                            to: destination.path,
                            options: options))
                } catch {
                    return .failure(error)
                }
            }
            let result = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                token.cancel()
            }
            activeCancelToken = nil
            isCloning = false
            progressText = nil
            switch result {
            case .success:
                return destination
            case .failure(let error):
                if let gitError = error as? GitError, gitError == .cancelled {
                    errorMessage = "Clone cancelled."
                } else {
                    errorMessage = SourceControlModel.message(for: error)
                }
                return nil
            }
        }
        errorMessage = urlError
        return nil
    }

    func clearError() {
        errorMessage = nil
    }

    private final class CloneProgressForwarder: ProgressSink, @unchecked Sendable {
        private let sink: @Sendable (String) -> Void

        init(_ sink: @escaping @Sendable (String) -> Void) {
            self.sink = sink
        }

        func progress(_ event: ProgressEvent) {
            let phase = event.phase
            let display: String
            switch phase {
            case "clone: initializing": display = "Creating repository…"
            case "clone: fetching", "fetch": display = "Fetching from remote…"
            case "handshake": display = "Connecting to remote…"
            case "receiving pack": display = "Downloading objects…"
            case "clone: checkout": display = "Checking out files…"
            case "clone: done": display = "Finishing…"
            case "done": display = "Finishing…"
            default: display = phase
            }
            sink(display)
        }
    }
}
