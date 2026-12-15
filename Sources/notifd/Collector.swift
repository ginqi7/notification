import Foundation

/// AX 事件 → 数据库。先把内容落库（保证不漏），再用通知 ID 回存储补全（保证权威）。
final class Collector {
    private let db: Database
    private let local: LocalStore?
    private let remote: RemoteStore
    private var config: Config
    private let queue = DispatchQueue(label: "notifd.collector")
    private var retryCount: [String: Int] = [:]
    /// AX 横幅上的显示名（补全重试时 banner 已不可用，靠这里带下去）
    private var axNames: [String: String] = [:]

    // MARK: - App 显示名

    /// 名字优先级：AX 横幅（用户真正看到的）→ 库里学到的 → 从 bundle id 反查。
    private func appName(for identifier: String, banner: AXWatcher.Banner?, bundleId: String?) -> String? {
        let fromAX = banner?.appName ?? axNames[identifier]
        if let fromAX, !fromAX.isEmpty {
            axNames[identifier] = fromAX
            if let bundleId {
                db.rememberAppName(fromAX, bundleId: bundleId)
                // 之前可能是用 bundle 反查出来的英文名，统一改成 AX 上的名字
                let renamed = db.renameBundle(bundleId: bundleId, name: fromAX)
                if renamed > 0 { Log.debug("统一 App 显示名 \(bundleId) -> \(fromAX)（\(renamed) 条）") }
            }
            return fromAX
        }
        guard let bundleId else { return nil }
        if let learned = db.learnedAppName(bundleId: bundleId) { return learned }
        if let resolved = AppNameResolver.name(forBundleId: bundleId) {
            db.rememberAppName(resolved, bundleId: bundleId)
            return resolved
        }
        return nil
    }

    init(db: Database, local: LocalStore?, remote: RemoteStore, config: Config) {
        self.db = db
        self.local = local
        self.remote = remote
        self.config = config
    }

    func update(config: Config) {
        self.config = config
    }

    func handle(_ banner: AXWatcher.Banner) {
        queue.async { [weak self] in
            guard let self else { return }
            if let name = banner.appName, !name.isEmpty {
                self.axNames[banner.identifier] = name
            }
            if self.db.isVerified(identifier: banner.identifier) { return }

            let verified = self.complete(identifier: banner.identifier, banner: banner)
            if !verified {
                self.scheduleRetry(identifier: banner.identifier, attempt: 0)
            }
        }
    }

    /// 用通知 ID 去两个存储里补全。返回是否拿到了权威数据。
    @discardableResult
    func complete(identifier: String, banner: AXWatcher.Banner?) -> Bool {
        // 1) 本机
        if let local = local, let hit = local.notification(identifier: identifier) {
            let record = NotificationRecord(
                identifier: hit.identifier,
                source: .local,
                origin: .store,
                verified: true,
                bundleId: hit.bundleId,
                appName: appName(for: identifier, banner: banner, bundleId: hit.bundleId),
                title: hit.title,
                subtitle: hit.subtitle,
                body: hit.body,
                category: hit.category,
                interruptionLevel: hit.interruptionLevel,
                createdAt: hit.createdAt,
                receivedAt: banner?.receivedAt ?? Date(),
                attachments: nil,
                raw: hit.rawJSON
            )
            persist(record)
            return true
        }

        // 2) 镜像
        if let hit = remote.lookup(identifier: identifier) {
            persist(remoteRecord(from: hit, banner: banner))
            return true
        }

        // 3) 都没有：保留 AX 内容
        if let banner {
            let record = NotificationRecord(
                identifier: banner.identifier,
                source: banner.looksRemote ? .remote : .local,
                origin: .axOnly,
                verified: false,
                bundleId: nil,
                appName: banner.appName,
                title: banner.title,
                subtitle: nil,
                body: banner.body,
                category: nil,
                interruptionLevel: nil,
                createdAt: nil,
                receivedAt: banner.receivedAt,
                attachments: nil,
                raw: banner.descriptionText.isEmpty ? nil : banner.descriptionText
            )
            persist(record)
        }
        return false
    }

    /// 镜像存储命中 → 统一记录。
    func remoteRecord(from hit: RemoteStore.Notification, banner: AXWatcher.Banner?) -> NotificationRecord {
        NotificationRecord(
            identifier: hit.identifier,
            source: .remote,
            origin: .store,
            verified: true,
            bundleId: hit.bundleId,
            appName: appName(for: hit.identifier, banner: banner, bundleId: hit.bundleId),
            title: hit.title,
            subtitle: nil,  // 暂不采集
            body: hit.body,
            category: hit.category,
            interruptionLevel: hit.interruptionLevel,
            createdAt: hit.createdAt,
            receivedAt: banner?.receivedAt ?? Date(),
            attachments: hit.attachments,
            raw: hit.rawJSON
        )
    }

    /// 本机存储命中 → 统一记录。
    func localRecord(from hit: LocalStore.Notification, banner: AXWatcher.Banner?) -> NotificationRecord {
        NotificationRecord(
            identifier: hit.identifier,
            source: .local,
            origin: .store,
            verified: true,
            bundleId: hit.bundleId,
            appName: appName(for: hit.identifier, banner: banner, bundleId: hit.bundleId),
            title: hit.title,
            subtitle: hit.subtitle,
            body: hit.body,
            category: hit.category,
            interruptionLevel: hit.interruptionLevel,
            createdAt: hit.createdAt,
            receivedAt: banner?.receivedAt ?? Date(),
            attachments: nil,
            raw: hit.rawJSON
        )
    }

    private func scheduleRetry(identifier: String, attempt: Int) {
        guard attempt < config.completionRetries else {
            retryCount[identifier] = nil
            Log.debug("补全放弃（已达重试上限）: \(identifier)")
            return
        }
        retryCount[identifier] = attempt + 1
        let delay = config.completionRetryDelay
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            if self.db.isVerified(identifier: identifier) {
                self.retryCount[identifier] = nil
                return
            }
            if self.complete(identifier: identifier, banner: nil) {
                self.retryCount[identifier] = nil
                Log.debug("补全成功（第 \(attempt + 1) 次重试）: \(identifier)")
            } else {
                self.scheduleRetry(identifier: identifier, attempt: attempt + 1)
            }
        }
    }

    private func persist(_ record: NotificationRecord) {
        do {
            try db.upsert(record)
            Log.info("\(record.source.rawValue)/\(record.origin.rawValue) "
                     + "\(record.appName ?? record.bundleId ?? "?") "
                     + "「\(record.title ?? "")」 \(record.identifier)")
        } catch {
            Log.error("入库失败: \(error)")
        }
    }
}
