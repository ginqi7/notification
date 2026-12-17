import ApplicationServices
import Foundation

// MARK: - 帮助

let usage = """
notif — 采集 macOS 本机通知与 iPhone 镜像通知，写入本项目 SQLite

用法:
  notif watch            常驻：AX 实时监听 + 对账轮询（默认）
  notif once             跑一次对账就退出（可用来验证解析/导入）
  notif list [-n N] [--app <关键词>]
                         以 JSON 数组输出最近 N 条（默认 20）；
                         --app 按 App（bundle id 或显示名，子串匹配，大小写不敏感）过滤
  notif apps [N]         列出库里有哪些 App 及各多少条（JSON 数组，默认 100）
  notif get <ID>         按通知 ID 取一条，输出 JSON 对象（找不到输出 null）
  notif init             写入默认配置并建库
  notif status           显示配置、库路径、来源可用性、记录数

调试:
  notif debug ax [秒数]  只打印 AX 横幅事件（排障用，默认 30s）

配置: ~/.config/notif/config.json
      { "reconcile_interval": 60, "db_path": "...", "log_level": "info" }

需要「辅助功能」权限（系统设置 → 隐私与安全性 → 辅助功能）。
"""

func fail(_ message: String) -> Never {
    Log.error(message)
    exit(1)
}

// MARK: - 组装

let config = Config.load()
Log.level = Config.logLevel(from: config.logLevel)

func makeDatabase(_ config: Config) -> Database {
    do {
        let db = try Database(path: config.dbPath)
        try db.migrate()
        return db
    } catch {
        fail("\(error)")
    }
}

// MARK: - JSON 输出

let isoFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = TimeZone.current
    return formatter
}()

func isoString(_ unix: Double?) -> Any {
    guard let unix, unix > 0 else { return NSNull() }
    return isoFormatter.string(from: Date(timeIntervalSince1970: unix))
}

/// `raw` 在库里是 JSON 文本，输出时还原成嵌套 JSON 对象（解不开就原样给字符串）。
func rawValue(_ raw: String?) -> Any {
    guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8) else { return NSNull() }
    if let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
        return object
    }
    return raw
}

func jsonObject(for row: StoredNotification) -> [String: Any] {
    [
        "identifier": row.identifier,
        "source": row.source,
        "origin": row.origin,
        "verified": row.verified,
        "bundle_id": row.bundleId ?? NSNull(),
        "app_name": row.appName ?? NSNull(),
        "title": row.title ?? NSNull(),
        "subtitle": row.subtitle ?? NSNull(),
        "body": row.body ?? NSNull(),
        "category": row.category ?? NSNull(),
        "interruption_level": row.interruptionLevel.map { $0 as Any } ?? NSNull(),
        "created_at": isoString(row.createdAt),
        "created_at_unix": row.createdAt.map { $0 as Any } ?? NSNull(),
        "received_at": isoString(row.receivedAt),
        "attachments": row.attachments,
        "raw": rawValue(row.raw)
    ]
}

func printJSON(_ object: Any) {
    do {
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: data, as: UTF8.self))
    } catch {
        fail("JSON 序列化失败: \(error)")
    }
}

// MARK: - 命令

let arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? "watch"

