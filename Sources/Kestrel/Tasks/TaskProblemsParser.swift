import Foundation
import KestrelTasks

/// Native Swift problems parser over complete output text (every
/// KestrelTasks matcher). Live runs stream problems through the task
/// runner events; this complete-text counterpart lets the run view
/// model or a saved/pasted log use the same linear-time matchers.
enum TaskProblemsParser {

    /// Parses complete output `text` with the KestrelTasks matchers.
    static func parseProblems(_ text: String) throws -> [TaskProblem] {
        KestrelTasks.parseProblems(text).map { problem in
            let severity = ProblemSeverity(rawValue: problem.severity.rawValue) ?? .error
            let kind = MatcherKind(rawValue: problem.kind.rawValue) ?? .clang
            let context = problem.context
            let frames = context.compactMap {
                ProblemStackFrame.parseJavaFrameLine($0.trimmingCharacters(in: .whitespaces))
            }
            return TaskProblem(
                severity: severity,
                message: problem.message,
                file: problem.file,
                line: problem.line.map(Int.init),
                column: problem.col.map(Int.init),
                code: problem.code,
                kind: kind,
                context: context,
                stackFrames: frames)
        }
    }
}
