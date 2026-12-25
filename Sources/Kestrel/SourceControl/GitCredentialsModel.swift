import Foundation
import KestrelGit

/// Model for the "Credentials & SSH Keys" screen's HTTPS credential section.
/// Holds no secret state: the token/password is passed straight to the
/// store and is never published, logged, or put in an error message.
@MainActor
final class GitCredentialsModel: ObservableObject {
    @Published var url = ""
    @Published var username = ""
    @Published var errorMessage: String?
    @Published var statusMessage: String?
    @Published private(set) var saved: [GitCredentialSummary] = []

    private let store: GitCredentialStoring

    init(store: GitCredentialStoring = KeychainGitCredentialProvider()) {
        self.store = store
        refresh()
    }

    func refresh() {
        do {
            saved = try store.credentialSummaries()
        } catch {
            saved = []
            errorMessage = Self.message(for: error)
        }
    }

    static func validationMessage(url: String, username: String) -> String? {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            return "Enter the HTTPS remote URL these credentials belong to."
        }
        guard let components = URLComponents(string: trimmedURL),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = components.host, !host.isEmpty
        else {
            return "Enter an http:// or https:// remote URL (for example https://github.com/owner/repo.git)."
        }
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedUser.isEmpty {
            return "Enter a username."
        }
        return nil
    }

    /// Saves credentials for the URL's origin. Returns true on success.
    /// The caller clears its SecureField; the token is not retained here.
    @discardableResult
    func save(token: String) -> Bool {
        if let validation = Self.validationMessage(url: url, username: username) {
            errorMessage = validation
            statusMessage = nil
            return false
        }
        if token.isEmpty {
            errorMessage = "Enter a token or password."
            statusMessage = nil
            return false
        }
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try store.storeCredential(url: trimmedURL, username: trimmedUser, password: token)
            let origin = KeychainGitCredentialProvider.originKey(for: trimmedURL) ?? trimmedURL
            statusMessage = "Saved HTTPS credentials for \(origin)."
            errorMessage = nil
            url = ""
            username = ""
            refresh()
            return true
        } catch {
            statusMessage = nil
            errorMessage = Self.message(for: error)
            return false
        }
    }

    @discardableResult
    func remove(_ summary: GitCredentialSummary) -> Bool {
        do {
            try store.removeCredential(account: summary.account)
            statusMessage = "Removed saved credentials for \(summary.account)."
            errorMessage = nil
            refresh()
            return true
        } catch {
            statusMessage = nil
            errorMessage = Self.message(for: error)
            return false
        }
    }

    func clearMessages() {
        errorMessage = nil
        statusMessage = nil
    }

    static func message(for error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}