switch command {
case "help", "-h", "--help":
    print(usage)

case "init":
    Config.writeDefaultIfMissing()
    let db = makeDatabase(config)
    Log.info("数据库就绪: \(config.dbPath)")
    Log.info("表结构版本: notifications / state，当前 \(db.count()) 条")

case "status":
    let db = makeDatabase(config)
    let local = LocalStore()
    let remote = RemoteStore()
    print("配置      : \(Config.defaultConfigURL.path)")
    print("数据库    : \(config.dbPath)")
    print("对账间隔  : \(Int(config.reconcileInterval))s")
    print("附件策略  : \(config.attachments)（只存路径）")
    print("记录数    : \(db.count())")
    if let local {
        print("本机来源  : 可用（\(LocalStore.defaultPath)），MAX(rec_id)=\(local.maxRecId())")
    } else {
        print("本机来源  : 不可用")
    }
    if remote.isAvailable {
        print("镜像来源  : 可用（配对设备 \(remote.deviceIdentifier() ?? "?"))，"
              + "\(remote.library().count) 个 section，"
              + "\(remote.existingSections().count) 个有未清除通知")
    } else {
        print("镜像来源  : 不可用（\(RemoteStore.defaultRoot.path)）")
    }
    print("辅助功能  : \(AXIsProcessTrusted() ? "已授权" : "未授权")")

case "once":
    let db = makeDatabase(config)
    let local = LocalStore()
    let remote = RemoteStore()
    let collector = Collector(db: db, local: local, remote: remote, config: config)
    let reconciler = Reconciler(db: db, local: local, remote: remote, collector: collector)
    let summary = reconciler.runOnce(incremental: false)
    print("对账完成：\(summary.description)")
    print("库内共 \(db.count()) 条")

case "lookup":
    guard arguments.count > 1 else { fail("用法: notif lookup <identifier>") }
    let identifier = Identifiers.normalize(arguments[1])
    let local = LocalStore()
    if let hit = local?.notification(identifier: identifier) {
        print("local ✓ rec=\(hit.recId) bundle=\(hit.bundleId) title=\(hit.title ?? "") body=\(hit.body ?? "")")
    } else {
        print("local ✗ hex=\(Identifiers.hexString(identifier) ?? "n/a")")
    }
    let remote = RemoteStore()
    if let hit = remote.lookup(identifier: identifier) {
        print("remote ✓ bundle=\(hit.bundleId) title=\(hit.title ?? "") body=\(hit.body ?? "") attachments=\(hit.attachments.count)")
    } else {
        print("remote ✗")
    }

case "list":
    // 输出 JSON 数组字符串（可直接 pipe 给 jq）
    var limit = 20
    var appKeyword: String?
    var i = 1
    func optionValue(_ name: String) -> String {
        i += 1
        guard i < arguments.count else { fail("选项 \(name) 缺少参数值") }
        return arguments[i]
    }
    while i < arguments.count {
        let arg = arguments[i]
        switch arg {
        case "-n", "--limit":
            let raw = optionValue(arg)
            guard let value = Int(raw), value > 0 else { fail("无效的条数: \(raw)") }
            limit = value
        case "--app":
            appKeyword = optionValue(arg)
        default:
            if arg.hasPrefix("--app=") {
                appKeyword = String(arg.dropFirst("--app=".count))
            } else {
                fail("未知参数: \(arg)\n用法: notif list [-n N] [--app <关键词>]")
            }
        }
        i += 1
    }
    let db = makeDatabase(config)
    let rows = appKeyword.map { db.search(app: $0, limit: limit) } ?? db.recent(limit: limit)
    printJSON(rows.map(jsonObject))

case "apps":
    let limit = arguments.count > 1 ? (Int(arguments[1]) ?? 100) : 100
    let db = makeDatabase(config)
    let summary = db.appSummary(limit: limit).map { item -> [String: Any] in
        [
            "bundle_id": item.bundleId ?? NSNull(),
            "app_name": item.appName ?? NSNull(),
            "count": item.count
        ]
    }
    printJSON(summary)

case "get":
    // 按 ID 取单条通知，输出 JSON 对象；找不到输出 null 并以退出码 1 结束
    guard arguments.count > 1 else { fail("用法: notif get <identifier>") }
    let identifier = Identifiers.canonical(arguments[1])
    let db = makeDatabase(config)
    guard let row = db.find(identifier: identifier) else {
        print("null")
        exit(1)
    }
    printJSON(jsonObject(for: row))


case "debug":
    guard arguments.count > 1, arguments[1] == "ax" else {
        fail("用法: notif debug ax [秒数]")
    }
    let seconds = arguments.count > 2 ? (Double(arguments[2]) ?? 30) : 30
    let watcher = AXWatcher()
    watcher.onBanner = { banner in
        let stamp = DateFormatter()
        stamp.dateFormat = "HH:mm:ss.SSS"
        let source = banner.looksRemote ? "remote" : "local"
        print("[\(stamp.string(from: banner.receivedAt))] \(source) "
              + "id=\(banner.identifier) app=\(banner.appName ?? "?") "
              + "title=\(banner.title ?? "") body=\(banner.body ?? "")")
        fflush(stdout)
    }
    guard watcher.start() else { fail("AX 监听启动失败") }
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    watcher.stop()

case "watch":
    let db = makeDatabase(config)
    let local = LocalStore()
    let remote = RemoteStore()
    let collector = Collector(db: db, local: local, remote: remote, config: config)
    let reconciler = Reconciler(db: db, local: local, remote: remote, collector: collector)

    let watcher = AXWatcher()
    watcher.onBanner = { banner in collector.handle(banner) }
    let axStarted = watcher.start()
    if !axStarted {
        Log.warn("AX 监听未启动，仅靠对账轮询（延迟会升高）")
    }

    // 对账在后台线程常驻
    let thread = Thread {
        reconciler.loop()
    }
    thread.name = "notif.reconciler"
    thread.start()

    // 文件变化监听：镜像存储和本机 usernoted 库一落盘就立即唤醒对账。
    let changeWatcher = ChangeWatcher(paths: [
        remote.root.path,
        URL(fileURLWithPath: LocalStore.defaultPath).deletingLastPathComponent().path
    ]) {
        reconciler.trigger()
    }
    if changeWatcher.start() {
        Log.info("文件变化监听已启动（镜像 + 本机存储）")
    } else {
        Log.warn("文件变化监听未启动，仅靠 \(Int(config.reconcileInterval))s 轮询")
    }

    Log.info("notif 已启动（Ctrl-C 退出）")
    signal(SIGINT) { _ in
        Log.info("收到 SIGINT，退出")
        exit(0)
    }
    signal(SIGTERM) { _ in
        Log.info("收到 SIGTERM，退出")
        exit(0)
    }
    RunLoop.current.run()

default:
    fail("未知命令: \(command)\n\n\(usage)")
}
