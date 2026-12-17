import Foundation

/// 对账轮询：捞 AX 漏掉的通知（勿扰 / 横幅关闭 / 分组折叠 / 隐藏预览 / 进程重启期间）。
///
/// - 本机：按 `max(rec_id)` 水位取增量
/// - 镜像：按 `DeliveredNotifications.plist` 的 mtime+size 判断是否变化，
///   变化则整份解析并与已入库的 identifier 做差集（该文件是累积列表）
final class Reconciler {
    private let db: Database
    private let local: LocalStore?
    private let remote: RemoteStore
    private let collector: Collector
    private let wakeup = DispatchSemaphore(value: 0)

    init(db: Database, local: LocalStore?, remote: RemoteStore, collector: Collector) {
        self.db = db
        self.local = local
        self.remote = remote
        self.collector = collector
    }

    struct Summary {
        var localImported = 0
        var remoteImported = 0
        var pendingCompleted = 0
        var pendingRemaining = 0
        var appNamesFilled = 0

        var hasChanges: Bool {
            localImported + remoteImported + pendingCompleted + pendingRemaining + appNamesFilled > 0
        }

        var description: String {
            "本机 +\(localImported) 条，镜像 +\(remoteImported) 条，"
            + "补全 \(pendingCompleted) 条，仍待补全 \(pendingRemaining) 条，"
            + "回填名字 \(appNamesFilled) 条"
        }
    }

    @discardableResult
    func runOnce(incremental: Bool = true) -> Summary {
        var summary = Summary()

        // 1) 本机增量
        if let local {
            let watermarkString = db.state("local_max_rec_id") ?? "0"
            let watermark = Int64(watermarkString) ?? 0
            let pending = local.notifications(afterRecId: watermark)
            var maxSeen = watermark
            for item in pending {
                maxSeen = max(maxSeen, item.recId)
                guard !db.isVerified(identifier: item.identifier) else { continue }
                let record = collector.localRecord(from: item, banner: nil)
                if (try? db.upsert(record)) != nil {
                    summary.localImported += 1
                }
            }
            if maxSeen > watermark {
                try? db.setState("local_max_rec_id", String(maxSeen))
            }
            if !pending.isEmpty {
                Log.info("本机对账：扫描 \(pending.count) 条，新增 \(summary.localImported) 条，水位 \(maxSeen)")
            }
        }

        // 2) 镜像：只解析变化过的 section
        let sections = incremental ? remote.changedSections() : remote.existingSections()
        for bundleId in sections {
            for item in remote.notifications(bundleId: bundleId) {
                guard !db.isVerified(identifier: item.identifier) else { continue }
                let record = collector.remoteRecord(from: item, banner: nil)
                if (try? db.upsert(record)) != nil {
                    summary.remoteImported += 1
                }
            }
        }
        if !sections.isEmpty {
            Log.info("镜像对账：检查 \(sections.count) 个 section，新增 \(summary.remoteImported) 条")
        }

        // 3) 之前只拿到 AX 内容的记录，再尝试补全
        let pendings = db.pendingIdentifiers()
        for item in pendings {
            if collector.complete(identifier: item.identifier, banner: nil) {
                summary.pendingCompleted += 1
            }
        }
        summary.pendingRemaining = max(0, pendings.count - summary.pendingCompleted)

        // 4) 回填 App 显示名（历史行可能是从存储导入的，没有 AX 横幅）
        db.seedAppNamesFromRows()
        for bundleId in db.bundleIdsWithoutAppName() {
            let name = db.learnedAppName(bundleId: bundleId)
                ?? AppNameResolver.name(forBundleId: bundleId)
            guard let name else { continue }
            db.rememberAppName(name, bundleId: bundleId)
            let filled = db.fillAppName(name, bundleId: bundleId)
            summary.appNamesFilled += filled
        }

        return summary
    }

    /// 由文件监听触发：立即唤醒常驻循环做一次对账。
    func trigger() {
        wakeup.signal()
    }

    /// 常驻循环：每轮重新读配置，因此改 `reconcile_interval` 不需要重启。
    func loop() {
        while true {
            let config = Config.load()
            collector.update(config: config)
            let summary = runOnce(incremental: true)
            if summary.hasChanges {
                Log.info("对账完成：\(summary.description)；下次 \(Int(config.reconcileInterval))s 后")
            } else {
                Log.debug("对账完成：无变化；下次 \(Int(config.reconcileInterval))s 后")
            }
            waitForNext(interval: config.reconcileInterval)
        }
    }

    /// 等下一个周期；期间若收到文件变化事件则提前返回（并做短暂合并）。
    private func waitForNext(interval: TimeInterval) {
        let deadline = Date().addingTimeInterval(interval)
        var triggered = false
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            if wakeup.wait(timeout: .now() + remaining) == .success {
                triggered = true
                break
            }
        }
        if triggered {
            // 合并同一轮写入产生的多个事件（plist 写入、附件写入、索引更新等）。
            Thread.sleep(forTimeInterval: 0.35)
            while wakeup.wait(timeout: .now()) == .success {}
        }
    }
}
