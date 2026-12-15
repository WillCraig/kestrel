import Foundation

/// Watches directories for external changes (issue #43) using
/// kernel vnode events via `DispatchSource` — no polling, so an
/// idle editor costs no battery or wakeups. Events for every
/// watched directory are coalesced (0.15 s debounce): a burst of
/// writes from a build or a sync client produces one callback.
///
/// Call `watch(_:)`/`stop()` from the main thread; `onChange` fires
/// on the main queue. Directories that can't be opened (offline
/// document providers) are skipped silently — the tree store also
/// reloads on scene activation, which covers those cases when the
/// user returns to the window.
public final class DirectoryWatcher {
    /// Called on the main queue after external changes settle.
    public var onChange: (() -> Void)?

    private var sources: [Int32: DispatchSourceFileSystemObject] = [:]
    private var pendingWorkItem: DispatchWorkItem?

    public init() {}

    /// Replaces the watched set. Watching the workspace root plus
    /// every expanded folder covers everything the sidebar shows.
    public func watch(_ directories: [URL]) {
        stopAll()
        for directory in directories {
            let descriptor = open(directory.path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.write, .rename, .delete, .extend, .attrib, .link],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                self?.scheduleNotify()
            }
            source.setCancelHandler {
                close(descriptor)
            }
            sources[descriptor] = source
            source.resume()
        }
    }

    public func stop() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        stopAll()
    }

    deinit {
        for source in sources.values {
            source.cancel()
        }
    }

    private func stopAll() {
        for source in sources.values {
            source.cancel()
        }
        sources.removeAll()
    }

    private func scheduleNotify() {
        pendingWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.onChange?()
        }
        pendingWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: workItem)
    }
}
