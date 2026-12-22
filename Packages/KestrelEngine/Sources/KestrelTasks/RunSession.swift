// Ported from core/crates/tasks/src/run_session.rs
// Client-side capture of one remote run: streamed stdout/stderr, exit/error
// outcome, and elapsed time measured between sending the request and receiving
// its terminal frame.
import KestrelRemoteProto

/// Default scrollback lines kept per stream.
public let DEFAULT_MAX_LINES: Int = 2_000

/// How a finished run ended.
public enum RunOutcome: Equatable, Sendable {
    /// The process exited on its own (0 = success by convention).
    case exited(Int32)
    /// The stream ended in a terminal error.
    case failed(ErrorCode, String)
}

// Local line-oriented scrollback with a fixed cap, matching
// kestrel_terminal::OutputBuffer (which KestrelTasks does not depend on).
struct CaptureLineBuffer: Equatable {
    private var lineStorage: [String] = []
    private(set) var partial: String = ""
    let maxLines: Int

    init(maxLines: Int) {
        self.maxLines = max(maxLines, 1)
    }

    mutating func push(_ chunk: String) {
        for scalar in chunk.unicodeScalars {
            if scalar == "\n" {
                var line = partial
                partial = ""
                if line.unicodeScalars.last == "\r" {
                    line.unicodeScalars.removeLast()
                }
                lineStorage.append(line)
                if lineStorage.count > maxLines {
                    lineStorage.removeFirst()
                }
            } else {
                partial.unicodeScalars.append(scalar)
            }
        }
    }

    var lines: [String] {
        lineStorage
    }
}

/// Capture state for one `Exec` request id.
public struct RunCapture: Equatable {
    public let id: UInt64
    private let startedMs: UInt64
    private var endedMs: UInt64?
    public private(set) var outcome: RunOutcome?
    private var stdout: CaptureLineBuffer
    private var stderr: CaptureLineBuffer

    /// Starts capturing request `id` at monotonic time `startedMs`.
    /// `maxLines` caps scrollback per stream (0 selects `DEFAULT_MAX_LINES`).
    public init(id: UInt64, startedMs: UInt64, maxLines: Int) {
        let cap = maxLines == 0 ? DEFAULT_MAX_LINES : maxLines
        self.id = id
        self.startedMs = startedMs
        self.endedMs = nil
        self.outcome = nil
        self.stdout = CaptureLineBuffer(maxLines: cap)
        self.stderr = CaptureLineBuffer(maxLines: cap)
    }

    /// Whether the terminal frame has arrived.
    public var isFinished: Bool {
        outcome != nil
    }

    /// Applies one daemon frame at monotonic time `nowMs`.
    ///
    /// Returns `true` when the frame belonged to this run and was not preceded
    /// by the terminal frame.
    public mutating func apply(_ resp: Response, nowMs: UInt64) -> Bool {
        if isFinished || resp.id != id {
            return false
        }
        switch resp {
        case .output(_, let stream, let data):
            onOutput(stream: stream, data: data)
            return true
        case .exit(_, let code):
            finish(.exited(code), nowMs: nowMs)
            return true
        case .error(_, let code, let message):
            finish(.failed(code, message), nowMs: nowMs)
            return true
        default:
            return false
        }
    }

    /// Records one output chunk on `stream`.
    public mutating func onOutput(stream: Stream, data: String) {
        if isFinished { return }
        switch stream {
        case .stdout:
            stdout.push(data)
        case .stderr:
            stderr.push(data)
        }
    }

    /// Records successful termination with exit `code` at `nowMs`.
    public mutating func onExit(code: Int32, nowMs: UInt64) {
        if !isFinished {
            finish(.exited(code), nowMs: nowMs)
        }
    }

    /// Records terminal failure at `nowMs`.
    public mutating func onError(code: ErrorCode, message: String, nowMs: UInt64) {
        if !isFinished {
            finish(.failed(code, message), nowMs: nowMs)
        }
    }

    private mutating func finish(_ outcome: RunOutcome, nowMs: UInt64) {
        self.outcome = outcome
        endedMs = nowMs
    }

    /// Elapsed milliseconds: start -> terminal frame, or start -> `nowMs` while
    /// still running. Saturates at 0 if the clock goes backwards.
    public func elapsedMs(_ nowMs: UInt64) -> UInt64 {
        let end = endedMs ?? nowMs
        return end >= startedMs ? end - startedMs : 0
    }

    /// Completed output lines across both streams.
    public var lineCount: Int {
        stdout.lines.count + stderr.lines.count
    }

    /// Completed stdout lines.
    public var stdoutLines: [String] {
        stdout.lines
    }

    /// Completed stderr lines.
    public var stderrLines: [String] {
        stderr.lines
    }

    /// Current unterminated stdout tail.
    public var stdoutPartial: String {
        stdout.partial
    }

    /// Current unterminated stderr tail.
    public var stderrPartial: String {
        stderr.partial
    }

    /// One-line status for the output pane.
    public func summary(nowMs: UInt64) -> String {
        let elapsed = formatElapsed(elapsedMs(nowMs))
        switch outcome {
        case .exited(let code):
            let n = lineCount
            let noun = n == 1 ? "line" : "lines"
            return "exit \(code) · \(elapsed) · \(n) \(noun)"
        case .failed(let code, _):
            return "error \(code) · \(elapsed)"
        case nil:
            return "running · \(elapsed)"
        }
    }
}

private func twoDigits(_ n: UInt64) -> String {
    n < 10 ? "0\(n)" : "\(n)"
}

/// Formats a duration in milliseconds compactly: `0ms`, `999ms`, `1.25s`,
/// `12.34s`, `1m05s`, `2h03m`.
public func formatElapsed(_ ms: UInt64) -> String {
    if ms < 1_000 {
        return "\(ms)ms"
    }
    let totalSecs = ms / 1_000
    if totalSecs < 60 {
        let centis = (ms / 10) % 100
        return "\(totalSecs).\(twoDigits(centis))s"
    } else if totalSecs < 3_600 {
        return "\(totalSecs / 60)m\(twoDigits(totalSecs % 60))s"
    } else {
        return "\(totalSecs / 3_600)h\(twoDigits((totalSecs / 60) % 60))m"
    }
}
