import Foundation
import KestrelCore

/// Swift bridge to the one-shot core problems parser
/// (`kestrel_tasks_parse_problems`, `crates/capi/src/tasks.rs`
/// in kestrel-core): parses complete output text for problems
/// with every matcher and returns them as `TaskProblem`s.
///
/// Live runs do not call this — the core task runner streams
/// problems as events while output arrives (`CoreTaskRunner`).
/// This is the complete-text counterpart: the run view model
/// falls back to it at finish/fold time for transports that
/// stream output alone and whose streamed mirror parse found
/// nothing, so a saved/pasted log (or a future replay surface)
/// gets the core matchers rather than only the Swift mirror.
enum CoreTaskProblems {

    /// Parses complete output `text` with the core matchers.
    /// Throws `CoreTaskRunnerError` with the core status when
    /// the call fails (the core zeroes the out-string on
    /// malformed/oversized input; there is no handle, so no
    /// sticky message exists to read back).
    static func parseProblems(_ text: String) throws -> [TaskProblem] {
        var out = KestrelString(ptr: nil, len: 0)
        let status: KestrelStatus = text.withCString { ptr in
            kestrel_tasks_parse_problems(ptr, &out)
        }
        let data = CoreTaskRunner.takeData(&out)
        guard status.rawValue == CoreTaskRunner.statusOk else {
            throw CoreTaskRunnerError.core(statusRaw: status.rawValue, message: "")
        }
        guard let array = CoreTaskRunner.jsonArray(data) else { return [] }
        return array.compactMap { ($0 as? [String: Any]).map(TaskProblem.coreJSON) }
    }
}
