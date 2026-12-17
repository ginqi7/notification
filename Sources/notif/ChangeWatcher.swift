import CoreServices
import Foundation

/// 目录变化监听（FSEvents，递归）。
///
/// 用于在镜像存储（`DeliveredNotifications.plist`）或本机 usernoted 库落盘后
/// 立刻唤醒对账，而不是等下一个 60s 轮询周期。事件会做短时间去抖，
/// 合并一次写入产生的多个文件事件。
final class ChangeWatcher {
    private let paths: [String]
    private let onChange: () -> Void
    private let queue = DispatchQueue(label: "notif.filewatcher")
    private var stream: FSEventStreamRef?
    private var pendingWork: DispatchWorkItem?

    init(paths: [String], onChange: @escaping () -> Void) {
        self.paths = paths
        self.onChange = onChange
    }

    @discardableResult
    func start() -> Bool {
        let existing = paths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else { return false }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let flags = UInt32(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            changeWatcherCallback,
            &context,
            existing as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.1,
            flags
        ) else {
            return false
        }
        stream = created
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            stream = nil
            return false
        }
        return true
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    fileprivate func enqueueChange() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.onChange() }
            self.pendingWork = work
            self.queue.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
    }
}

private let changeWatcherCallback: FSEventStreamCallback = { _, info, _, _, _, _ in
    guard let info else { return }
    let watcher = Unmanaged<ChangeWatcher>.fromOpaque(info).takeUnretainedValue()
    watcher.enqueueChange()
}
