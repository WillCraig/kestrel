import Foundation
import KestrelCore

/// A built remote `Search` frame (issue #37): the wire bytes the
/// daemon would receive plus its request id. Bytes, not text —
/// the frame encoding is the core's wire format and need not be
/// valid UTF-8. Building the frame is pure —
/// `kestrel_remote_search` needs no connection — which is what
/// lets `PendingWireSearchTransport` show a real request while
/// delivery waits on the SSH channel (issue #24).
public struct RemoteSearchFrame: Equatable {
    public var bytes: [UInt8]
    public var id: UInt64

    public init(bytes: [UInt8], id: UInt64) {
        self.bytes = bytes
        self.id = id
    }
}

/// Why a frame build failed: the core's status for the call, or
/// the missing-handle case, as a human-readable message.
public enum RemoteSearchFrameError: Error, Equatable {
    case failed(String)

    public var message: String {
        if case .failed(let message) = self { return message }
        return "unknown error"
    }
}

/// Builds a host-side `Search` frame under `root` for `pattern`
/// through kestrel-capi (`kestrel_remote_search`): `regex` and
/// case sensitivity come from `options` (whole-word has no wire
/// field and is approximated by the daemon's plain pattern —
/// noted here rather than silently dropped: the remote hit
/// stream carries no word-boundary filtering today), `glob` is
/// the optional include pattern, `maxResults` caps the hits.
/// Creates a throwaway workspace handle for the call and closes
/// it; the frame string is core-owned and copied out before the
/// handle goes away.
public func buildRemoteSearchFrame(
    root: String, pattern: String, options: FindOptions,
    glob: String?, maxResults: Int
) -> Result<RemoteSearchFrame, RemoteSearchFrameError> {
    guard let workspace = kestrel_remote_workspace_new() else {
        return .failure(.failed("kestrel_remote_workspace_new returned no handle"))
    }
    defer { kestrel_remote_workspace_close(workspace) }
    var frame = KestrelString(ptr: nil, len: 0)
    var id: UInt64 = 0
    let status = withOptionalCString(glob) { globPtr in
        root.withCString { rootPtr in
            pattern.withCString { patternPtr in
                kestrel_remote_search(
                    workspace, rootPtr, patternPtr,
                    options.useRegex ? 1 : 0,
                    options.caseSensitive ? 1 : 0,
                    globPtr, Int64(maxResults), &frame, &id)
            }
        }
    }
    guard kestrelStatusIsOk(status) else {
        return .failure(.failed("kestrel_remote_search status \(status.rawValue)"))
    }
    defer { kestrel_string_free(&frame) }
    let bytes: [UInt8]
    if frame.len > 0, let ptr = frame.ptr {
        bytes = [UInt8](Data(bytes: ptr, count: frame.len))
    } else {
        bytes = []
    }
    return .success(RemoteSearchFrame(bytes: bytes, id: id))
}

/// Calls `body` with a C string for `value`, or nil when `value`
/// is nil (the C ABI's nullable-string convention).
private func withOptionalCString<T>(_ value: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
    guard let value else { return body(nil) }
    return value.withCString(body)
}
