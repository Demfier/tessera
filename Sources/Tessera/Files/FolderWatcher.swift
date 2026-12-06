import CoreServices
import Foundation

/// Reports which folders under a set of roots changed, through FSEvents. Each event names a
/// folder whose listing changed; `mustRescan` means events below it were dropped or merged, so
/// everything under it has to be looked at again.
final class FolderWatcher: @unchecked Sendable {
    struct Event: Sendable, Hashable {
        let path: String
        let mustRescan: Bool
    }

    private let handler: @Sendable ([Event]) -> Void
    private let queue = DispatchQueue(label: "me.laurelwood.tessera.folder-watcher", qos: .utility)
    private var stream: FSEventStreamRef?

    /// Starts watching at once; stops when released.
    init(paths: [String], latency: TimeInterval = 1.5, handler: @escaping @Sendable ([Event]) -> Void) {
        self.handler = handler
        guard !paths.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            // kFSEventStreamCreateFlagUseCFTypes: `paths` is a CFArray of CFString.
            let names = unsafeBitCast(paths, to: NSArray.self)
            let rescanFlags = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs
                | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
            var events = Set<Event>()
            for i in 0..<count {
                guard let path = names[i] as? String else { continue }
                events.insert(Event(path: path, mustRescan: flags[i] & rescanFlags != 0))
            }
            watcher.handler(Array(events))
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
        else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
