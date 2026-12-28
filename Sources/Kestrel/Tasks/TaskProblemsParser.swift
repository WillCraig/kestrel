import Foundation

/// Complete-text counterpart of the live Blood problem parser, used by
/// saved/pasted logs and the run view model.
enum TaskProblemsParser {

    /// Parses complete output `text` with the KestrelTasks matchers.
    static func parseProblems(_ text: String) throws -> [TaskProblem] {
        parseTaskProblems(text)
    }
}
